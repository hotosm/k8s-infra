#!/bin/bash
# Step 8: what can the built-in ClusterRole "view" list? Then again with an extra ClusterRole labelled to aggregate into view.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
SA=system:serviceaccount:$NS:viewer
RES="ingresses.networking.k8s.io gateways.gateway.networking.k8s.io httproutes.gateway.networking.k8s.io referencegrants.gateway.networking.k8s.io gatewayclasses.gateway.networking.k8s.io backendtrafficpolicies.gateway.envoyproxy.io clienttrafficpolicies.gateway.envoyproxy.io envoyproxies.gateway.envoyproxy.io secrets"
k create serviceaccount viewer -n $NS --dry-run=client -o yaml | k apply -f - >/dev/null
k create clusterrolebinding extdns-lab-view --clusterrole=view --serviceaccount=$NS:viewer --dry-run=client -o yaml | k apply -f - >/dev/null
check() { # FILE TITLE
  { echo "# $2 (ServiceAccount $NS/viewer, ClusterRoleBinding to view; $(date -u +%FT%TZ))"
    printf '%-52s %-12s %s\n' RESOURCE "auth can-i" "real list (-A)"
    for r in $RES; do
      can=$(k auth can-i list $r --all-namespaces --as=$SA 2>&1 || true)
      if k get $r -A --as=$SA >/dev/null 2>/dev/null; then real=OK; else real=denied; fi
      printf '%-52s %-12s %s\n' "$r" "$can" "$real"
    done; } | tee "$EV/$1"
}
say "8a: plain view"
sleep 3; check 08a-view-plain.txt "built-in view only"
say "8b: plus an extra ClusterRole labelled aggregate-to-view"
k apply -f - >/dev/null <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: extdns-lab-aggregate
  labels: {rbac.authorization.k8s.io/aggregate-to-view: "true"}
rules:
  - apiGroups: [gateway.networking.k8s.io]
    resources: [gateways, httproutes, referencegrants, gatewayclasses]
    verbs: [get, list, watch]
  - apiGroups: [gateway.envoyproxy.io]
    resources: [backendtrafficpolicies, clienttrafficpolicies, envoyproxies]
    verbs: [get, list, watch]
YAML
sleep 8; check 08b-view-aggregated.txt "view + extra ClusterRole labelled aggregate-to-view"
k get clusterrole view -o jsonpath='{range .rules[*]}{.apiGroups}{" "}{.resources}{"\n"}{end}' | grep -i "gateway\|ingress" > "$EV/08c-view-rules-with-gateway.txt" || true
k delete clusterrole extdns-lab-aggregate >/dev/null; k delete clusterrolebinding extdns-lab-view >/dev/null; k delete sa viewer -n $NS >/dev/null
