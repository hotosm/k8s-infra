#!/bin/bash
# Step 2: Gateway with the issuer annotation and two HTTPS listeners (normal + wildcard), each with its own Secret.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
evstart 02-two-listeners.txt
gw_set "${BASE[@]}"; gw_apply
route certlab r-main normal.lab.example '*.wild.lab.example'
waitfor "Gateway programmed" 90 bash -c "[ \"\$($LAB/lab.sh k -n $NSG get gateway certlab -o jsonpath='{.status.conditions[?(@.type==\"Programmed\")].status}')\" = True ]" >/dev/null
for c in normal-tls wild-tls; do waitfor "$c Ready" 90 cert_ready $NSG $c >/dev/null; done

say "who owns what"
for c in normal-tls wild-tls; do
  expect "$c: owner kind/name/controller" "$(k -n $NSG get certificate $c -o jsonpath='{.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}/{.metadata.ownerReferences[0].controller}')" "Gateway/certlab/true"
  expect "$c: Secret has an owner" "$(k -n $NSG get secret $c -o jsonpath='{.metadata.ownerReferences[*].kind}')" ""
done
expect "normal-tls dnsNames" "$(k -n $NSG get certificate normal-tls -o jsonpath='{.spec.dnsNames[*]}')" "normal.lab.example"
expect "wild-tls dnsNames" "$(k -n $NSG get certificate wild-tls -o jsonpath='{.spec.dnsNames[*]}')" "*.wild.lab.example"
cap "Certificates" k -n $NSG get certificate -o yaml
cap "Gateway status" k -n $NSG get gateway certlab -o jsonpath='{.status}'
for l in normal wild; do
  expect "listener $l Programmed;ResolvedRefs" "$(lcond certlab $l Programmed),$(lcond certlab $l ResolvedRefs)" "True;Programmed,True;ResolvedRefs"
done
sleep 5

say "what Envoy serves (openssl s_client over the NodePort, SNI = host, verified against the lab CA)"
probe() { # probe HOST EXPECTED_HANDSHAKE EXPECTED_SAN EXPECTED_VERIFY_PREFIX SECRET
  local i; i="$(tlsinfo "$1")"
  { echo "--- $1"; echo "$i"; } >>"$EVF"
  expect "$1: handshake" "$(tv "$i" handshake)" "$2"
  [ "$2" = ok ] || return 0
  expect "$1: SAN" "$(tv "$i" san)" "$3"
  expect "$1: issuer" "$(tv "$i" issuer)" "CN=certlab test CA"
  expect "$1: verify" "$(tv "$i" verify | cut -c1-40)" "$4"
  # The CA issuer writes the leaf only into tls.crt (the CA is in ca.crt), so Envoy serves exactly the certificates in tls.crt.
  expect "$1: certificates served = certificates in the Secret's tls.crt" "$(tv "$i" chain)" "$(k -n $NSG get secret $5 -o jsonpath='{.data.tls\.crt}' | base64 -d | grep -c BEGIN)"
}
probe normal.lab.example ok normal.lab.example "0 (ok)" normal-tls
probe a.wild.lab.example ok '*.wild.lab.example' "0 (ok)" wild-tls
probe b.wild.lab.example ok '*.wild.lab.example' "0 (ok)" wild-tls
# One level deeper than the wildcard, and the bare wildcard domain, and a name with no listener.
probe a.b.wild.lab.example ok '*.wild.lab.example' "62 (hostname mismatch)" wild-tls
probe wild.lab.example FAILED
probe other.lab.example FAILED
{ echo "--- no SNI at all"; echo "$(openssl s_client -connect 127.0.0.1:$PORT </dev/null 2>&1 | grep -c 'BEGIN CERTIFICATE') certificates received"; } >>"$EVF"

say "and a request through the route (curl --http2 -k, because the deeper host fails verification)"
for h in normal.lab.example a.wild.lab.example a.b.wild.lab.example; do
  expect "$h: HTTP status and version" "$(curlh2 $h)" "200 h2"
done
# Does a client that verifies the name accept the deeper host? curl with --cacert is not reliable with SecureTransport, so use openssl's result above.
note "(the deeper host gets the wildcard certificate, and a verifying client rejects it: see the 'a.b.wild' verify line)"
endstep
