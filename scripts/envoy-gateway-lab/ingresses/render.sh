#!/bin/bash
# Renders HOT's real Ingresses into ingresses/original/, one file per namespace, reading k8s-infra only.
# The lab copies in ingresses/ are what gets applied. This prints how the two differ: nothing, because the
# lab's Services use HOT's names and ports. Run it again to re-check; it never overwrites a lab copy.
set -euo pipefail
LAB="$(cd "$(dirname "$0")/.." && pwd)"
APPS="$LAB/../../apps"
CHARTS="$LAB/.work/charts"
. "$LAB/versions.env"
mkdir -p "$CHARTS" "$LAB/ingresses/original"
export HELM_CACHE_HOME="$LAB/.work/helm/cache" HELM_CONFIG_HOME="$LAB/.work/helm/config" HELM_DATA_HOME="$LAB/.work/helm/data"

# chart NAME:VERSION:SHA256 PULL_ARGS...: download once, check, print the path
chart() {
  local name version sum file
  IFS=: read -r name version sum <<<"$1"
  shift
  file="$CHARTS/$name-$version.tgz"
  [ -f "$file" ] || helm pull "$@" --version "$version" --destination "$CHARTS" >&2
  echo "$sum  $file" | shasum -a 256 -c - >&2
  echo "$file"
}

# Keep only the Ingress documents of a YAML stream.
ingresses_only() {
  python3 -c '
import re, sys
for doc in re.split(r"(?m)^---.*$", sys.stdin.read()):
    if re.search(r"(?m)^kind: Ingress$", doc):
        print("---\n" + doc.strip("\n"))'
}

# render NAMESPACE RELEASE CHART VALUES
render() { helm template "$2" "$3" --namespace "$1" -f "$4" | ingresses_only; }

OUT="$LAB/ingresses/original"
eoapi_oam="$(chart "$CHART_EOAPI_OAM" eoapi --repo https://devseed.com/eoapi-k8s)"
eoapi_fair="$(chart "$CHART_EOAPI_FAIR" eoapi --repo https://devseed.com/eoapi-k8s)"
scaleodm="$(chart "$CHART_SCALEODM" oci://ghcr.io/hotosm/charts/scaleodm)"
ws="$(chart "$CHART_WS" oci://ghcr.io/spwoodcock/ws/ws-chart)"
login="$(chart "$CHART_LOGIN" oci://ghcr.io/hotosm/charts/login)"
uploader="$(chart "$CHART_UPLOADER" oci://ghcr.io/hotosm/charts/openaerialmap/uploader-api)"

{
  render oam eoapi "$eoapi_oam" "$APPS/oam/eoapi/helm/values.yaml"
  ingresses_only < "$APPS/oam/browser-ingress.yaml"
  ingresses_only < "$APPS/oam/stac-map-deployment.yaml"
} > "$OUT/oam.yaml"
render fair-prod fair-eoapi "$eoapi_fair" "$APPS/fair/eoapi/helm/values.yaml" > "$OUT/fair-prod.yaml"
render odm scaleodm "$scaleodm" "$APPS/scaleodm/helm/values.yaml" > "$OUT/odm.yaml"
# qfield's values are inline in its ArgoCD Application.
sed -n '/^        values: |/,/^  destination:/p' "$APPS/qfield-ws-livefield.yaml" | sed '1d;$d;s/^          //' > "$CHARTS/ws-values.yaml"
render field qfield-ws-livefield "$ws" "$CHARTS/ws-values.yaml" > "$OUT/field.yaml"
ingresses_only < "$APPS/staging/login/ingress-staging-host.yaml" > "$OUT/login-staging.yaml"
# Production login: five Ingresses on one host, each with its own TLS secret.
{
  render login login-prod "$login" "$APPS/login/helm/values.yaml"
  ingresses_only < "$APPS/login/hanko/ingress.yaml"
} > "$OUT/login.yaml"
render oam-staging uploader-api "$uploader" "$APPS/staging/oam/uploader-api/helm/values.yaml" > "$OUT/oam-staging.yaml"
ingresses_only < "$APPS/fair-knative/nginx-bridge-ingress.yaml" > "$OUT/knative-serving.yaml"

for file in "$OUT"/*.yaml; do
  copy="$LAB/ingresses/$(basename "$file")"
  [ -f "$copy" ] || cp "$file" "$copy"
  diff -u "$file" "$copy" && echo "unchanged: $(basename "$file") ($(grep -c '^kind: Ingress$' "$file") Ingresses)"
done
