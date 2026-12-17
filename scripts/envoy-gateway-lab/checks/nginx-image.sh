#!/bin/bash
# Do HOT's amd64 controller image and the fallback run on the lab's arm64 node?
# Starts both binaries and serves requests through nginx's Lua module, in a pod. Needs ./lab.sh up.
set -euo pipefail
LAB="$(cd "$(dirname "$0")/.." && pwd)"
. "$LAB/versions.env"
POD=nginx-image-check

in_pod='
echo "uname -m: $(uname -m)"
/nginx-ingress-controller --version || exit 1
cat > /tmp/t.conf <<CONF
pid /tmp/t.pid; error_log /dev/stderr warn; worker_processes 1;
events {}
http {
  access_log off; client_body_temp_path /tmp/b; proxy_temp_path /tmp/p;
  server { listen 8099; location / { content_by_lua_block {
    local s = 0; for i = 1, 1000000 do s = s + i end
    ngx.say("lua ok, sum ", s, ", ", jit.version, " ", jit.arch)
  } } }
}
CONF
nginx -t -c /tmp/t.conf || exit 1
nginx -c /tmp/t.conf -g "daemon off;" &
sleep 4
for i in 1 2 3; do curl -fsS -m 10 http://127.0.0.1:8099/ || exit 1; done
nginx -c /tmp/t.conf -s quit; wait'

failed=0
trap '"$LAB/lab.sh" k delete pod "$POD" --ignore-not-found --wait >/dev/null' EXIT
for image in "$NGINX_IMAGE" "$NGINX_FALLBACK_IMAGE"; do
  echo "## $image"
  "$LAB/lab.sh" k run "$POD" --image="$image" --restart=Never --command -- sh -c "$in_pod" >/dev/null
  if "$LAB/lab.sh" k wait "pod/$POD" --for=jsonpath='{.status.phase}'=Succeeded --timeout=240s >/dev/null 2>&1; then
    echo "result: runs"
  else
    echo "result: FAILED"; failed=1
    "$LAB/lab.sh" k get events --field-selector "involvedObject.name=$POD" || true
  fi
  "$LAB/lab.sh" k logs "$POD" || true
  "$LAB/lab.sh" k delete pod "$POD" --wait >/dev/null
done
exit $failed
