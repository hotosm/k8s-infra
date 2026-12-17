#!/bin/bash
# Lab cluster for hotosm/k8s-infra #222. Only creates and deletes hot222-* Docker objects.
#   ./lab.sh up | down | status
#   ./lab.sh k ARGS...      kubectl, lab cluster only
#   ./lab.sh helm ARGS...   helm, lab cluster only
set -euo pipefail

LAB="$(cd "$(dirname "$0")" && pwd)"
. "$LAB/versions.env"
WORK="$LAB/.work"
KCFG="$WORK/kubeconfig"
SERVER=https://127.0.0.1:16443
NAME=hot222-k3s
VOLUMES="hot222-k3s-data hot222-k3s-kubelet hot222-k3s-cni hot222-k3s-log"

# Keep caches out of the home directory, and drop variables that can redirect helm.
export KUBECACHEDIR="$WORK/kube-cache"
export HELM_CACHE_HOME="$WORK/helm/cache" HELM_CONFIG_HOME="$WORK/helm/config" HELM_DATA_HOME="$WORK/helm/data"
unset HELM_KUBEAPISERVER HELM_KUBECONTEXT HELM_KUBETOKEN HELM_KUBECAFILE HELM_KUBEASUSER HELM_KUBEASGROUPS \
  HELM_KUBEINSECURE_SKIP_TLS_VERIFY HELM_KUBETLS_SERVER_NAME

dock() { docker --context rancher-desktop "$@"; }
die() { echo "lab.sh: $*" >&2; exit 1; }

# guard TOOL ARGS...: stop unless the call can only reach the lab cluster.
# Strict on purpose: for kubectl it refuses any short flag containing an s, because -As URL also means
# --server. So write "-n kube-system", not "-nkube-system".
guard() {
  local tool="$1" arg prev="" servers
  shift
  for arg in "$@"; do
    case "$arg" in
      --)
        # What follows is a command for a pod, unless this -- could be the value of the flag before it.
        case "$prev" in -*) ;; *) break ;; esac ;;
      --kubeconfig | --kubeconfig=* | --server | --server=* | --context | --context=* | --cluster | --cluster=* | --kube-*)
        die "refusing $arg: the cluster is fixed" ;;
      --*) ;;
      -*s*) [ "$tool" = helm ] || die "refusing $arg: it may set the server; write short flags separately" ;;
    esac
    prev="$arg"
  done
  [ -f "$KCFG" ] || die "refusing: no $KCFG, run ./lab.sh up"
  servers="$(kubectl --kubeconfig "$KCFG" config view -o jsonpath='{.clusters[*].cluster.server}')"
  [ "$servers" = "$SERVER" ] || die "refusing: kubeconfig points at '$servers', not $SERVER"
}

k() { guard kubectl "$@"; kubectl --kubeconfig "$KCFG" "$@"; }
h() { guard helm "$@"; helm --kubeconfig "$KCFG" "$@"; }

# retry COMMAND...: until it works, or fail after LAB_WAIT seconds with its last output
retry() {
  local end=$((SECONDS + ${LAB_WAIT:-180})) out
  until out="$("$@" 2>&1)"; do
    [ $SECONDS -lt $end ] || die "timed out waiting for: $*
$out"
    sleep 2
  done
}

# Fetched again on every try, because k3s.yaml can be read half-written.
connect() {
  (umask 077; dock exec "$NAME" cat /etc/rancher/k3s/k3s.yaml > "$KCFG") && k get node "$NAME"
}

up() {
  mkdir -p "$WORK"
  if dock container inspect "$NAME" >/dev/null 2>&1; then
    dock start "$NAME" >/dev/null
  else
    # Capped because the VM is shared. NodePorts: nginx 30080/30443, Envoy 31080/31443, Traefik 32080/32443.
    dock run -d --name "$NAME" --hostname "$NAME" --privileged \
      --memory 3g --memory-swap 3g --cpus 1.5 \
      --tmpfs /run --tmpfs /var/run \
      -v hot222-k3s-data:/var/lib/rancher/k3s -v hot222-k3s-kubelet:/var/lib/kubelet \
      -v hot222-k3s-cni:/var/lib/cni -v hot222-k3s-log:/var/log \
      -p 127.0.0.1:16443:16443 \
      -p 127.0.0.1:18080:30080 -p 127.0.0.1:18443:30443 \
      -p 127.0.0.1:28080:31080 -p 127.0.0.1:28443:31443 \
      -p 127.0.0.1:38080:32080 -p 127.0.0.1:38443:32443 \
      "$K3S_IMAGE" server --https-listen-port=16443 --disable=traefik,servicelb,metrics-server >/dev/null
  fi
  retry connect
  k wait --for=condition=Ready "node/$NAME" --timeout=120s
  retry k -n kube-system get deployment coredns
  k -n kube-system rollout status deployment/coredns --timeout=180s
}

# Leaves everything in .work except the kubeconfig.
down() {
  local v
  dock version >/dev/null # fail here if Docker is unreachable, rather than finding nothing to delete
  if dock container inspect "$NAME" >/dev/null 2>&1; then dock rm -f "$NAME"; fi
  for v in $VOLUMES; do
    if dock volume inspect "$v" >/dev/null 2>&1; then dock volume rm "$v"; fi
  done
  rm -f "$KCFG"
}

status() {
  dock ps -a --filter "name=^/$NAME\$" --format '{{.Names}}  {{.Status}}'
  dock stats --no-stream --format 'memory {{.MemUsage}}  cpu {{.CPUPerc}}' "$NAME"
  k get nodes
  k get pods -A
}

cmd="${1:-}"
[ $# -eq 0 ] || shift
case "$cmd" in
  up | down | status) "$cmd" ;;
  k) k "$@" ;;
  helm) h "$@" ;;
  *) die "usage: lab.sh up | down | status | k ARGS... | helm ARGS..." ;;
esac
