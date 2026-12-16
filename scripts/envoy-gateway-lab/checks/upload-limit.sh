#!/bin/bash
# Upload limit check. Usage: checks/upload-limit.sh HTTPS_PORT   (nginx 18443, Envoy 28443)
# On https://stac.ai.hotosm.org/stac/ (nginx: 100 MiB limit; Envoy: whatever policy is applied to the route stac-ai):
#   a POST of 99 MiB, 100 MiB, 101 MiB and 300 MiB with Content-Length; a chunked POST of 99 MiB and 101 MiB
#   (no Content-Length); a websocket echo on the same route. One line each: status, seconds, bytes sent.
set -uo pipefail
LAB="$(cd "$(dirname "$0")/.." && pwd)"
port="$1"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
c() { curl -sS --noproxy '*' --cacert "$LAB/.work/certs/ca.crt" --connect-to "::127.0.0.1:$port" --http1.1 -H 'Expect:' --max-time 120 "$@"; }
for m in 99 100 101 300; do
  head -c $((m * 1048576)) /dev/zero > "$tmp/f$m"
  printf '%-34s ' "POST $m MiB, Content-Length"
  c -o /dev/null -X POST -T "$tmp/f$m" -w 'status %{http_code}, %{time_total} s, %{size_upload} bytes sent\n' https://stac.ai.hotosm.org/stac/upload 2>&1 | tail -1
done
for m in 99 101; do
  printf '%-34s ' "POST $m MiB, chunked"
  c -o /dev/null -X POST -T - -H 'Transfer-Encoding: chunked' -w 'status %{http_code}, %{time_total} s, %{size_upload} bytes sent\n' \
    https://stac.ai.hotosm.org/stac/upload < "$tmp/f$m" 2>&1 | tail -1
done
printf '%-34s ' "websocket echo on /stac/ws"
python3 -I - "$port" "$LAB/.work/certs/ca.crt" <<'P'
import base64, os, socket, ssl, sys
port, ca = int(sys.argv[1]), sys.argv[2]
ctx = ssl.create_default_context(cafile=ca)
try:
    raw = socket.create_connection(("127.0.0.1", port), timeout=10)
    s = ctx.wrap_socket(raw, server_hostname="stac.ai.hotosm.org")
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall(("GET /stac/ws HTTP/1.1\r\nHost: stac.ai.hotosm.org\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
               f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
    head = b""
    while b"\r\n\r\n" not in head:
        part = s.recv(4096)
        if not part: break
        head += part
    status = head.split(b"\r\n")[0].decode(errors="replace")
    if " 101 " not in status:
        print("no upgrade:", status); sys.exit()
    mask = os.urandom(4)
    s.sendall(bytes([0x81, 0x80 | 5]) + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(b"hello")))
    echo = s.recv(64)
    print("upgrade ok:", status, "| echo", echo[2:7])
except Exception as e:
    print("failed:", type(e).__name__, e)
P
