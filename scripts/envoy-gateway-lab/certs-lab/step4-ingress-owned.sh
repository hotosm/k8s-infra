#!/bin/bash
# Step 4: Ingress-owned Certificates (HOT today) when the Ingress is deleted; one Secret named by both an Ingress and a Gateway.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
evstart 04-ingress-owned.txt

# ing NS NAME HOST SECRET [short]: an Ingress that no controller watches (class certlab-none), asking for a cert-manager Certificate.
# "short" makes the Certificate live 1 h and renew 55 min before the end, so it renews every 5 minutes.
ing() {
  local ns=$1 name=$2 host=$3 secret=$4 extra=""
  [ "${5:-}" = short ] && extra=$'\n    cert-manager.io/duration: 1h\n    cert-manager.io/renew-before: 55m'
  cat <<EOI | k apply -f - >/dev/null
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: $name
  namespace: $ns
  annotations:
    cert-manager.io/cluster-issuer: lab-ca$extra
spec:
  ingressClassName: certlab-none
  tls: [{hosts: [$host], secretName: $secret}]
  rules: [{host: $host, http: {paths: [{path: /, pathType: Prefix, backend: {service: {name: web, port: {number: 80}}}}]}}]
EOI
}
grant() { # grant SECRET: the Gateway may use this Secret in certlab-app
  cat <<EOG | k apply -f - >/dev/null
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata: {name: g-$1, namespace: $NSA}
spec:
  from: [{group: gateway.networking.k8s.io, kind: Gateway, namespace: $NSG}]
  to: [{group: '', kind: Secret, name: $1}]
EOG
}
ser() { secret_serial "$1" "$2" 2>/dev/null || echo none; }
changed() { [ "$(ser "$1" "$2")" != "$3" ]; }

# clean slate from earlier runs
k -n $NSA delete ingress --all --ignore-not-found >/dev/null; k -n $NSG delete ingress --all --ignore-not-found >/dev/null
for s in ing-owned-tls ing-kept-tls ctl-tls; do k -n $NSA delete certificate $s --ignore-not-found >/dev/null; k -n $NSA delete secret $s --ignore-not-found >/dev/null; done
for s in shared-p-tls shared-q-tls shared-r-tls; do k -n $NSG delete certificate $s --ignore-not-found >/dev/null; k -n $NSG delete secret $s --ignore-not-found >/dev/null; done

say "4a: Ingress-owned Certificates in the app namespace, served by the Gateway through a ReferenceGrant (the lab's layout today)"
grant ing-owned-tls; grant ing-kept-tls
gw_set "${BASE[@]}" 'ingo|ing-owned.lab.example|ing-owned-tls|certlab-app' 'ingk|ing-kept.lab.example|ing-kept-tls|certlab-app'; gw_apply
route certlab r-ing ing-owned.lab.example ing-kept.lab.example
T0="$(now)"
ing $NSA ing-owned ing-owned.lab.example ing-owned-tls short
ing $NSA ing-kept ing-kept.lab.example ing-kept-tls short
cat <<EOC | k apply -f - >/dev/null
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: ctl-tls, namespace: $NSA}
spec: {secretName: ctl-tls, dnsNames: [ctl.lab.example], duration: 1h, renewBefore: 55m, issuerRef: {kind: ClusterIssuer, name: lab-ca}}
EOC
for c in ing-owned-tls ing-kept-tls ctl-tls; do waitfor "$c Ready" 90 cert_ready $NSA $c >/dev/null; done
expect "ing-owned-tls owner" "$(k -n $NSA get certificate ing-owned-tls -o jsonpath='{.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}/{.metadata.ownerReferences[0].controller}')" "Ingress/ing-owned/true"
expect "ing-owned-tls duration and renewBefore" "$(k -n $NSA get certificate ing-owned-tls -o jsonpath='{.spec.duration}/{.spec.renewBefore}')" "1h0m0s/55m0s"
expect "ing-owned-tls Secret owner" "$(k -n $NSA get secret ing-owned-tls -o jsonpath='{.metadata.ownerReferences[*].kind}')" ""
sleep 6
S_OWNED0="$(ser $NSA ing-owned-tls)"; S_KEPT0="$(ser $NSA ing-kept-tls)"; S_CTL0="$(ser $NSA ctl-tls)"; S_N0="$(ser $NSG normal-tls)"
note "serials at start: owned=$S_OWNED0 kept=$S_KEPT0 ctl=$S_CTL0 gateway-normal=$S_N0"
i="$(tlsinfo ing-owned.lab.example)"; echo "$i" >>"$EVF"
expect "Envoy serves the Ingress-made Secret (SAN)" "$(tv "$i" san)" ing-owned.lab.example
expect "Envoy serves the Ingress-made Secret (serial)" "$(tv "$i" serial)" "$S_OWNED0"

say "4b: delete the Ingress ing-owned"
k -n $NSA delete ingress ing-owned >/dev/null
t="$(waitfor "Certificate ing-owned-tls gone" 60 bash -c "! $LAB/lab.sh k -n $NSA get certificate ing-owned-tls")" || true
note "Certificate ing-owned-tls gone $t s after the Ingress delete"
expect "Certificate ing-owned-tls after the Ingress is gone" "$(k -n $NSA get certificate ing-owned-tls -o name 2>/dev/null || echo none)" none
expect "Secret ing-owned-tls after the Ingress is gone" "$(k -n $NSA get secret ing-owned-tls -o name 2>/dev/null || echo none)" secret/ing-owned-tls
expect "Envoy still serves ing-owned.lab.example (serial unchanged)" "$(tv "$(tlsinfo ing-owned.lab.example)" serial)" "$S_OWNED0"
expect "Gateway's own certificate normal-tls still Ready" "$(cert_ready $NSG normal-tls && echo ready || echo not-ready)" ready
expect "normal-tls serial unchanged" "$(ser $NSG normal-tls)" "$S_N0"

say "4c: one Secret named by an Ingress and a Gateway in the same namespace ($NSG)"
# P: Ingress first, then a Gateway listener with a DIFFERENT host and the same Secret
ing $NSG ing-p p-ing.lab.example shared-p-tls
waitfor "shared-p-tls Ready" 60 cert_ready $NSG shared-p-tls >/dev/null
gw_set "${BASE[@]}" 'ingo|ing-owned.lab.example|ing-owned-tls|certlab-app' 'ingk|ing-kept.lab.example|ing-kept-tls|certlab-app' \
  'sp|p-gw.lab.example|shared-p-tls|' 'sq|q-gw.lab.example|shared-q-tls|'
# Q: listener first
gw_apply
waitfor "shared-q-tls Ready" 60 cert_ready $NSG shared-q-tls >/dev/null
ing $NSG ing-q q-ing.lab.example shared-q-tls
route certlab r-shared p-gw.lab.example q-gw.lab.example r.lab.example
sleep 15
expect "P: owner of shared-p-tls (Ingress made it first)" "$(k -n $NSG get certificate shared-p-tls -o jsonpath='{.metadata.ownerReferences[0].kind}')" Ingress
expect "P: names on the Certificate" "$(k -n $NSG get certificate shared-p-tls -o jsonpath='{.spec.dnsNames[*]}')" p-ing.lab.example
i="$(tlsinfo p-gw.lab.example)"; { echo "--- P: Gateway host p-gw.lab.example"; echo "$i"; } >>"$EVF"
expect "P: Envoy serves p-gw.lab.example with SAN" "$(tv "$i" san)" p-ing.lab.example
expect "P: verify for p-gw.lab.example" "$(tv "$i" verify | cut -c1-6)" "62 (ho"
expect "Q: owner of shared-q-tls (Gateway made it first)" "$(k -n $NSG get certificate shared-q-tls -o jsonpath='{.metadata.ownerReferences[0].kind}')" Gateway
expect "Q: names on the Certificate" "$(k -n $NSG get certificate shared-q-tls -o jsonpath='{.spec.dnsNames[*]}')" q-gw.lab.example
cap "cert-manager log: shim lines about owned certificates" bash -c "$LAB/lab.sh k -n $CM logs deploy/cert-manager --since=5m | grep -i 'not owned\|no owner\|refusing' || echo '(none)'"
cap "events in $NSG" k -n $NSG get events
# The only Warning events are the BadConfig ones for the cross-namespace listeners of 4a. The conflict itself is silent.
expect "P/Q: warning events about the conflict (not counting the cross-namespace ones)" "$(k -n $NSG get events -o jsonpath='{range .items[?(@.type=="Warning")]}{.message}{"\n"}{end}' | grep -vc 'cross-namespace' | tr -d ' ')" 0
expect "P/Q: the conflict is only an Info line in the cert-manager log" "$(k -n $CM logs deploy/cert-manager --since=10m | grep -c 'not owned by this object.*\(ing-q\|certlab\)' | sed 's/^[1-9][0-9]*/some/')" some

# R: same host in both, Ingress first. Then the Ingress goes.
ing $NSG ing-r r.lab.example shared-r-tls
waitfor "shared-r-tls Ready" 60 cert_ready $NSG shared-r-tls >/dev/null
gw_add 'sr|r.lab.example|shared-r-tls|'; gw_apply; sleep 10
expect "R: owner of shared-r-tls before the Ingress goes" "$(k -n $NSG get certificate shared-r-tls -o jsonpath='{.metadata.ownerReferences[0].kind}')" Ingress
S_R0="$(ser $NSG shared-r-tls)"
expect "R: Envoy serves r.lab.example" "$(tv "$(tlsinfo r.lab.example)" serial)" "$S_R0"
k -n $NSG delete ingress ing-r >/dev/null
waitfor "R certificate gone" 60 bash -c "! $LAB/lab.sh k -n $NSG get certificate shared-r-tls" >/dev/null || true
sleep 30
expect "R: Certificate shared-r-tls 30 s after the Ingress delete (Gateway still names the Secret)" "$(k -n $NSG get certificate shared-r-tls -o name 2>/dev/null || echo none)" none
expect "R: Secret survives" "$(k -n $NSG get secret shared-r-tls -o name)" secret/shared-r-tls
expect "R: Envoy still serves it" "$(tv "$(tlsinfo r.lab.example)" serial)" "$S_R0"
k -n $NSG annotate gateway certlab touch="$(date +%s)" --overwrite >/dev/null
t="$(waitfor "R Certificate back" 60 k -n $NSG get certificate shared-r-tls)" || true
note "R: after touching the Gateway the Certificate came back in $t s"
expect "R: new owner" "$(k -n $NSG get certificate shared-r-tls -o jsonpath='{.metadata.ownerReferences[0].kind}' 2>/dev/null || echo none)" Gateway
waitfor "R Ready" 60 cert_ready $NSG shared-r-tls >/dev/null || true
note "R: serial before=$S_R0 after=$(ser $NSG shared-r-tls) (same = cert-manager reused the existing Secret)"

say "4d: renewal. Wait for the 5-minute renewal of ing-kept-tls and ctl-tls; ing-owned-tls has no Certificate"
t="$(waitfor "ing-kept-tls renewed" 540 changed $NSA ing-kept-tls "$S_KEPT0")" || true
note "ing-kept-tls (Ingress still there) renewed $t s after step 4c; $(printf '%.0f' "$(echo "$(now) - $T0" | bc)") s after the start of 4a"
waitfor "ctl-tls renewed" 120 changed $NSA ctl-tls "$S_CTL0" >/dev/null || true
expect "ing-kept-tls renewed" "$(changed $NSA ing-kept-tls "$S_KEPT0" && echo yes || echo no)" yes
expect "ctl-tls (plain Certificate) renewed" "$(changed $NSA ctl-tls "$S_CTL0" && echo yes || echo no)" yes
expect "ing-owned-tls NOT renewed (more than 5 minutes after start, Ingress deleted)" "$(ser $NSA ing-owned-tls)" "$S_OWNED0"
expect "Certificate ing-owned-tls still absent" "$(k -n $NSA get certificate ing-owned-tls -o name 2>/dev/null || echo none)" none
expect "normal-tls (Gateway-owned, default 90 d) unchanged" "$(ser $NSG normal-tls)" "$S_N0"
note "Envoy serves for ing-kept: $(tv "$(tlsinfo ing-kept.lab.example)" serial) (Secret: $(ser $NSA ing-kept-tls))"
note "Envoy serves for ing-owned: $(tv "$(tlsinfo ing-owned.lab.example)" serial) (Secret: $(ser $NSA ing-owned-tls))"
cap "Certificates now" k get certificate -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,READY:.status.conditions[0].status,NOTBEFORE:.status.notBefore,NOTAFTER:.status.notAfter,RENEWAL:.status.renewalTime
endstep
