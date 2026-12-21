#!/bin/bash
# Installs ingress-nginx into the lab cluster the way HOT does: release "ingress", namespace ingress-nginx.
set -euo pipefail
LAB="$(cd "$(dirname "$0")/.." && pwd)"
. "$LAB/versions.env"
IFS=: read -r name version sum <<<"$CHART_NGINX"
chart="$LAB/.work/charts/$name-$version.tgz"
mkdir -p "$LAB/.work/charts"
[ -f "$chart" ] || "$LAB/lab.sh" helm pull "$name" --repo https://kubernetes.github.io/ingress-nginx \
  --version "$version" --destination "$LAB/.work/charts"
echo "$sum  $chart" | shasum -a 256 -c - >/dev/null
"$LAB/lab.sh" helm upgrade --install ingress "$chart" --namespace ingress-nginx --create-namespace \
  -f "$LAB/nginx/values-hot.yaml" -f "$LAB/nginx/values-lab.yaml" --wait --timeout 8m
