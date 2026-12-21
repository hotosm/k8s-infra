#!/bin/bash
# Step 3: a listener whose Secret is in another namespace (beside the app), with a ReferenceGrant.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
evstart 03-cross-namespace.txt
k -n $NSA delete referencegrant cross --ignore-not-found >/dev/null
k -n $NSA delete certificate cross-tls --ignore-not-found >/dev/null; k -n $NSA delete secret cross-tls --ignore-not-found >/dev/null
gw_set "${BASE[@]}" 'cross|cross.lab.example|cross-tls|certlab-app'; gw_apply
route certlab r-cross cross.lab.example
sleep 15
say "3a: listener points at certlab-app/cross-tls, no ReferenceGrant, no Secret"
cap "events on the Gateway" k -n $NSG get events --field-selector involvedObject.name=certlab
ev="$(k -n $NSG get events --field-selector involvedObject.name=certlab -o jsonpath='{range .items[*]}{.reason}: {.message}{"\n"}{end}')"
expect "cert-manager event says cross-namespace is refused" "$(grep -c 'cross-namespace secret references are not allowed in listeners' <<<"$ev" | tr -d ' ' | sed 's/^[2-9]/1/')" 1
expect "Certificates in $NSA made by cert-manager" "$(k -n $NSA get certificate -o name | wc -l | tr -d ' ')" 0
expect "Certificates in $NSG (the other listeners are unaffected)" "$(k -n $NSG get certificate -o name | sort | tr '\n' ' ')" "certificate.cert-manager.io/normal-tls certificate.cert-manager.io/wild-tls "
note "listener cross: Programmed=$(lcond certlab cross Programmed) ResolvedRefs=$(lcond certlab cross ResolvedRefs)"
expect "listener cross ResolvedRefs without a grant" "$(lcond certlab cross ResolvedRefs | cut -d';' -f1)" False
note "reason without a grant: $(lcond certlab cross ResolvedRefs)"

say "3b: add the ReferenceGrant, Secret still missing"
cat <<EOG | k apply -f - >/dev/null
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata: {name: cross, namespace: $NSA}
spec:
  from: [{group: gateway.networking.k8s.io, kind: Gateway, namespace: $NSG}]
  to: [{group: '', kind: Secret, name: cross-tls}]
EOG
sleep 8
note "listener cross: Programmed=$(lcond certlab cross Programmed) ResolvedRefs=$(lcond certlab cross ResolvedRefs)"
cap "listener cross conditions (the grant exists, the Secret does not)" bash -c "$LAB/lab.sh k -n $NSG get gateway certlab -o jsonpath='{.status.listeners[?(@.name==\"cross\")].conditions}'"
expect "reason with a grant but no Secret (EG says 'not permitted' although the grant exists)" "$(lcond certlab cross ResolvedRefs)" "False;RefNotPermitted"
expect "listener cross Programmed with grant but no Secret" "$(lcond certlab cross Programmed | cut -d';' -f1)" False
expect "TLS handshake for cross.lab.example" "$(tv "$(tlsinfo cross.lab.example)" handshake)" FAILED

say "3c: create the Secret beside the app with a plain Certificate (not made by the Gateway)"
cat <<EOC | k apply -f - >/dev/null
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: cross-tls, namespace: $NSA}
spec: {secretName: cross-tls, dnsNames: [cross.lab.example], issuerRef: {kind: ClusterIssuer, name: lab-ca}}
EOC
waitfor "cross-tls Ready" 60 cert_ready $NSA cross-tls >/dev/null
t0="$(now)"
t="$(waitfor "cross listener serves" 60 bash -c "[ \"\$($LAB/certs-lab/probe.sh cross.lab.example)\" = ok ]")" || true
note "Secret Ready to served: about $t s (1 s polling)"
i="$(tlsinfo cross.lab.example)"; { echo "$i"; } >>"$EVF"
expect "cross.lab.example handshake" "$(tv "$i" handshake)" ok
expect "cross.lab.example SAN" "$(tv "$i" san)" cross.lab.example
expect "cross.lab.example verify" "$(tv "$i" verify | cut -c1-8)" "0 (ok)"
note "listener cross: Programmed=$(lcond certlab cross Programmed) ResolvedRefs=$(lcond certlab cross ResolvedRefs)"
expect "Certificates in $NSG still only the two" "$(k -n $NSG get certificate -o name | wc -l | tr -d ' ')" 2
expect "cross-tls owner" "$(k -n $NSA get certificate cross-tls -o jsonpath='{.metadata.ownerReferences[*].kind}')" ""

say "3d: Secret exists BEFORE the listener: remove the listener, add it again"
gw_set "${BASE[@]}"; gw_apply; sleep 5
expect "cross-tls Secret still there after the listener left" "$(k -n $NSA get secret cross-tls -o name)" secret/cross-tls
gw_set "${BASE[@]}" 'cross|cross.lab.example|cross-tls|certlab-app'; gw_apply
t="$(waitfor "cross listener serves again" 60 bash -c "[ \"\$($LAB/certs-lab/probe.sh cross.lab.example)\" = ok ]")" || true
note "listener added to served: about $t s"
expect "cross.lab.example after re-adding" "$(tv "$(tlsinfo cross.lab.example)" handshake)" ok
expect "a Certificate made by cert-manager for cross-tls in $NSG" "$(k -n $NSG get certificate cross-tls -o name 2>/dev/null || echo none)" none
cap "events on the Gateway at the end" k -n $NSG get events --field-selector involvedObject.name=certlab
endstep
