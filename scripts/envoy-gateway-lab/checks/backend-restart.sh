#!/bin/bash
# Backend restart under load. Usage: checks/backend-restart.sh HTTPS_PORT LABEL [REPLICAS=1] [SECONDS=60]
#   HTTPS_PORT: nginx 18443, Envoy 28443. The target host is stac.ai.hotosm.org (backend deployment hot222-backend in fair-prod).
# Sends 10 requests per second (GET /stac/x?size=200, each on a new connection) for SECONDS seconds. After 15 s the backend pod
# is deleted: exactly ONE pod, the first one `kubectl get pod -l app=hot222-backend` lists (the name of the pod it deletes is printed). With REPLICAS=2 the deployment is first scaled to 2 and set back to 1 at the end.
# Prints statuses per second-bin and totals. Output also in results/evidence-1c2/restart-LABEL.txt.
set -uo pipefail
LAB="$(cd "$(dirname "$0")/.." && pwd)"
port="$1"; label="$2"; replicas="${3:-1}"; secs="${4:-60}"
mkdir -p "$LAB/results/evidence-1c2"
out="$LAB/results/evidence-1c2/restart-$label.txt"
k() { "$LAB/lab.sh" k -n fair-prod "$@"; }
if [ "$replicas" != 1 ]; then
  k scale deploy/hot222-backend --replicas="$replicas" >/dev/null
  k rollout status deploy/hot222-backend --timeout=90s >/dev/null
  sleep 3
fi
trap 'k scale deploy/hot222-backend --replicas=1 >/dev/null 2>&1; k rollout status deploy/hot222-backend --timeout=90s >/dev/null 2>&1' EXIT
( sleep 15
  pods="$(k get pod -l app=hot222-backend -o name | wc -l | tr -d ' ')"
  victim="$(k get pod -l app=hot222-backend -o name | head -1)"
  echo "# $pods backend pod(s) running; deleting only $victim at $(date -u +%T)" >&2
  k delete "$victim" --wait=false >&2 ) &
python3 -I - "$port" "$LAB/.work/certs/ca.crt" "$secs" "$replicas" "$label" <<'P' 2>&1 | tee "$out"
import collections, http.client, socket, ssl, sys, threading, time
port, ca, secs, replicas, label = int(sys.argv[1]), sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5]
ctx = ssl.create_default_context(cafile=ca)
results = []
def one(t0):
    t = time.time()
    try:
        raw = socket.create_connection(("127.0.0.1", port), timeout=20)
        s = ctx.wrap_socket(raw, server_hostname="stac.ai.hotosm.org")
        s.sendall(b"GET /stac/x?size=200 HTTP/1.1\r\nHost: stac.ai.hotosm.org\r\nConnection: close\r\n\r\n")
        data = b""
        while True:
            part = s.recv(65536)
            if not part: break
            data += part
        code = data.split(b" ", 2)[1].decode() if data else "empty"
    except Exception as e:
        code = type(e).__name__
    results.append((int(t - t0), code, time.time() - t))
t0 = time.time(); threads = []
for i in range(secs * 10):
    th = threading.Thread(target=one, args=(t0,)); th.start(); threads.append(th)
    time.sleep(max(0, t0 + (i + 1) / 10 - time.time()))
for th in threads: th.join()
total = collections.Counter(c for _, c, _ in results)
print(f"# {label}: replicas={replicas}, {len(results)} requests in {secs} s")
print("totals:", dict(total))
bad = sorted(set(sec for sec, c, _ in results if c != "200"))
print("seconds with a non-200 answer:", bad if bad else "none")
for sec in bad:
    print(f"  second {sec}:", dict(collections.Counter(c for s, c, _ in results if s == sec)))
slow = max(d for *_, d in results)
print(f"slowest request: {slow:.2f} s")
P
