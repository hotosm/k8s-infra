#!/bin/bash
# Entry script for the certificate test (certificates with cert-manager 1.17.1 and Envoy Gateway 1.10.1). Run from anywhere.
#   certs-lab/run.sh setup      cert-manager WITHOUT Gateway support (as HOT runs it), local CA issuer, own Gateway objects
#   certs-lab/run.sh step N     run step N (1 to 9, files certs-lab/stepN-*.sh); evidence goes to results/evidence-1e/
#   certs-lab/run.sh all        setup, steps 1 to 8, clean
#   certs-lab/run.sh clean      remove everything this test made (both Gateways, namespaces, cert-manager, its CRDs) and diff against the start
# Steps are numbered in the order they must run: step 1 turns Gateway support on, and the others need it.
# Needs the lab cluster (./lab.sh up). No ACME, no AWS, no HOT hosts: the only issuer is a local CA.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Secrets of every namespace except cert-manager and the lab's own (certlab-*): hash of type, data and metadata without
# resourceVersion, managedFields, and (when $1 = strip) without what cert-manager adds to Secrets it adopts.
secret_hashes() {
  k get secret -A -o json | jq -S --arg mode "${1:-raw}" '
    [.items[] | select(.metadata.namespace | test("^(cert-manager|certlab-.*)$") | not)
     | select([.metadata.ownerReferences[]? | select(.kind == "Certificate")] | length == 0)
     | (if $mode == "strip" then
          (.metadata.annotations |= ((. // {}) | with_entries(select(.key | test("^cert-manager.io/(alt-names|common-name|ip-sans|uri-sans)$") | not))))
          | (.metadata.labels |= ((. // {}) | del(.["controller.cert-manager.io/fao"])))
        else . end)
     | .metadata |= (del(.resourceVersion, .managedFields) | if .annotations == {} then del(.annotations) else . end | if .labels == {} then del(.labels) else . end)
     | {key: "\(.metadata.namespace)/\(.metadata.name)", value: (. | tojson)}] | from_entries' \
  | jq -r 'to_entries[] | "\(.key) \(.value|@base64)"' | while read -r key v; do echo "$key $(printf '%s' "$v" | shasum -a 256 | cut -c1-16)"; done
}

snapshot() { # one line per cluster-wide object that cert-manager or this lab could leave behind
  { k get ns,crd,clusterrole,clusterrolebinding,validatingwebhookconfiguration,mutatingwebhookconfiguration,gatewayclass,gateway,envoyproxy -A -o name
    k -n kube-system get lease -o name
    k -n envoy-gateway-system get deploy,svc,sa,cm,secret -o name; } | sort
}

setup() {
  mkdir -p "$W" "$EV"
  evstart 00-setup.txt
  note "memory of the lab node before: $(docker --context rancher-desktop stats --no-stream --format '{{.MemUsage}}' hot222-k3s)"
  # The lab must have no cert-manager: the clean-up at the end deletes the CRDs.
  crds="$(k get crd -o name | grep -c 'cert-manager.io' || true)"
  expect "cert-manager CRDs before setup" "$crds" 0
  expect "namespace cert-manager before setup" "$(k get ns cert-manager -o name 2>/dev/null || echo none)" none
  [ "$FAILS" -eq 0 ] || die "the lab already has cert-manager; not touching it"
  [ -f "$W/before.txt" ] || snapshot >"$W/before.txt"
  cp "$W/before.txt" "$EV/00-cluster-before.txt" 2>/dev/null || true
  # Local CA (EC P-256). Lives only in .work/.
  if [ ! -f "$W/ca.key" ]; then
    openssl ecparam -name prime256v1 -genkey -noout -out "$W/ca.key"
    openssl req -x509 -new -key "$W/ca.key" -sha256 -days 30 -subj "/CN=certlab test CA" \
      -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" -out "$CA_CRT"
  fi
  k create ns $CM >/dev/null
  k -n $CM create secret tls lab-ca --cert="$CA_CRT" --key="$W/ca.key" >/dev/null
  # 1) cert-manager as HOT runs it today: installCRDs only, no config block.
  cm_helm >/dev/null
  cap "helm values (HOT's, without Gateway support)" helmx -n $CM get values cert-manager
  k apply -f "$C/manifests/issuer.yaml" >/dev/null
  waitfor "issuer ready" 90 bash -c "[ \"\$($LAB/lab.sh k get clusterissuer lab-ca -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]" >/dev/null
  sed -e "s|@ENVOY_PROXY_IMAGE@|$ENVOY_PROXY_IMAGE|g" -e "s|@PYTHON_IMAGE@|$PYTHON_IMAGE|" "$C/manifests/base.yaml" | k apply -f - >/dev/null
  k -n $NSA rollout status deploy/web --timeout=120s >/dev/null
  # Proof that no ACME issuer exists, in the cluster and in this lab's files.
  acme="$(k get clusterissuer,issuer -A -o json | jq '[.items[] | select(.spec.acme != null)] | length')"
  total="$(k get clusterissuer,issuer -A -o json | jq '.items | length')"
  ca="$(k get clusterissuer,issuer -A -o json | jq '[.items[] | select(.spec.ca != null)] | length')"
  expect "issuers in the cluster (all of them)" "$total" 1
  expect "issuers with spec.acme" "$acme" 0
  expect "issuers with spec.ca" "$ca" 1
  cap "files of this lab that mention acme-like words (the checks in run.sh and step8 only)" grep -rIil 'letsencrypt\|http01\|dns01\|route53' "$C/manifests" "$C/lib.sh"
  expect "lab manifests naming letsencrypt, http01, dns01 or route53" "$(grep -rIil 'letsencrypt\|http01\|dns01\|route53' "$C/manifests" "$C/lib.sh" | wc -l | tr -d ' ')" 0
  cap "pods" k get pods -A -o wide
  note "memory of the lab node after cert-manager and own proxies' namespaces: $(docker --context rancher-desktop stats --no-stream --format '{{.MemUsage}}' hot222-k3s)"
  endstep
}

clean() {
  say "removing Gateways and routes first, so their proxies go"
  k delete gateway -n $NSG --all --ignore-not-found --wait=true >/dev/null 2>&1 || true
  k delete ns $NSG $NSA --ignore-not-found --wait=true >/dev/null 2>&1 || true
  k -n $CM scale deploy --all --replicas=1 >/dev/null 2>&1 || true
  # cert-manager adopted the lab's own TLS Secrets (they belong to Ingresses carrying HOT's annotation): put them back.
  secret_hashes strip >"$W/secrets-expected.txt"
  k get secret -A -l controller.cert-manager.io/fao=true -o json | jq -r '.items[] | select(.metadata.namespace | test("^(cert-manager|certlab-.*)$") | not) | select([.metadata.ownerReferences[]? | select(.kind == "Certificate")] | length == 0) | "\(.metadata.namespace) \(.metadata.name)"' \
    | while read -r ns name; do
        "$LAB/lab.sh" k -n "$ns" annotate secret "$name" cert-manager.io/alt-names- cert-manager.io/common-name- cert-manager.io/ip-sans- cert-manager.io/uri-sans- >/dev/null
        "$LAB/lab.sh" k -n "$ns" label secret "$name" controller.cert-manager.io/fao- >/dev/null
      done
  helmx uninstall cert-manager -n $CM >/dev/null 2>&1 || true
  k delete ns $CM --ignore-not-found --wait=true >/dev/null 2>&1 || true
  # The chart keeps its CRDs on uninstall, so they go by hand. This is safe only because setup checked there were none.
  k get crd -o name | grep 'cert-manager.io' | xargs -r "$LAB/lab.sh" k delete >/dev/null 2>&1 || true
  # Leader-election leases that cert-manager leaves in kube-system.
  k -n kube-system get lease -o name | grep 'cert-manager' | xargs -r "$LAB/lab.sh" k -n kube-system delete >/dev/null 2>&1 || true
  # Cluster-wide leftovers by label.
  k delete clusterrole,clusterrolebinding,validatingwebhookconfiguration,mutatingwebhookconfiguration \
    -l app.kubernetes.io/instance=cert-manager --ignore-not-found >/dev/null 2>&1 || true
  # cert-manager also made one temporary private-key Secret per lab Certificate (owned by the Certificate); the CRD delete removes them.
  for _ in $(seq 1 30); do
  left="$(k get secret -A -o json | jq '[.items[] | select(.metadata.namespace | test("^certlab-.*$") | not) | select(.metadata.labels["controller.cert-manager.io/fao"] != null or ([.metadata.ownerReferences[]? | select(.kind == "Certificate")] | length > 0))] | length')"
  [ "$left" != 0 ] || break; sleep 2; done
  [ "$left" = 0 ] || { echo "cert-manager Secrets left outside the lab namespaces: $left"; k get secret -A -l controller.cert-manager.io/fao=true; exit 1; }
  secret_hashes raw >"$W/secrets-after.txt"
  if diff "$W/secrets-expected.txt" "$W/secrets-after.txt" >"$W/secrets-diff.txt"; then echo "lab Secrets: restored ($(wc -l <"$W/secrets-after.txt" | tr -d ' ') checked)"
  else echo "lab Secrets DIFFER after restore:"; cat "$W/secrets-diff.txt"; exit 1; fi
  # The stop files, port-forwards and loops of this lab are all in .work/certs-lab and are only ours.
  if [ -f "$W/before.txt" ]; then
    snapshot >"$W/after.txt"
    if diff "$W/before.txt" "$W/after.txt" >"$W/diff.txt"; then echo "cluster-wide objects: identical to before setup"
    else echo "DIFFERENCES to before setup:"; cat "$W/diff.txt"; exit 1; fi
    cp "$W/diff.txt" "$EV/99-cleanup-diff-$(date +%H%M%S).txt"
  else echo "no before.txt: nothing to compare"; fi
}

cmd="${1:-}"; [ $# -eq 0 ] || shift
case "$cmd" in
  setup) setup ;;
  step) n="${1:?step number}"; f="$(ls "$C"/step"$n"-*.sh)"; bash "$f" ;;
  all) setup; for n in 1 2 3 4 5 6 7 8 9; do bash "$(ls "$C"/step"$n"-*.sh)"; done; clean ;;
  clean) clean ;;
  *) echo "usage: run.sh setup | step N | all | clean" >&2; exit 2 ;;
esac
