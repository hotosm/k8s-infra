#!/bin/bash
# Compression check. NOTE: Envoy has no Gateway-wide compressor, so on Envoy this host shows
# no compression. See checks/compression-optin.sh. Usage: checks/compression.sh HTTPS_PORT   (nginx 18443, Envoy 28443)
# One line per request: what was asked, status, Content-Encoding, Vary, ETag, Content-Range, bytes on the wire.
# Responses come from the lab backend (backend/server.py): size=N&type=T gives N bytes of repetitive JSON text sent
# as content type T; etag=1, range=1, pre=gzip and sse=N are described there. Nothing leaves the Mac.
set -uo pipefail
LAB="$(cd "$(dirname "$0")/.." && pwd)"
port="$1"
host=https://stac.ai.hotosm.org/stac
AE_ALL="gzip, deflate, br, zstd"
req() { # label, curl args... ; the last argument is the URL
  local label="$1"; shift
  local out; out="$(curl -sS --noproxy '*' --cacert "$LAB/.work/certs/ca.crt" --connect-to "::127.0.0.1:$port" --max-time 30 \
    -D - -o /tmp/hot222-comp-body.$$ -w 'WIRE=%{size_download}\n' "$@" 2>&1)"
  local h; h() { printf '%s' "$out" | tr -d '\r' | awk -F': ' -v n="$1" 'tolower($1)==n {print $2; exit}'; }
  printf '%-34s %s ce=%s vary=%s etag=%s cr=%s %s\n' "$label" "$(printf '%s' "$out" | head -1 | cut -d' ' -f2)" \
    "$(h content-encoding)" "$(h vary)" "$(h etag)" "$(h content-range)" "$(printf '%s' "$out" | grep -o 'WIRE=.*')"
}
echo "# port $port"
echo "## content types, 20000 bytes, Accept-Encoding: $AE_ALL"
for t in application/json application/geo+json application/vnd.mapbox-vector-tile text/html application/javascript text/css \
  image/svg+xml image/png image/jpeg image/webp image/tiff application/octet-stream application/zip text/plain \
  application/xml application/x-protobuf application/wasm text/event-stream; do
  req "$t" -H "Accept-Encoding: $AE_ALL" "$host/x?size=20000&type=${t//+/%2B}"
done
echo "## Accept-Encoding preference (json, 20000 bytes)"
for ae in "gzip, deflate, br, zstd" "gzip, br" "br, gzip" "gzip" "br" "zstd" "deflate" "identity" "gzip;q=0, br" "br;q=0.1, gzip;q=0.9" "*"; do
  req "AE: $ae" -H "Accept-Encoding: $ae" "$host/x?size=20000"
done
req "no Accept-Encoding header" -H "Accept-Encoding:" "$host/x?size=20000"
echo "## minimum size (json, AE all)"
for n in 500 1000 1023 1024 1025 1100 2000; do req "size=$n" -H "Accept-Encoding: $AE_ALL" "$host/x?size=$n"; done
echo "## ETag, Range, HEAD, already compressed (json 20000, AE gzip)"
req "etag=1" -H "Accept-Encoding: gzip" "$host/x?size=20000&etag=1"
req "etag=1 + If-None-Match" -H "Accept-Encoding: gzip" -H 'If-None-Match: "lab-etag"' "$host/x?size=20000&etag=1"
req "range=1 Range: bytes=0-99" -H "Accept-Encoding: gzip" -H "Range: bytes=0-99" "$host/x?size=20000&range=1"
req "range=1 Range, AE: identity" -H "Accept-Encoding: identity" -H "Range: bytes=0-99" "$host/x?size=20000&range=1"
req "range=1 no Range, AE gzip" -H "Accept-Encoding: gzip" "$host/x?size=20000&range=1"
req "range=1 tiff Range" -H "Accept-Encoding: gzip" -H "Range: bytes=0-99" "$host/x?size=20000&range=1&type=image/tiff"
req "pre=gzip, AE gzip" -H "Accept-Encoding: gzip" "$host/x?size=20000&pre=gzip"
req "pre=gzip, AE br" -H "Accept-Encoding: br" "$host/x?size=20000&pre=gzip"
req "pre=gzip, no AE" -H "Accept-Encoding:" "$host/x?size=20000&pre=gzip"
req "request Cache-Control: no-transform" -H "Accept-Encoding: gzip" -H "Cache-Control: no-transform" "$host/x?size=20000"
echo "## SSE (5 events, 0.5 s apart; arrival time of each line, and the response headers)"
curl -sS -N --noproxy '*' --cacert "$LAB/.work/certs/ca.crt" --connect-to "::127.0.0.1:$port" -H "Accept-Encoding: $AE_ALL" -D /tmp/hot222-sse-h.$$ \
  "$host/events?sse=5" | python3 -I -c '
import sys, time
t0 = time.time()
for line in sys.stdin.buffer:
    if line.strip(): print("  %.2f s  %r" % (time.time() - t0, line.strip()[:40]))'
tr -d '\r' < /tmp/hot222-sse-h.$$ | grep -i '^\(content-encoding\|content-type\|vary\|transfer-encoding\)' | sed 's/^/  /'
rm -f /tmp/hot222-sse-h.$$
echo "## streamed body that is compressible (trickle: 2600 bytes over 15 s, AE br): arrival of the first byte and the last"
curl -sS -N --noproxy '*' --cacert "$LAB/.work/certs/ca.crt" --connect-to "::127.0.0.1:$port" -H "Accept-Encoding: br" -o /dev/null \
  -w '  status %{http_code}, first byte after %{time_starttransfer} s, done after %{time_total} s, %{size_download} bytes on the wire\n' "$host/x?trickle=15&size=2600"
echo "## Accept-Encoding seen by the backend (X-Seen-AE response header)"
for ae in "gzip, deflate, br, zstd" "br" "identity" "gzip;q=0.5"; do
  v="$(curl -sS --noproxy '*' --cacert "$LAB/.work/certs/ca.crt" --connect-to "::127.0.0.1:$port" -H "Accept-Encoding: $ae" -D - -o /dev/null \
    "$host/x?size=20000&seen_ae=1" | tr -d '\r' | awk -F': ' 'tolower($1)=="x-seen-ae" {print $2}')"
  echo "client sent [$ae] -> backend got [$v]"
done
v="$(curl -sS --noproxy '*' --cacert "$LAB/.work/certs/ca.crt" --connect-to "::127.0.0.1:$port" -H "Accept-Encoding:" -D - -o /dev/null "$host/x?size=20000&seen_ae=1" | tr -d '\r' | awk -F': ' 'tolower($1)=="x-seen-ae" {print $2}')"
echo "client sent no header -> backend got [$v]"
rm -f /tmp/hot222-comp-body.$$
