#!/bin/bash
# Live Envoy route settings. Usage: checks/live-route-config.sh   (own short port-forward on 19001)
# Prints, per route: timeout, idle_timeout, request headers removed, per-route compressor filters. Read-only.
LAB="$(cd "$(dirname "$0")/.." && pwd)"
pod="$("$LAB/lab.sh" k -n envoy-gateway-system get pod -l app.kubernetes.io/component=proxy -o jsonpath='{.items[0].metadata.name}')"
"$LAB/lab.sh" k -n envoy-gateway-system port-forward "pod/$pod" 19001:19000 >/dev/null 2>&1 &
pf=$!
for i in 1 2 3 4 5 6 7 8 9 10; do curl -s -o /dev/null http://127.0.0.1:19001/ready && break; sleep 1; done
curl -s http://127.0.0.1:19001/config_dump?resource=dynamic_route_configs | python3 -I -c '
import json, sys
d = json.load(sys.stdin)
for rc in d["configs"]:
    for vh in rc.get("route_config", {}).get("virtual_hosts", []):
        for r in vh["routes"]:
            a = r.get("route", {})
            print("%-70s timeout=%s idle=%s rm_req=%s per_filter=%s" % (r["name"][:70], a.get("timeout"), a.get("idle_timeout"),
                  r.get("request_headers_to_remove"), sorted(k for k in r.get("typed_per_filter_config", {}) if "compressor" in k)))
' | grep -E "processing|s3_stage|stac_ai|live_field|api_imagery" | sort -u
kill $pf 2>/dev/null; wait $pf 2>/dev/null; true
