#!/bin/bash
# TLS without SNI, with an unknown name, and plain HTTP with an unknown Host. Usage: checks/sni.sh HTTP_PORT HTTPS_PORT
# nginx 18080 18443, Envoy 28080 28443. Loopback only.
LAB="$(cd "$(dirname "$0")/.." && pwd)"
http="$1"; https="$2"
echo "## TLS handshake, no SNI (openssl s_client without -servername): subject of the certificate served, or the error"
echo | openssl s_client -connect 127.0.0.1:$https -noservername 2>&1 | grep -E "^subject=|subject=|alert|error|Verification|Protocol  |no peer" | head -4
echo "## TLS handshake, SNI = unknown.example.org"
echo | openssl s_client -connect 127.0.0.1:$https -servername unknown.example.org 2>&1 | grep -E "subject=|alert|error|Protocol  |no peer" | head -4
echo "## HTTPS request to an IP-style name: curl https://127.0.0.1 (no SNI, Host 127.0.0.1)"
curl -sS -k --noproxy '*' --max-time 10 -o /dev/null -w 'status %{http_code}, ssl_verify %{ssl_verify_result}\n' https://127.0.0.1:$https/ 2>&1
echo "## HTTPS, unknown SNI and Host, certificate not verified (-k)"
curl -sS -k --noproxy '*' --max-time 10 --connect-to "::127.0.0.1:$https" -o /dev/null -w 'status %{http_code}\n' https://unknown.example.org/ 2>&1
echo "## HTTPS, known name, with no SNI is the same as the first case; known name with SNI:"
curl -sS --noproxy '*' --cacert "$LAB/.work/certs/ca.crt" --connect-to "::127.0.0.1:$https" -o /dev/null -w 'status %{http_code}\n' https://stac.ai.hotosm.org/stac/x 2>&1
echo "## plain HTTP, unknown Host"
curl -sS --noproxy '*' --max-time 10 -o /dev/null -w 'status %{http_code}\n' -H 'Host: unknown.example.org' http://127.0.0.1:$http/ 2>&1
echo "## plain HTTP, no Host header value (health check style: GET / with Host: 127.0.0.1)"
curl -sS --noproxy '*' --max-time 10 -o /dev/null -w 'status %{http_code}\n' http://127.0.0.1:$http/ 2>&1
echo "## plain HTTP, GET /healthz and /ready"
for p in /healthz /ready; do curl -sS --noproxy '*' --max-time 10 -o /dev/null -w "$p status %{http_code}\n" http://127.0.0.1:$http$p 2>&1; done
