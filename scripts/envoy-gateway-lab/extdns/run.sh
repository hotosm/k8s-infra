#!/bin/bash
# Entry script for the external-dns test (external-dns against a fake Route53). Run from anywhere.
#   extdns/run.sh setup        namespaces, moto, fake credentials, egress lock, proof, external-dns (chart 1.18.0)
#   extdns/run.sh proof        re-run the "no real AWS" proof (needs setup)
#   extdns/run.sh step N       run step N (1 to 8, see the files extdns/stepN-*.sh); evidence goes to results/evidence-1d/
#   extdns/run.sh all          setup, steps 1 to 8, clean
#   extdns/run.sh clean        remove every object of this test (helm release, cluster-wide RBAC, namespaces, test CRs)
# Needs the lab cluster (./lab.sh up). Only the lab cluster is reachable. No AWS, no HOT hosts.
# The steps depend on their order (step 4 needs the Ingress from step 1). Apart from the proof,
# nothing compares results with expected values: read the zone files and logs yourself.
# A rerun overwrites the evidence in results/evidence-1d/.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"


setup() {
  local node_ip
  node_ip="$(k get endpoints kubernetes -o jsonpath='{.subsets[0].addresses[0].ip}')"
  sed -e "s|@MOTO_IMAGE@|$MOTO_IMAGE|" -e "s|@NODE_IP@|$node_ip|" "$X/manifests/base.yaml" | k apply -f -
  k -n $NS rollout status deploy/moto --timeout=240s
  moto init
  mark
  "$X/proof.sh"            # before external-dns exists, so before its first sync
  install_edns
  k -n $NS rollout status deploy/external-dns --timeout=120s
  sleep 15; snap 00-setup "external-dns started against an empty-of-ingresses lab"
}

clean() {
  helmx uninstall external-dns -n $NS 2>/dev/null || true
  k delete ingress,httproute,gateway -n $NS --all --ignore-not-found >/dev/null 2>&1 || true
  k delete gatewayclass extdns-nobody --ignore-not-found >/dev/null 2>&1 || true
  k delete clusterrolebinding,clusterrole -l 'extdns-lab-probe=1' --ignore-not-found >/dev/null 2>&1 || true
  k delete clusterrole extdns-lab-aggregate --ignore-not-found >/dev/null 2>&1 || true
  k delete clusterrolebinding extdns-lab-view --ignore-not-found >/dev/null 2>&1 || true
  k delete ns $NS $NSB --ignore-not-found --wait=true
  rm -f "$MARK"
  echo "cleaned (leftovers, should be empty):"
  k get ns,clusterrole,clusterrolebinding,gatewayclass -o name | grep -i 'extdns\|external-dns' || echo "  none"
}

cmd="${1:-}"; [ $# -eq 0 ] || shift
case "$cmd" in
  setup) setup ;;
  proof) "$X/proof.sh" ;;
  step) n="${1:?step number}"; shift; f=$(ls "$X"/step"$n"-*.sh); "$f" "$@" ;;
  all) setup; for f in "$X"/step[1-8]-*.sh; do "$f"; done; clean ;;
  clean) clean ;;
  install) install_edns "$@" ;;
  *) sed -n 2,9p "$0"; exit 2 ;;
esac
