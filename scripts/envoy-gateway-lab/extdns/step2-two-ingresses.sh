#!/bin/bash
# Step 2: one host, two Ingresses. Which one wins? Annotation on one, then the other, then both; then names/order swapped.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
H=dup.k8s-prod.hotosm.org
pause_edns; k delete ingress a-first z-second x -n $NS --ignore-not-found >/dev/null; k delete ingress x -n $NSB --ignore-not-found >/dev/null; wipe_host $H; resume_edns
say "2a: two Ingresses (a-first created first, z-second second), both on nginx, no annotation"
act 02a-both-nginx "a-first and z-second, both nginx ELB, no annotation" 1 bash -c ". '$X/lib.sh'; ing $NS a-first $H $ELB_NGINX; sleep 3; ing $NS z-second $H $ELB_NGINX"
say "2b: annotation only on a-first (the older, alphabetically first)"
act 02b-annotate-first "target=envoy on a-first only" 1 annotate $NS a-first $TARGET $ELB_ENVOY
say "2c: move it: annotation only on z-second"
act 02c-annotate-second "target on z-second only (removed from a-first)" 0 bash -c ". '$X/lib.sh'; unannotate $NS a-first $TARGET; annotate $NS z-second $TARGET $ELB_ENVOY"
say "2d: both annotated"
act 02d-both "target on both" 0 annotate $NS a-first $TARGET $ELB_ENVOY
# From here on every case starts with no record at all (wiped in moto) and both Ingresses already there when
# external-dns starts, so no earlier owner can decide. fresh NAME NOTE FIRST SECOND ANNOTATED [ELB]
fresh() {
  local name=$1 note=$2 first=$3 second=$4 ann=$5 elb=${6:-$ELB_ENVOY}
  pause_edns
  k delete ingress a-first z-second -n $NS --ignore-not-found >/dev/null
  wipe_host $H
  ing $NS "$first" $H $ELB_NGINX $( [ "$ann" = "$first" ] && echo "$TARGET=$elb" )
  sleep 3
  ing $NS "$second" $H $ELB_NGINX $( [ "$ann" = "$second" ] && echo "$TARGET=$elb" )
  mark; local t0; t0=$(date -u +%FT%TZ)
  resume_edns; sleep 25
  snap "$name" "$note"; summarise "$name" "$t0" >/dev/null
}
say "2e-2h: fresh record, envoy name sorts BEFORE nginx name (hot-envoy < hot-nginx). Order x annotated Ingress"
fresh 02e-fresh-ann-z-created-last "created a-first, z-second; annotation on z-second (last created)" a-first z-second z-second
fresh 02f-fresh-ann-z-created-first "created z-second, a-first; annotation on z-second (first created)" z-second a-first z-second
fresh 02g-fresh-ann-a-created-first "created a-first, z-second; annotation on a-first (first created)" a-first z-second a-first
fresh 02h-fresh-ann-a-created-last "created z-second, a-first; annotation on a-first (last created)" z-second a-first a-first
say "2i-2j: fresh record, envoy name sorts AFTER nginx name (zz-envoy > hot-nginx)"
fresh 02i-high-ann-z "envoy name sorts after nginx; annotation on z-second" a-first z-second z-second $ELB_ENVOY_HIGH
fresh 02j-high-ann-a "envoy name sorts after nginx; annotation on a-first" a-first z-second a-first $ELB_ENVOY_HIGH
say "2k: same Ingress name in two namespaces, annotation only on the one in $NSB, created second"
pause_edns; k delete ingress a-first z-second x -n $NS --ignore-not-found >/dev/null; k delete ingress x -n $NSB --ignore-not-found >/dev/null; wipe_host $H
ing $NS x $H $ELB_NGINX; sleep 3; ing $NSB x $H $ELB_NGINX $TARGET=$ELB_ENVOY
mark; t0=$(date -u +%FT%TZ); resume_edns; sleep 25; snap 02k-two-namespaces "x in $NS (nginx, first) and x in $NSB (annotated, second)"; summarise 02k-two-namespaces "$t0" >/dev/null
k delete ingress x -n $NS --ignore-not-found >/dev/null; k delete ingress x -n $NSB --ignore-not-found >/dev/null
