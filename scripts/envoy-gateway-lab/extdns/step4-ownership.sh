#!/bin/bash
# Step 4: ownership. Existing record without a TXT, with another owner's TXT, with ours, and deleted records.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
OTHER='heritage=external-dns,external-dns/owner=someone-else,external-dns/resource=ingress/x/y'
OURS='heritage=external-dns,external-dns/owner=eks-prod-external-dns,external-dns/resource=ingress/old/gone'
seed() { # HOST TXT-VALUE|-   : alias A+AAAA to the nginx ELB, and (unless "-") cname- and aaaa- TXT records
  moto alias $Z "$1" A $ELB_NGINX >/dev/null; moto alias $Z "$1" AAAA $ELB_NGINX >/dev/null
  if [ "$2" != - ]; then moto put $Z "cname-$1" TXT 300 "$2" >/dev/null; moto put $Z "aaaa-$1" TXT 300 "$2" >/dev/null; fi
}
say "4: seeds. Records exist BEFORE the Ingresses. noowner: no TXT. other: TXT owner someone-else. ours: TXT owner eks-prod-external-dns"
pause_edns
for h in noowner other ours; do wipe_host $h.$Z; done
seed noowner.$Z -; seed other.$Z "$OTHER"; seed ours.$Z "$OURS"
for h in noowner other ours; do ing $NS $h $h.$Z $ELB_NGINX $TARGET=$ELB_ENVOY; done   # all three annotated for Envoy
mark; t0=$(date -u +%FT%TZ); zone > "$EV/04a-seeded.zone.txt"
resume_edns; sleep 35
snap 04a-annotated-with-seeds "Three Ingresses annotated for Envoy; records pre-exist: noowner (no TXT), other (other owner), ours (our owner). Only ours may change."; summarise 04a-annotated-with-seeds "$t0" >/dev/null
grep -E "noowner|other|ours" "$EV/04a-annotated-with-seeds.zone.txt" | grep -v TXT | cut -c24-140
say "4b: records deleted behind external-dns' back (host sw, annotated for Envoy). A and AAAA only; then everything; then only the TXT"
act 04b-delete-a-aaaa "deleted A and AAAA of switch.$Z, TXT left" 1 bash -c ". '$X/lib.sh'; drop_types switch.$Z A,AAAA"
act 04c-delete-all "deleted A, AAAA and both TXT of switch.$Z" 1 bash -c ". '$X/lib.sh'; wipe_host switch.$Z"
act 04d-delete-txt-only "deleted only the two TXT of switch.$Z, then removed the annotation (should NOT move the record back if ownership is gone)" 0 bash -c ". '$X/lib.sh'; drop_types switch.$Z TXT; unannotate $NS sw $TARGET"
annotate $NS sw $TARGET $ELB_ENVOY
