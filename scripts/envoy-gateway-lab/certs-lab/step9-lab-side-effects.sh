#!/bin/bash
# Step 9: what installing cert-manager did to the lab's own Ingresses and Secrets (they carry HOT's cert-manager annotation).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
evstart 09-lab-side-effects.txt
LABNS='fair-prod|field|knative-serving|login-staging|login|oam-staging|oam|odm'
certs="$(k get certificate -A -o json | jq -r --arg re "^($LABNS)\$" '[.items[] | select(.metadata.namespace|test($re))] | length')"
expect "Certificates cert-manager made for the lab's Ingresses (annotation cert-manager.io/cluster-issuer: letsencrypt-prod)" "$certs" 13
expect "of those, owned by an Ingress" "$(k get certificate -A -o json | jq --arg re "^($LABNS)\$" '[.items[] | select(.metadata.namespace|test($re)) | select(.metadata.ownerReferences[0].kind=="Ingress")] | length')" 13
expect "of those, Ready" "$(k get certificate -A -o json | jq --arg re "^($LABNS)\$" '[.items[] | select(.metadata.namespace|test($re)) | select(.status.conditions[]? | select(.type=="Ready" and .status=="True"))] | length')" 0
expect "CertificateRequests for the lab Ingresses stuck because the issuer does not exist" "$(k get certificaterequest -A -o json | jq --arg re "^($LABNS)\$" '[.items[] | select(.metadata.namespace|test($re)) | select(.status.conditions[]? | select(.type=="Ready" and (.message|test("ClusterIssuer.*not found"))))] | length')" 13
cap "one CertificateRequest" k -n login get certificaterequest login-prod-backend-tls-1 -o jsonpath='{.status.conditions}'
expect "ACME issuers in the cluster, so nothing can contact an ACME server" "$(k get clusterissuer,issuer -A -o json | jq '[.items[] | select(.spec.acme != null)] | length')" 0
expect "lab Secrets given cert-manager annotations and the label controller.cert-manager.io/fao" "$(k get secret -A -l controller.cert-manager.io/fao=true -o json | jq --arg re "^($LABNS)\$" '[.items[] | select(.metadata.namespace|test($re)) | select(.metadata.ownerReferences == null)] | length')" 13
expect "temporary private-key Secrets cert-manager made next to them (owned by the Certificates, removed with them)" "$(k get secret -A -o json | jq --arg re "^($LABNS)\$" '[.items[] | select(.metadata.namespace|test($re)) | select([.metadata.ownerReferences[]? | select(.kind=="Certificate")] | length > 0)] | length')" 13
expect "of the original Secrets, those that still have exactly tls.crt and tls.key" "$(k get secret -A -l controller.cert-manager.io/fao=true -o json | jq --arg re "^($LABNS)\$" '[.items[] | select(.metadata.namespace|test($re)) | select(.metadata.ownerReferences == null) | select((.data|keys|join(","))=="tls.crt,tls.key")] | length')" 13
note "These annotations and labels are removed again by 'run.sh clean' (restore step), which then compares every Secret outside the lab namespaces."
endstep
