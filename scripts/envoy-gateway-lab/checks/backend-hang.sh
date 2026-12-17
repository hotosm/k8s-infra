#!/bin/bash
# How many times does the backend receive ONE request that it never answers? (companion of backend-restart.sh).
# Usage: checks/backend-hang.sh HTTPS_PORT LABEL [MAX_SECONDS=330]
# Sends one GET and one POST (small body) to https://stac.ai.hotosm.org/stac/hang-LABEL-METHOD?hang=1. The lab backend logs a
# line "HANG METHOD PATH" for each arrival and never answers. Prints the client's status and time, and the number of lines.
# Takes up to MAX_SECONDS (nginx gives up after 180 s, Envoy with the lab policies after 300 s idle).
set -uo pipefail
LAB="$(cd "$(dirname "$0")/.." && pwd)"
port="$1"; label="$2"; max="${3:-330}"
mkdir -p "$LAB/results/evidence-1c2"
out="$LAB/results/evidence-1c2/hang-$label.txt"; : > "$out"
c() { curl -sS --noproxy '*' --cacert "$LAB/.work/certs/ca.crt" --connect-to "::127.0.0.1:$port" --max-time "$max" -o /dev/null "$@"; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
for m in GET POST; do
  data=""; [ "$m" = POST ] && data=x
  ( c -X "$m" ${data:+-d "$data"} -w "$m: status %{http_code} after %{time_total} s\n" "https://stac.ai.hotosm.org/stac/hang-$label-$m?hang=1" > "$tmp/$m" 2>&1 ) &
done
wait
for m in GET POST; do
  n="$("$LAB/lab.sh" k -n fair-prod logs deploy/hot222-backend | grep -c "^HANG $m /hang-$label-$m\$")"
  echo "$(cat "$tmp/$m") | backend received it $n time(s)" | tee -a "$out"
done
