#!/bin/bash
# Step 7: handover. Host moved to Envoy by annotation, HTTPRoute on a labelled Gateway, then the route source on, Ingress off, undo.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
H=ho.$Z; EARLY=early.$Z; MIS=mism.$Z; OTHER=othergw.$Z
ELB_MIS=hot-mis-9999.us-east-1.elb.amazonaws.com
say "7 setup: route source OFF (HOT's sources). Ingress ho annotated for Envoy; Gateways gw (labelled, Envoy address), gw-other (NOT labelled), gw-mis (labelled, different address)"
routes_off
pause_edns
for h in $H $EARLY $MIS $OTHER; do wipe_host $h; done
k delete httproute --all -n $NS --ignore-not-found >/dev/null
ing $NS ho $H $ELB_NGINX $TARGET=$ELB_ENVOY
gw gw $ELB_ENVOY yes; gw gw-other $ELB_ENVOY no; gw gw-mis $ELB_MIS yes
resume_edns; sleep 25
snap 07a-ingress-annotated "ho on Envoy by annotation; route source off" 
{ echo "# ClusterRole external-dns, route source OFF (HOT's sources):"; k get clusterrole external-dns -o jsonpath='{range .rules[*]}{.apiGroups}{" "}{.resources}{" "}{.verbs}{"\n"}{end}'; } > "$EV/07-rbac-source-off.txt"
sa="--as=system:serviceaccount:$NS:external-dns"
{ for r in httproutes gateways; do echo "can external-dns list $r (route source off): $(k auth can-i list $r.$GW_API $sa)"; done; } >> "$EV/07-rbac-source-off.txt"

say "7b: HTTPRoute for the same host on gw; route source still off, then ON with --gateway-label-filter. Expect: no DNS change"
route ho-route $H gw
route other-route $OTHER gw-other      # attached to the UNLABELLED Gateway
act 07b-route-source-on "route ho-route on labelled gw, other-route on unlabelled gw-other; route source turned ON with --gateway-label-filter=extdns-gw=hot" 0 routes_on
{ echo "# ClusterRole external-dns, route source ON:"; k get clusterrole external-dns -o jsonpath='{range .rules[*]}{.apiGroups}{" "}{.resources}{" "}{.verbs}{"\n"}{end}'; } > "$EV/07-rbac-source-on.txt"
{ for r in httproutes gateways grpcroutes tlsroutes; do echo "can external-dns list $r (route source on): $(k auth can-i list $r.$GW_API $sa)"; done; } >> "$EV/07-rbac-source-on.txt"
helmx template external-dns "$LAB/.work/charts/external-dns-1.18.0.tgz" -n $NS -f "$X/hot-values.yaml" -f "$X/lab-values.yaml" --set "initContainers[0].image=x" | sed -n '/kind: ClusterRole$/,/^---/p' > "$LAB/.work/rbac-off.yaml"
helmx template external-dns "$LAB/.work/charts/external-dns-1.18.0.tgz" -n $NS -f "$X/hot-values.yaml" -f "$X/lab-values.yaml" -f "$X/values-route.yaml" --set "initContainers[0].image=x" | sed -n '/kind: ClusterRole$/,/^---/p' > "$LAB/.work/rbac-on.yaml"
{ echo; echo "# chart 1.18.0, helm template: ClusterRole diff, route source off -> on"; diff "$LAB/.work/rbac-off.yaml" "$LAB/.work/rbac-on.yaml" || true; } >> "$EV/07-rbac-source-on.txt"
grep -i "HTTPRoute\|gateway" "$EV/07b-route-source-on.log.txt" | grep -v "Considering" | cut -c1-260 | head -12 > "$EV/07b-route-log-lines.txt" || true

say "7c: remove the Ingress. Expect: no DNS change, route takes over"
act 07c-ingress-removed "Ingress ho deleted; route ho-route remains" 0 k delete ingress ho -n $NS
say "7d: undo, step 1: Ingress comes back WITHOUT the annotation (status = nginx), route source still on"
act 07d-ingress-back-no-annotation "Ingress ho recreated, no target annotation, nginx status; route still published" 0 ing $NS ho $H $ELB_NGINX
say "7e: undo, step 2: route source off again"
act 07e-route-source-off "route source off (HOT's sources again)" 0 routes_off
say "7e2: last of the undo: now the Ingress is the only source. Record still on Envoy? (nothing wrote it back)"
act 07e2-settled "settled" 0 true

say "7f: route source on WITHOUT --gateway-label-filter. Expect: othergw published too (filter picks Gateways)"
act 07f-no-label-filter "route source on, no --gateway-label-filter; other-route is attached to an unlabelled Gateway" 1 routes_on_nofilter
say "7f2: back to the filter. The record for othergw stays (upsert-only)"
act 07f2-filter-back "route source on with filter; othergw record from 7f remains" 0 routes_on

say "7g: Ingress removed BEFORE the route source is on. Host early: annotated Ingress, route on gw. Route source off first."
routes_off; pause_edns; wipe_host $EARLY
ing $NS early $EARLY $ELB_NGINX $TARGET=$ELB_ENVOY; route early-route $EARLY gw
resume_edns; sleep 25
snap 07g1-early-ingress "early: annotated Ingress, route exists, route source OFF"
act 07g2-early-ingress-removed "Ingress early deleted while route source is OFF (upsert-only)" 0 k delete ingress early -n $NS
act 07g3-early-route-on "route source turned on afterwards" 0 routes_on

say "7h: Gateway address differs from the annotation (host mism: Ingress annotated for Envoy, route on gw-mis with another address)"
pause_edns; wipe_host $MIS
ing $NS mism $MIS $ELB_NGINX $TARGET=$ELB_ENVOY; route mism-route $MIS gw-mis
resume_edns; sleep 25
snap 07h1-mismatch "mism: Ingress target envoy, route's Gateway address differs; both sources on"
act 07h2-mismatch-ingress-removed "Ingress mism deleted: the route's Gateway address (hot-mis-9999) now decides" 1 k delete ingress mism -n $NS

# --- 7i: the plan's undo says "DNS may stay on Envoy while the route is published". Starting point this time: the ownership TXT names the ROUTE
say "7i: undo when the TXT names the route (host undo: route on gw-mis, so the route's address differs from the annotation)"
UNDO=undo.$Z
ELB_MIS=${ELB_MIS:-hot-mis-9999.us-east-1.elb.amazonaws.com}
routes_on; pause_edns; wipe_host $UNDO
gw gw-mis $ELB_MIS yes
ing $NS undo $UNDO $ELB_NGINX $TARGET=$ELB_ENVOY; route undo-route $UNDO gw-mis
resume_edns; sleep 25
act 07i1-ingress-removed "Ingress undo deleted: the route (Gateway address hot-mis-9999) takes the record and the TXT" 1 k delete ingress undo -n $NS
act 07i2-ingress-back "Ingress undo back WITHOUT annotation (nginx status); the TXT now names the route" 0 ing $NS undo $UNDO $ELB_NGINX

say "7 cleanup: route source off, objects removed"
routes_off
k delete httproute --all -n $NS >/dev/null; k delete gateway --all -n $NS >/dev/null; k delete gatewayclass extdns-nobody >/dev/null; k delete ingress --all -n $NS >/dev/null
