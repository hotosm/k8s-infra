#!/bin/bash
# Usage: ./render.sh <gatewayClassName> <http-listener-port> <https-listener-port>
# Prints gateway.yaml and every httproute-*.yaml with the placeholders filled in, to stdout.
# With GATEWAY_ONLY=1 in the environment it prints gateway.yaml alone (for a run without routes).
# Example: ./render.sh traefik 8000 8443 | kubectl apply -f -   (bash 3.2 compatible)
set -eu
if [ "$#" -ne 3 ]; then
  echo "usage: $0 <gatewayClassName> <http-port> <https-port>" >&2
  exit 2
fi
class=$1 http=$2 https=$3
case "$class" in
  ''|*[!a-z0-9.-]*) echo "bad gatewayClassName: $class" >&2; exit 2 ;;
esac
for p in "$http" "$https"; do
  case "$p" in
    ''|*[!0-9]*) echo "bad port: $p" >&2; exit 2 ;;
  esac
  if [ "$p" -lt 1 ] || [ "$p" -gt 65535 ]; then echo "bad port: $p" >&2; exit 2; fi
done
if [ "$http" = "$https" ]; then echo "http and https ports must differ" >&2; exit 2; fi
dir=$(cd "$(dirname "$0")" && pwd)
first=1
files="$dir/gateway.yaml $dir/httproute-*.yaml"
[ -z "${GATEWAY_ONLY:-}" ] || files="$dir/gateway.yaml"
# shellcheck disable=SC2086 # the paths have no spaces
for f in $files; do
  [ "$first" = 1 ] || echo "---"
  first=0
  sed -e "s/'@CLASS@'/$class/" -e "s/'@HTTP_PORT@'/$http/" -e "s/'@HTTPS_PORT@'/$https/" \
      -e "s/@CLASS@/$class/" -e "s/@HTTP_PORT@/$http/" -e "s/@HTTPS_PORT@/$https/" "$f"
done
