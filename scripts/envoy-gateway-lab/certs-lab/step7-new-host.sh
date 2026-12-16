#!/bin/bash
# Step 7: add a listener to a Gateway that is serving; the 64-listener limit against HOT's host count.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
evstart 07-new-host.txt
trap '$LAB/lab.sh k -n cert-manager scale deploy cert-manager --replicas=1 >/dev/null 2>&1 || true' EXIT
SA="$W/stop7a"; SC="$W/stop7c"; SD="$W/stop7d"; rm -f "$SA" "$SC" "$SD" "$W"/loop7-*.out
gw_set "${BASE[@]}"; gw_apply
for s in late1-tls late2-tls; do k -n $NSG delete certificate $s --ignore-not-found >/dev/null; k -n $NSG delete secret $s --ignore-not-found >/dev/null; done
route certlab r-late normal.lab.example a.wild.lab.example late1.lab.example late2.lab.example
waitfor "base serving" 60 bash -c "[ \"\$($LAB/certs-lab/probe.sh normal.lab.example)\" = ok ]" >/dev/null
EPOD0="$(k -n envoy-gateway-system get pod -l gateway.envoyproxy.io/owning-gateway-name=certlab -o jsonpath='{.items[0].metadata.uid} {.items[0].status.containerStatuses[*].restartCount}')"

python3 "$C/loop.py" normal.lab.example $PORT "$SA" 300 >"$W/loop7-normal.out" 2>&1 & PA=$!
python3 "$C/loop.py" a.wild.lab.example $PORT "$SA" 300 >"$W/loop7-wild.out" 2>&1 & PB=$!
sleep 6

say "7a: add listener late1 while cert-manager is running"
python3 "$C/loop.py" late1.lab.example $PORT "$SC" 120 >"$W/loop7-late1.out" 2>&1 & PC=$!
TA="$(now)"; gw_add 'late1|late1.lab.example|late1-tls|'; gw_apply
waitfor "late1 serves" 60 bash -c "grep -q '^new cert' $W/loop7-late1.out" >/dev/null
sleep 2; touch "$SC"; wait $PC || true
note "late1: listener applied at $TA"
note "late1: first failures/first success from the loop: $(grep -c 'new FAIL' "$W/loop7-late1.out") failed handshakes, then $(grep -m1 '^new cert' "$W/loop7-late1.out" | sed 's/.*first seen //') (first success; applied at $TA)"
expect "late1 Certificate Ready" "$(cert_ready $NSG late1-tls && echo ready || echo not)" ready
expect "late1 listener Programmed" "$(lcond certlab late1 Programmed | cut -d';' -f1)" True

say "7b: cert-manager is down (stands in for a certificate that is not ready), add listener late2"
k -n $CM scale deploy cert-manager --replicas=0 >/dev/null
waitfor "cert-manager pod gone" 60 bash -c "[ -z \"\$($LAB/lab.sh k -n $CM get pod -l app.kubernetes.io/component=controller -o name)\" ]" >/dev/null
python3 "$C/loop.py" late2.lab.example $PORT "$SD" 200 >"$W/loop7-late2.out" 2>&1 & PD=$!
TB="$(now)"; gw_add 'late2|late2.lab.example|late2-tls|'; gw_apply
sleep 25
{ echo "--- conditions while late2 has no certificate"; k -n $NSG get gateway certlab -o json | jq -r '.status.conditions[] | "gateway \(.type)=\(.status) \(.reason)"; (.status.listeners[] | .name as $n | .conditions[] | select(.type=="Programmed" or .type=="ResolvedRefs") | "listener \($n) \(.type)=\(.status) \(.reason) \(.message)")' 2>/dev/null || k -n $NSG get gateway certlab -o json | jq -r '.status.listeners[] | .name as $n | .conditions[] | "listener \($n) \(.type)=\(.status) \(.reason) \(.message)"'; } >>"$EVF"
note "late2 while its Secret is missing: Programmed=$(lcond certlab late2 Programmed) ResolvedRefs=$(lcond certlab late2 ResolvedRefs)"
expect "late2 listener Programmed while no Secret" "$(lcond certlab late2 Programmed | cut -d';' -f1)" False
expect "late2 handshake while no Secret" "$(tv "$(tlsinfo late2.lab.example)" handshake)" FAILED
for h in normal.lab.example a.wild.lab.example late1.lab.example; do
  expect "$h still serves while late2 has no certificate" "$(tv "$(tlsinfo $h)" handshake)" ok
done
expect "normal listener still Programmed" "$(lcond certlab normal Programmed | cut -d';' -f1)" True
note "Gateway Programmed while one listener is invalid: $(k -n $NSG get gateway certlab -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}/{.status.conditions[?(@.type=="Programmed")].reason}')"
TU="$(now)"; k -n $CM scale deploy cert-manager --replicas=1 >/dev/null
waitfor "late2 serves" 150 bash -c "grep -q '^new cert' $W/loop7-late2.out" >/dev/null
sleep 2; touch "$SD"; wait $PD || true
note "cert-manager started at $TU; late2 first served at $(grep -m1 '^new cert' "$W/loop7-late2.out" | sed 's/.*first seen //') (late2 applied at $TB)"
note "late2: $(grep -c 'new FAIL' "$W/loop7-late2.out") failed handshakes before the certificate was served"
python3 - "$TU" "$W/loop7-late2.out" <<'PY' | tee -a "$EVF"
import re,sys
tu=float(sys.argv[1]); t=[float(m.group(1)) for l in open(sys.argv[2]) if (m:=re.match(r'new cert \S+ first seen ([\d.]+)',l))]
print(f"cert-manager scaled up -> late2 served: {t[0]-tu:.1f} s (pod start + leader election + issue + Envoy)")
PY

say "7c: remove both listeners again: what happens to their Certificates and Secrets"
sleep 3; touch "$SA"; wait $PA || true; wait $PB || true
gw_set "${BASE[@]}"; gw_apply; sleep 10
expect "Certificates late1/late2 after the listeners are removed" "$(k -n $NSG get certificate late1-tls late2-tls -o name 2>/dev/null | wc -l | tr -d ' ')" 0
expect "Secrets late1/late2 after the listeners are removed" "$(k -n $NSG get secret late1-tls late2-tls -o name | wc -l | tr -d ' ')" 2

for f in normal wild; do
  cat "$W/loop7-$f.out" >>"$EVF"
  s="$(grep '^SUMMARY' "$W/loop7-$f.out" | sed 's/^SUMMARY //')"
  expect "$f loop (new connections): failures" "$(jq '.new.fail' <<<"$s")" 0
  expect "$f loop (keep-alive): failures" "$(jq '.keep.fail' <<<"$s")" 0
  expect "$f loop (keep-alive): reconnects" "$(jq '.keep.reconnects' <<<"$s")" 0
  expect "$f loop: only one certificate seen" "$(jq '.new.certs|length' <<<"$s")" 1
  note "$f loop sent new=$(jq '.new.n' <<<"$s") keep=$(jq '.keep.n' <<<"$s") requests over the whole step"
done
expect "Envoy pod and restart counts unchanged" "$(k -n envoy-gateway-system get pod -l gateway.envoyproxy.io/owning-gateway-name=certlab -o jsonpath='{.items[0].metadata.uid} {.items[0].status.containerStatuses[*].restartCount}')" "$EPOD0"
cat "$W/loop7-late1.out" "$W/loop7-late2.out" >>"$EVF"

say "7d: the 64-listener limit"
expect "maxItems of Gateway.spec.listeners in the lab's CRD" "$(k get crd gateways.gateway.networking.k8s.io -o json | jq '[.spec.versions[] | select(.name=="v1") | .schema.openAPIV3Schema.properties.spec.properties.listeners.maxItems][0]')" 64
hosts="$(k get ingress -A -o json | jq -r '[.items[] | select(.spec.ingressClassName != "certlab-none") | ((.spec.rules // [])[].host), ((.spec.tls // [])[].hosts[]?)] | unique | .[]')"
cap "distinct hosts in the lab's rendered Ingresses (rules and tls hosts)" echo "$hosts"
expect "distinct hosts in the lab's Ingresses" "$(grep -c . <<<"$hosts")" 9
expect "HTTPS listeners on the lab's shared Gateway" "$(k -n gateway-system get gateway hot-gateway -o json | jq '[.spec.listeners[] | select(.protocol=="HTTPS")] | length')" 9
note "9 of 64 listeners (14 %), plus 1 HTTP listener = 10 on the shared Gateway. Room for 54 more."
cap "ListenerSet CRD in the lab (Gateway API 1.6.1 experimental)" k get crd listenersets.gateway.networking.k8s.io -o name
cap "cert-manager 1.17.1 shim: kinds it syncs (source, not run)" bash -c "curl -sf https://raw.githubusercontent.com/cert-manager/cert-manager/v1.17.1/pkg/controller/certificate-shim/sync.go | grep -n 'case \*networkingv1.Ingress\|case \*gwapi\.' | head"
endstep
