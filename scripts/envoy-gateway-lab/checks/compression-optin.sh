#!/bin/bash
# Compression is opt-in per route. Usage: checks/compression-optin.sh HTTPS_PORT   (nginx 18443, Envoy 28443)
# (a) GeoJSON from an app that compresses itself (backend option gz=1: gzip only if the request asks) on the STAC host:
#     must arrive gzip-compressed exactly once and decode to the original (sha256 equals X-Body-Sha256).
# (b) the S3 host must hand "Accept-Encoding: identity" (and other values) to the backend unchanged.
# (c) the opt-in route (processing.drone.hotosm.org, envoy/policies/03) compresses JSON on Envoy. nginx compresses every
#     route by its global config, so it is only shown for comparison. A route without opt-in (predict wildcard) and the S3 route are shown too.
#     In (a) the nginx row "AE br" is nginx brotli-compressing a plain answer (the script only decodes gzip), not a failure.
set -uo pipefail
LAB="$(cd "$(dirname "$0")/.." && pwd)"
port="$1"
c() { curl -sS --noproxy '*' --cacert "$LAB/.work/certs/ca.crt" --connect-to "::127.0.0.1:$port" --max-time 30 "$@"; }
hdr() { tr -d '\r' | awk -F': ' -v n="$1" 'tolower($1)==n {print $2; exit}'; }
echo "# port $port"
echo "## (a) GeoJSON, app compresses itself (gz=1), STAC host"
for ae in "gzip, br" "gzip" "identity" "br"; do
  f=$LAB/.work/body.$$
  h="$(c -D - -o $f -H "Accept-Encoding: $ae" "https://stac.ai.hotosm.org/stac/x?size=20000&type=application/geo%2Bjson&gz=1&seen_ae=1")"
  ce="$(printf '%s' "$h" | hdr content-encoding)"; want="$(printf '%s' "$h" | hdr x-body-sha256)"
  python3 -I - "$f" "$ce" "$want" "$ae" "$(printf '%s' "$h" | hdr x-seen-ae)" <<'P'
import gzip, hashlib, sys
f, ce, want, ae, seen = sys.argv[1:6]
raw = open(f, "rb").read()
if ce == "gzip":
    once = gzip.decompress(raw)
    twice = once[:2] == b"\x1f\x8b"
    ok = hashlib.sha256(once).hexdigest() == want and not twice
    print(f"AE [{ae}] backend saw [{seen}]: Content-Encoding={ce}, wire {len(raw)} B, decoded {len(once)} B, gzip inside gzip: {twice}, sha256 matches: {ok}")
else:
    print(f"AE [{ae}] backend saw [{seen}]: Content-Encoding={ce or 'none'}, wire {len(raw)} B, sha256 matches: {hashlib.sha256(raw).hexdigest() == want}")
P
done
echo "## (b) S3 host: Accept-Encoding seen by the backend"
for ae in "identity" "gzip, deflate, br" "gzip;q=0.5"; do
  v="$(c -D - -o /dev/null -H "Accept-Encoding: $ae" "https://s3.stage.imagery.hotosm.org/x?size=2000&seen_ae=1" | hdr x-seen-ae)"
  echo "client sent [$ae] -> backend got [$v]"
done
echo "## (c) opt-in route processing.drone (JSON 20000 B, AE gzip, br) and a route without opt-in (predict wildcard)"
for u in "https://processing.drone.hotosm.org/ui/x?size=20000" "https://model-a.predict.ai.hotosm.org/v1/x?size=20000" "https://s3.stage.imagery.hotosm.org/x?size=20000"; do
  for ae in "gzip, br" "identity"; do
    h="$(c -D - -o $LAB/.work/b2.$$ -w 'WIRE=%{size_download}\n' -H "Accept-Encoding: $ae" "$u")"
    echo "${u#https://} AE [$ae]: $(printf '%s' "$h" | head -1 | tr -d '\r') ce=$(printf '%s' "$h" | hdr content-encoding) vary=$(printf '%s' "$h" | hdr vary) $(printf '%s' "$h" | grep -o 'WIRE=.*')"
  done
done
rm -f $LAB/.work/body.$$ $LAB/.work/b2.$$
