provider "helm" {
  kubernetes {
    host                   = aws_eks_cluster.cluster.endpoint
    cluster_ca_certificate = base64decode(aws_eks_cluster.cluster.certificate_authority[0].data)

    exec {
      api_version = "client.authentication.k8s.io/v1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", aws_eks_cluster.cluster.name]
    }
  }
}

locals {
  # Response compression for every app behind the ingress
  # = big reduction in bandwidth (brotli first, gzip backup)
  ingress_compression = {
    "use-gzip"      = "true"
    "enable-brotli" = "true"
    # gzip=5 brotli=4, cloudflare best practices
    "gzip-level"   = "5"
    "brotli-level" = "4"
    # No point compressing less than ~1 KB
    "gzip-min-length"   = "1024"
    "brotli-min-length" = "1024"
    "gzip-types"        = local.ingress_compressed_types
    "brotli-types"      = local.ingress_compressed_types
  }

  # Text-like types only. text/html always compressed
  # omit text/event-stream as compressing it buffers server-sent events
  ingress_compressed_types = join(" ", [
    "application/atom+xml",
    "application/geo+json",
    "application/javascript",
    "application/json",
    "application/ld+json",
    "application/manifest+json",
    "application/problem+json",
    "application/rss+xml",
    "application/vnd.google-earth.kml+xml",
    "application/vnd.mapbox-vector-tile",
    "application/vnd.ms-fontobject",
    "application/wasm",
    "application/x-javascript",
    "application/x-ndjson",
    "application/x-protobuf",
    "application/xhtml+xml",
    "application/xml",
    "font/otf",
    "font/ttf",
    "image/svg+xml",
    "image/x-icon",
    "text/css",
    "text/csv",
    "text/javascript",
    "text/markdown",
    "text/plain",
    "text/xml",
  ])
}

resource "helm_release" "ingress" {
  name             = "ingress"
  repository       = "https://kubernetes.github.io/ingress-nginx"
  chart            = "ingress-nginx"
  namespace        = "ingress-nginx"
  create_namespace = true
  version          = var.nginx_ingress_version

  set {
    name  = "controller.enableLatencyMetrics"
    value = true
  }

  set {
    name  = "controller.metrics.enabled"
    value = true
  }

  set {
    name  = "controller.metrics.service.annotations.prometheus\\.io/scrape"
    value = "true"
    type  = "string"
  }

  set {
    name  = "controller.metrics.service.annotations.prometheus\\.io/port"
    value = "10254"
    type  = "string"
  }

  # 2 replicas spread across zones, so a rollout always has one pod serving
  set {
    name  = "controller.replicaCount"
    value = 2
  }

  set {
    name  = "controller.resources.requests.memory"
    value = "256Mi"
    type  = "string"
  }

  dynamic "set" {
    for_each = local.ingress_compression
    content {
      name  = "controller.config.${set.key}"
      value = set.value
      type  = "string"
    }
  }

  # Keep accepting connections for 15s after a pod is told to stop
  set {
    name  = "controller.extraArgs.shutdown-grace-period"
    value = "15"
    type  = "string"
  }

  # ELB closes idle connections after 60s by default; fAIr try-now can take longer
  set {
    name  = "controller.service.annotations.service\\.beta\\.kubernetes\\.io/aws-load-balancer-connection-idle-timeout"
    value = "120"
    type  = "string"
  }

  set {
    name  = "controller.topologySpreadConstraints[0].maxSkew"
    value = 1
  }

  set {
    name  = "controller.topologySpreadConstraints[0].topologyKey"
    value = "topology.kubernetes.io/zone"
    type  = "string"
  }

  set {
    name  = "controller.topologySpreadConstraints[0].whenUnsatisfiable"
    value = "ScheduleAnyway"
    type  = "string"
  }

  set {
    name  = "controller.topologySpreadConstraints[0].labelSelector.matchLabels.app\\.kubernetes\\.io/name"
    value = "ingress-nginx"
    type  = "string"
  }

  set {
    name  = "controller.topologySpreadConstraints[0].labelSelector.matchLabels.app\\.kubernetes\\.io/instance"
    value = "ingress"
    type  = "string"
  }

  set {
    name  = "controller.topologySpreadConstraints[0].labelSelector.matchLabels.app\\.kubernetes\\.io/component"
    value = "controller"
    type  = "string"
  }

  # Patched controller built from the Chainguard fork
  # Our image is on images/ingress-nginx
  set {
    name  = "controller.image.registry"
    value = "ghcr.io"
    type  = "string"
  }

  set {
    name  = "controller.image.image"
    value = "hotosm/k8s-infra/ingress-nginx/controller"
    type  = "string"
  }

  set {
    name  = "controller.image.tag"
    value = "v1.15.16"
    type  = "string"
  }

  set {
    name  = "controller.image.digest"
    value = "sha256:6e67c2497e83a13cf5ff171d736675ed2d659433580e129f9f1c029e5726164d"
    type  = "string"
  }

  wait = true
  depends_on = [
    aws_eks_cluster.cluster
  ]
}

##############################
# SUPPORT OPTIONS
##############################

resource "helm_release" "prometheus" {
  count            = var.enable_support_helm_charts ? 1 : 0
  name             = "prometheus"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "prometheus"
  namespace        = "support"
  create_namespace = true
  version          = var.prometheus_version

  set {
    name  = "alertmanager.enabled"
    value = false
  }

  set {
    name  = "pushgateway.enabled"
    value = false
  }

  set {
    name  = "server.persistentVolume.size"
    value = var.prometheus_disk_size
  }

  set {
    name  = "server.retention"
    value = "${var.prometheus_metrics_retention_days}d"
  }

  set {
    name  = "server.ingress.enabled"
    value = true
  }

  set {
    name  = "server.ingress.hosts[0]"
    value = var.prometheus_hostname
  }

  set {
    # Double \\ is neded so the entire last part of the name is used as key
    name  = "server.ingress.annotations.kubernetes\\.io/ingress\\.class"
    value = "nginx"
  }

  set {
    # We have a persistent disk attached, so the default (RollingUpdate)
    # can sometimes get 'stuck' and require pods to be manually deleted.
    name  = "strategy.type"
    value = "Recreate"
  }
  # wait = true
  depends_on = [
    aws_eks_cluster.cluster
  ]
}


resource "helm_release" "metrics-server" {
  count      = var.enable_support_helm_charts ? 1 : 0
  name       = "metrics-server"
  repository = "https://charts.bitnami.com/bitnami"
  chart      = "metrics-server"
  version    = var.metrics_server_version
  namespace  = "kube-system"

  wait = true

  depends_on = [
    aws_eks_cluster.cluster
  ]
}
