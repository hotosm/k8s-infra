#!/bin/bash
# Step 8: read HOT's cert-manager config (read only, from ../../apps in this repo). Nothing runs, nothing is contacted.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
evstart 08-dns01-config.txt
A="$(cd "$LAB/../.." && pwd)/apps"
[ -d "$A/cert-manager" ] || die "HOT's apps folder not found at $A"
note "files (names only; the sealed secret is not opened): $(ls "$A/cert-manager" | tr '\n' ' ')"
n() { grep -c "$2" "$1" || true; }
for f in cluster-issuer.yaml cluster-issuer-staging.yaml; do
  p="$A/cert-manager/$f"
  say "$f"
  note "server: $(sed -n 's/.*server: //p' "$p")   email domain: $(sed -n 's/.*email: .*@//p' "$p")"
  expect "$f: acme issuers" "$(n "$p" '^  acme:')" 1
  expect "$f: solvers that are dns01" "$(n "$p" '^      - dns01:')" 1
  expect "$f: solvers in total" "$(n "$p" '^      - ')" 1
  expect "$f: route53 blocks" "$(n "$p" 'route53:')" 1
  expect "$f: http01 anywhere" "$(n "$p" 'http01')" 0
  expect "$f: solver selector (would limit it to some zones or names)" "$(n "$p" 'selector:')" 0
  expect "$f: hostedZoneID (would pin one zone)" "$(n "$p" 'hostedZoneID')" 0
  expect "$f: credentials Secret" "$(sed -n 's/.*name: cert-manager-route53/cert-manager-route53/p' "$p" | sort -u | tr '\n' ' ')" "cert-manager-route53 "
done
p="$A/cert-manager.yaml"
say "cert-manager.yaml (how HOT runs the chart)"
expect "chart version" "$(sed -n 's/.*targetRevision: v/v/p' "$p" | head -1)" v1.17.1
expect "installCRDs" "$(n "$p" 'installCRDs: true')" 1
expect "enableGatewayAPI in HOT's values" "$(n "$p" 'enableGatewayAPI')" 0
expect "config block in HOT's values" "$(n "$p" '^ *config:')" 0

say "hosts that need certificates (from the lab's rendered Ingresses) against the solver"
hosts="$(k get ingress -A -o json | jq -r '[.items[] | select(.spec.ingressClassName != "certlab-none") | ((.spec.rules // [])[].host), ((.spec.tls // [])[].hosts[]?)] | unique | .[]')"
cap "hosts" echo "$hosts"
expect "hosts NOT under hotosm.org" "$(grep -vc '\.hotosm\.org$' <<<"$hosts" | tr -d ' ')" 0
expect "wildcard hosts" "$(grep -c '^\*\.' <<<"$hosts")" 1
note "wildcard host: $(grep '^\*\.' <<<"$hosts") (Let's Encrypt allows a wildcard only through DNS-01, which every HOT issuer uses)"
expect "issuer named by the lab's Ingresses" "$(k get ingress -A -o json | jq -r '.items[] | select(.spec.ingressClassName != "certlab-none") | .metadata.annotations["cert-manager.io/cluster-issuer"] // empty' | sort -u | tr '\n' ' ')" "letsencrypt-prod "
note "NOT TESTED: that Route53 holds a zone for each name (hotosm.org, or delegated zones such as ai., field., drone., imagery.), that the cert-manager-route53 key can write to every one of them, and that a certificate issues before DNS moves. None of it can be tried without AWS or ACME."
endstep
