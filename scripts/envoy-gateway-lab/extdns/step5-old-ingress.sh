#!/bin/bash
# Step 5: the plan's "eoapi" case. The ownership TXT names an OLD Ingress in another namespace; the new Ingress carries the annotation.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
H=eo.$Z
pause_edns; wipe_host $H; k delete ingress old new -n $NS --ignore-not-found >/dev/null; k delete ingress old -n $NSB --ignore-not-found >/dev/null
ing $NSB old $H $ELB_NGINX
mark; t0=$(date -u +%FT%TZ); resume_edns; sleep 25
snap 05a-old-only "Only the OLD Ingress ($NSB/old) exists: it creates the record and the TXT names it"; summarise 05a-old-only "$t0" >/dev/null
say "5b: new Ingress ($NS/new), annotated for Envoy, same host. Old one still there, no annotation"
act 05b-new-annotated-old-present "new Ingress annotated; old Ingress still present and unannotated" 0 ing $NS new $H $ELB_NGINX $TARGET=$ELB_ENVOY
say "5c: old Ingress deleted (as when the old namespace is gone)"
act 05c-old-deleted "old Ingress deleted; only the annotated new one is left" 1 k delete ingress old -n $NSB
say "5d: control, the other direction: annotate the old one too, with the new one present, starting again from nginx"
pause_edns; wipe_host $H; k delete ingress new -n $NS >/dev/null
ing $NSB old $H $ELB_NGINX; resume_edns; sleep 25
act 05d-old-annotated "old annotated for Envoy; no new Ingress" 1 annotate $NSB old $TARGET $ELB_ENVOY
k delete ingress old -n $NSB >/dev/null
