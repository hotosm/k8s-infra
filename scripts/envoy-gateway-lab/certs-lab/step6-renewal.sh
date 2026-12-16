#!/bin/bash
# Step 6: forced renewal (cmctl-style Issuing condition) under a request loop; does Envoy pick the new certificate up?
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
evstart 06-renewal.txt
STOP="$W/loop.stop"; LOOPOUT="$W/loop6.out"; POLL="$W/poll6.out"
T0F="$W/t0-6.out"; rm -f "$STOP" "$LOOPOUT" "$POLL" "$T0F"

cat <<EOC | k apply -f - >/dev/null
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: renew-tls, namespace: $NSG}
spec: {secretName: renew-tls, dnsNames: [renew.lab.example], issuerRef: {kind: ClusterIssuer, name: lab-ca}}
EOC
waitfor "renew-tls Ready" 60 cert_ready $NSG renew-tls >/dev/null
cat <<EOG | k apply -f - >/dev/null
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: plain, namespace: $NSG}
spec:
  gatewayClassName: envoy
  infrastructure:
    parametersRef: {group: gateway.envoyproxy.io, kind: EnvoyProxy, name: plain-proxy}
  listeners:
  - name: renew
    hostname: renew.lab.example
    port: 8443
    protocol: HTTPS
    tls: {mode: Terminate, certificateRefs: [{name: renew-tls}]}
    allowedRoutes: {namespaces: {from: All}}
EOG
route plain r-renew renew.lab.example
waitfor "renew served" 90 bash -c "[ \"\$($LAB/certs-lab/probe.sh renew.lab.example $PPORT)\" = ok ]" >/dev/null
sleep 5
PODSEL='gateway.envoyproxy.io/owning-gateway-name=plain'
pods0="$(k -n envoy-gateway-system get pod -l $PODSEL -o jsonpath='{.items[0].metadata.uid} {.items[0].status.containerStatuses[*].restartCount}')"
note "Envoy pod (uid, restart counts of its containers) before: $pods0"

# poller: one line per change of the Secret's serial, with the time it was seen
( last=""; while [ ! -e "$STOP" ]; do
    s="$(secret_serial $NSG renew-tls 2>/dev/null || true)"
    [ -z "$s" ] || [ "$s" = "$last" ] || { echo "$(now) $s" >>"$POLL"; last="$s"; }
    sleep 0.5
  done ) &
POLLPID=$!
python3 "$C/loop.py" renew.lab.example $PPORT "$STOP" 600 >"$LOOPOUT" 2>&1 &
LOOPPID=$!
sleep 6
for n in 1 2 3; do
  s0="$(secret_serial $NSG renew-tls)"
  T0="$(now)"
  k -n $NSG get certificate renew-tls -o json | jq --arg t "$(date -u +%FT%TZ)" \
    '.status.conditions += [{type:"Issuing",status:"True",reason:"ManuallyTriggered",message:"forced by the lab (like cmctl renew)",lastTransitionTime:$t}]' \
    | k replace --subresource=status -f - >/dev/null
  echo "$T0" >>"$T0F"
  note "renewal $n forced at $T0 (old serial $s0)"
  waitfor "Secret serial changes ($n)" 120 bash -c "[ \"\$($LAB/lab.sh k -n $NSG get secret renew-tls -o jsonpath='{.data.tls\\.crt}' | base64 -d | openssl x509 -noout -serial | cut -d= -f2)\" != $s0 ]" >/dev/null
  waitfor "loop sees certificate $n" 60 bash -c "[ \$(grep -c '^new cert' $LOOPOUT) -ge $((n + 1)) ]" >/dev/null || true
  sleep 4
done
sleep 4
touch "$STOP"; wait $LOOPPID || true; wait $POLLPID || true
cat "$LOOPOUT" >>"$EVF"; echo "--- poller (time, serial of the Secret)" >>"$EVF"; cat "$POLL" >>"$EVF"
summary="$(grep '^SUMMARY' "$LOOPOUT" | sed 's/^SUMMARY //')"
expect "new connections: failures" "$(jq '.new.fail' <<<"$summary")" 0
expect "new connections: distinct certificates seen (start + 3 renewals)" "$(jq '.new.certs|length' <<<"$summary")" 4
expect "keep-alive connection: failures" "$(jq '.keep.fail' <<<"$summary")" 0
expect "keep-alive connection: reconnects" "$(jq '.keep.reconnects' <<<"$summary")" 0
note "requests sent: new=$(jq '.new.n' <<<"$summary") keep=$(jq '.keep.n' <<<"$summary")"
# delays: time the Secret changed (poller) to time a NEW connection first got the new certificate
python3 - "$POLL" "$LOOPOUT" "$T0F" <<'PY' | tee -a "$EVF"
import sys,re
poll=[float(l.split()[0]) for l in open(sys.argv[1])]
seen=[float(m.group(1)) for l in open(sys.argv[2]) if (m:=re.match(r'new cert \S+ first seen ([\d.]+)',l))]
keep=[float(m.group(1)) for l in open(sys.argv[2]) if (m:=re.match(r'keep cert \S+ first seen ([\d.]+)',l))]
t0=[float(l) for l in open(sys.argv[3])]
print("forced -> first NEW connection that got the new certificate (includes issuing; request loop step 0.1 s):")
for i,(a,s) in enumerate(zip(t0,seen[1:]),1): print(f"  renewal {i}: {s-a:.1f} s")
print("Secret change seen by the poller -> new certificate served (negative = Envoy was ahead of the 0.5 s kubectl poller):")
for i,(p,s) in enumerate(zip(poll[1:],seen[1:]),1): print(f"  renewal {i}: {s-p:+.1f} s")
print(f"keep-alive connection saw {len(keep)} certificate(s): it stays on the one it started with (expected 1)")
PY
pods1="$(k -n envoy-gateway-system get pod -l $PODSEL -o jsonpath='{.items[0].metadata.uid} {.items[0].status.containerStatuses[*].restartCount}')"
expect "Envoy pod and restart counts unchanged" "$pods1" "$pods0"
final="$(tv "$(tlsinfo renew.lab.example $PPORT)" serial)"
expect "served serial = Secret serial at the end" "$final" "$(secret_serial $NSG renew-tls)"
endstep
