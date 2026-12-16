#!/bin/bash
# Installs Envoy Gateway v1.10.1 into the lab cluster: release "eg", namespace envoy-gateway-system, then the
# GatewayClass "envoy" and an EnvoyProxy with a NodePort Service (31080 -> 80, 31443 -> 443). Repeatable.
#   envoy/install.sh            controller, CRDs, GatewayClass and EnvoyProxy
#   envoy/install.sh gateway    also the Gateway only (routes/render.sh envoy 80 443, no HTTPRoutes)
#   envoy/install.sh routes     also the Gateway and every HTTPRoute (plain Gateway API, no Envoy policies)
#   envoy/install.sh policies   also the routes, then every envoy/policies/*.yaml in file-name order
# "gateway" refuses to run while HTTPRoutes exist: it would not remove them, so the run would not be the
# "Gateway but no routes" red run it is meant for. Delete them first: lab.sh k delete httproute -A --all
#
# CRDs: the chart's "crds" subchart installs Gateway API v1.6.1 from the EXPERIMENTAL channel (the bundle
# header says "Gateway API Experimental channel install", every CRD carries bundle-version v1.6.1 and
# channel experimental), Envoy Gateway's own CRDs, and the Gateway API safe-upgrades ValidatingAdmissionPolicy.
# Helm installs the CRDs on the first install only and never upgrades them, so a repeat run leaves them alone.
# Listener ports are 80 and 443, as in production. Envoy Gateway keeps those as Service ports and listens in
# the container on port + 10000 (internal/gatewayapi/listener.go, servicePortToContainerPort).
set -euo pipefail
LAB="$(cd "$(dirname "$0")/.." && pwd)"
. "$LAB/versions.env"
mode="${1:-controller}"
case "$mode" in controller | gateway | routes | policies) ;; *) echo "usage: $0 [gateway|routes|policies]" >&2; exit 2 ;; esac
# Before anything is installed or changed.
if [ "$mode" = gateway ]; then
  # A fresh cluster has no HTTPRoute CRD yet: that means zero routes. Any other error stops the run and is shown.
  existing=0
  if crd_err="$("$LAB/lab.sh" k get crd httproutes.gateway.networking.k8s.io 2>&1 >/dev/null)"; then
    routes="$("$LAB/lab.sh" k get httproute -A --no-headers)" || exit 1
    existing="$(printf '%s' "$routes" | grep -c . || true)"
  elif ! grep -q NotFound <<<"$crd_err"; then
    echo "$crd_err" >&2
    exit 1
  fi
  if [ "$existing" != 0 ]; then
    echo "install.sh gateway: refusing, $existing HTTPRoute(s) already exist, so this would not be a run without routes." >&2
    echo "Delete them first: ./lab.sh k delete httproute -A --all   (routes/render.sh brings them back)" >&2
    exit 1
  fi
fi
IFS=: read -r name version sum <<<"$CHART_ENVOY_GATEWAY"
chart="$LAB/.work/charts/$name-$version.tgz"
mkdir -p "$LAB/.work/charts"
[ -f "$chart" ] || "$LAB/lab.sh" helm pull "oci://docker.io/envoyproxy/$name" --version "$version" \
  --destination "$LAB/.work/charts"
echo "$sum  $chart" | shasum -a 256 -c - >/dev/null
"$LAB/lab.sh" helm upgrade --install eg "$chart" --namespace envoy-gateway-system --create-namespace \
  -f "$LAB/envoy/values.yaml" --wait --timeout 8m
"$LAB/lab.sh" k wait --for=condition=Established crd/envoyproxies.gateway.envoyproxy.io crd/gatewayclasses.gateway.networking.k8s.io --timeout=120s
sed -e "s|@ENVOY_PROXY_IMAGE@|$ENVOY_PROXY_IMAGE|" "$LAB/envoy/proxy.yaml" | "$LAB/lab.sh" k apply -f -
"$LAB/lab.sh" k wait --for=condition=Accepted gatewayclass/envoy --timeout=120s
case "$mode" in
  gateway)
    GATEWAY_ONLY=1 "$LAB/routes/render.sh" envoy 80 443 | "$LAB/lab.sh" k apply -f -
    # The HTTPS listeners need the ReferenceGrants for their Secrets, which live in the route files. Without
    # them the listeners are not Programmed, and a run without routes would fail on TLS, not on routing.
    "$LAB/routes/render.sh" envoy 80 443 | awk -v RS='\n---\n' '/\nkind: ReferenceGrant\n/ || /^kind: ReferenceGrant\n/ { print; print "---" }' \
      | "$LAB/lab.sh" k apply -f - ;;
  routes) "$LAB/routes/render.sh" envoy 80 443 | "$LAB/lab.sh" k apply -f - ;;
  policies)
    "$LAB/routes/render.sh" envoy 80 443 | "$LAB/lab.sh" k apply -f -
    # Envoy-only settings, numbered in the order they were added. Each file says what it fixes.
    for f in "$LAB"/envoy/policies/*.yaml; do
      echo "applying ${f#$LAB/}"
      "$LAB/lab.sh" k apply -f "$f"
    done
    # Every policy must be Accepted: one that isn't would change nothing and look as if it worked.
    # One line per policy: its name, then "True;" for each ancestor (target) it is Accepted on, or ";" when the
    # status is missing. A line is bad unless every ancestor is True and there is at least one (a policy with one
    # True target and one False target is bad too; grep -v True let it through).
    sleep 5
    bad="$("$LAB/lab.sh" k get clienttrafficpolicy,backendtrafficpolicy -A \
      -o jsonpath='{range .items[*]}{.kind}/{.metadata.name}{" "}{range .status.ancestors[*]}{range .conditions[?(@.type=="Accepted")]}{.status}{end}{";"}{end}{"\n"}{end}' \
      | awk '{ if (NF < 2 || $2 !~ /^(True;)+$/) print }')"
    if [ -n "$bad" ]; then echo "policy not Accepted:" >&2; echo "$bad" >&2; exit 1; fi
    echo "all policies Accepted" ;;
esac
