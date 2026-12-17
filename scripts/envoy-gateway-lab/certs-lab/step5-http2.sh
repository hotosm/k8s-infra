#!/bin/bash
# Step 5: HTTP/2 and certificate layouts on a second Gateway "plain" (no issuer annotation, standalone Certificates).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
evstart 05-http2.txt
note "memory before the second Gateway: $(docker --context rancher-desktop stats --no-stream --format '{{.MemUsage}}' hot222-k3s)"

mkcert() { # mkcert NAME DNS...
  local n=$1 d; shift
  { cat <<EOC
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: $n, namespace: $NSG}
spec:
  secretName: $n
  dnsNames:
EOC
    for d in "$@"; do echo "  - '$d'"; done
    echo "  issuerRef: {kind: ClusterIssuer, name: lab-ca}"; } | k apply -f - >/dev/null
}
# pgw_apply LISTENER...: each "name|host|secret"; Gateway "plain", port 8443
pgw_apply() {
  { cat <<EOG
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: plain, namespace: $NSG}
spec:
  gatewayClassName: envoy
  infrastructure:
    parametersRef: {group: gateway.envoyproxy.io, kind: EnvoyProxy, name: plain-proxy}
  listeners:
EOG
    local l n h s
    for l in "$@"; do IFS='|' read -r n h s <<<"$l"
      cat <<EOG
  - name: $n
    hostname: '$h'
    port: 8443
    protocol: HTTPS
    tls: {mode: Terminate, certificateRefs: [{name: $s}]}
    allowedRoutes: {namespaces: {from: All}}
EOG
    done; } | k apply -f - >/dev/null
}
ALLHOSTS=(a1.h2.lab.example a2.h2.lab.example b1.h2.lab.example b2.h2.lab.example c1.c.h2.lab.example c2.c.h2.lab.example
  d1.h2.lab.example d2.h2.lab.example z.e.h2.lab.example e1.e.h2.lab.example)

say "certificates (all from the local CA, standalone, so no Gateway annotation is involved)"
mkcert a1-tls a1.h2.lab.example; mkcert a2-tls a2.h2.lab.example
mkcert b-tls b1.h2.lab.example b2.h2.lab.example
mkcert cw-tls '*.c.h2.lab.example'
mkcert d-tls d1.h2.lab.example d1x.h2.lab.example; mkcert d2-tls d2.h2.lab.example
mkcert ew-tls '*.e.h2.lab.example'; mkcert e1-tls e1.e.h2.lab.example
for c in a1-tls a2-tls b-tls cw-tls d-tls d2-tls ew-tls e1-tls; do waitfor "$c Ready" 90 cert_ready $NSG $c >/dev/null; done
pgw_apply 'a1|a1.h2.lab.example|a1-tls'
route plain r-h2 "${ALLHOSTS[@]}"
waitfor "plain Gateway programmed" 120 bash -c "[ \"\$($LAB/lab.sh k -n $NSG get gateway plain -o jsonpath='{.status.conditions[?(@.type==\"Programmed\")].status}')\" = True ]" >/dev/null
note "memory with two own proxies: $(docker --context rancher-desktop stats --no-stream --format '{{.MemUsage}}' hot222-k3s)"

# layout NAME EXPECTED_ALPN LISTENER...   (probes every hostname that the listeners serve; the wildcard layout also probes z.e.h2...)
layout() {
  local name=$1 exp=$2 l n h s host i code; shift 2
  say "layout $name"
  pgw_apply "$@"
  waitfor "$name programmed" 90 bash -c "[ \"\$($LAB/lab.sh k -n $NSG get gateway plain -o jsonpath='{.status.conditions[?(@.type==\"Programmed\")].status}')\" = True ]" >/dev/null
  sleep 8
  { echo "--- layout $name: listener conditions"; k -n $NSG get gateway plain -o json | jq -r '.status.listeners[] | .name as $n | .conditions[] | select(.type=="OverlappingTLSConfig" or .type=="Programmed") | "\($n) \(.type)=\(.status) \(.reason) \(.message)"'; } >>"$EVF"
  for l in "$@"; do
    IFS='|' read -r n h s <<<"$l"; host="${h/\*/z}"
    i="$(tlsinfo "$host" "$PPORT")"; { echo "--- $name / $host ($n, secret $s)"; echo "$i"; } >>"$EVF"
    expect "$name: $host handshake" "$(tv "$i" handshake)" ok
    expect "$name: $host ALPN (openssl)" "$(tv "$i" alpn)" "$exp"
    code="$(curlh2 "$host" "$PPORT")"
    expect "$name: $host curl --http2" "$code" "200 $( [ "$exp" = h2 ] && echo h2 || echo h1.1 )"
    expect "$name: $host verify" "$(tv "$i" verify | cut -c1-8)" "0 (ok)"
  done
}
layout A-separate-certs h2 'a1|a1.h2.lab.example|a1-tls' 'a2|a2.h2.lab.example|a2-tls'
layout B-one-cert-two-listeners http/1.1 'b1|b1.h2.lab.example|b-tls' 'b2|b2.h2.lab.example|b-tls'
{ echo "--- B: a client that offers ONLY h2 (gRPC style)"; echo | openssl s_client -connect 127.0.0.1:$PPORT -servername b1.h2.lab.example -alpn h2 2>&1 | grep -iE 'alpn|alert|handshake failure|no application' | head -3; } >>"$EVF"
layout C-wildcard-cert-two-listeners http/1.1 'c1|c1.c.h2.lab.example|cw-tls' 'c2|c2.c.h2.lab.example|cw-tls'
layout D-SAN-cert-one-listener h2 'd1|d1.h2.lab.example|d-tls' 'd2|d2.h2.lab.example|d2-tls'
expect "D: second name on the SAN certificate (d1x.h2...) has no listener, so no handshake" "$(tv "$(tlsinfo d1x.h2.lab.example $PPORT)" handshake)" FAILED
layout E-wildcard-plus-covered-host-separate-certs http/1.1 'ew|*.e.h2.lab.example|ew-tls' 'e1|e1.e.h2.lab.example|e1-tls'

say "ClientTrafficPolicy with alpnProtocols [h2, http/1.1] on Gateway plain, layouts B and E"
cat <<EOP | k apply -f - >/dev/null
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: ClientTrafficPolicy
metadata: {name: alpn, namespace: $NSG}
spec:
  targetRefs: [{group: gateway.networking.k8s.io, kind: Gateway, name: plain}]
  tls: {alpnProtocols: [h2, http/1.1]}
EOP
sleep 3
expect "ClientTrafficPolicy Accepted" "$(k -n $NSG get clienttrafficpolicy alpn -o jsonpath='{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}')" True
layout E-with-CTP h2 'ew|*.e.h2.lab.example|ew-tls' 'e1|e1.e.h2.lab.example|e1-tls'
layout B-with-CTP h2 'b1|b1.h2.lab.example|b-tls' 'b2|b2.h2.lab.example|b-tls'
k -n $NSG delete clienttrafficpolicy alpn >/dev/null
layout B-after-CTP-removed http/1.1 'b1|b1.h2.lab.example|b-tls' 'b2|b2.h2.lab.example|b-tls'
endstep
