#!/bin/bash
# Two timeout checks that the test suite doesn't cover. Takes about 4 minutes.
# Usage: checks/timeouts.sh HTTPS_PORT   (nginx 18443, Envoy 28443, Traefik 38443)
#   1. An app with the default 60 s timeout gets a quick request, 45 s of silence, then one that takes 25 s.
#   2. A 75 MiB upload at 1 MiB/s to the host without a size limit, so it takes 75 s.
# Every request should get 200: the 25 s ones after about 25 s, the upload after about 75 s.
set -euo pipefail
LAB="$(cd "$(dirname "$0")/.." && pwd)"
port="$1"
get() { curl -sS --cacert "$LAB/.work/certs/ca.crt" --connect-to "::127.0.0.1:$port" --max-time 120 -o /dev/null "$@" 2>&1 || true; }
for method in GET POST; do
  url="https://stac.ai.hotosm.org/stac/idle-$method"
  get "$url"
  sleep 45
  get -X "$method" -w "port $port: $method of 25 s after 45 s idle: status %{http_code} after %{time_total} s\n" "$url?delay=25"
  sleep 3
done
head -c 78643200 /dev/zero | get --http1.1 --limit-rate 1M -X POST -H 'Expect:' -T - \
  -w "port $port: upload of 78643200 bytes: status %{http_code} after %{time_total} s, %{size_upload} bytes sent\n" \
  https://s3.stage.imagery.hotosm.org/slow
