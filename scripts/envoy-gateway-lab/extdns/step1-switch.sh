#!/bin/bash
# Step 1: switch one host from nginx to Envoy with the target annotation, undo it, switch again. Also the ttl annotation.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
H=switch.k8s-prod.hotosm.org
say "1a: Ingress with the nginx load balancer, no annotation"
act 01a-nginx "Ingress $H, status = nginx ELB, no annotation" 1 ing $NS sw $H $ELB_NGINX
say "1b: add target annotation (Envoy)"
act 01b-annotate-envoy "annotation $TARGET=$ELB_ENVOY added" 1 annotate $NS sw $TARGET $ELB_ENVOY
say "1c: remove the annotation"
act 01c-remove-annotation "annotation removed" 1 unannotate $NS sw $TARGET
say "1d: add it again"
act 01d-annotate-again "annotation added again" 1 annotate $NS sw $TARGET $ELB_ENVOY
say "1e: does ttl=300 matter? ELB host with ttl 300, ELB host with ttl 60, and two plain-IP controls (ttl 300 and none; the default is 300, so 1e2 then sets 120)"
ttl_hosts() {
  ing $NS ttl300 ttl300.k8s-prod.hotosm.org $ELB_NGINX $TTL=300
  ing $NS ttl60 ttl60.k8s-prod.hotosm.org $ELB_NGINX $TTL=60
  ing $NS ipttl ipttl.k8s-prod.hotosm.org $ELB_NGINX $TTL=300 $TARGET=192.0.2.10
  ing $NS ipplain ipplain.k8s-prod.hotosm.org $ELB_NGINX $TARGET=192.0.2.11
}
act 01e-ttl "ttl annotation on ELB hosts (300, 60) and on plain-IP controls" 1 ttl_hosts
act 01e2-ttl-ip-control "plain-IP host: ttl annotation changed to 120 afterwards" 1 annotate $NS ipttl $TTL 120
