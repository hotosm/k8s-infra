#!/bin/bash
# Step 3: HOT's values set "annotationFilter: true". What does it do in chart 1.18.0 / external-dns 0.18.0?
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
chart="$LAB/.work/charts/external-dns-1.18.0.tgz"
say "3a: what the chart renders from HOT's values (no cluster needed)"
{
  echo "# helm template, HOT's values.yaml + lab overlay. Container args:"
  helmx template external-dns "$chart" -n $NS -f "$X/hot-values.yaml" -f "$X/lab-values.yaml" --set "initContainers[0].image=x" \
    | sed -n '/^          args:/,/^          ports:/p' | grep -v "ports:"
  echo; echo "# grep for annotation-filter / zone-type in the rendered manifest (no match = the flag is not set):"
  helmx template external-dns "$chart" -n $NS -f "$X/hot-values.yaml" -f "$X/lab-values.yaml" --set "initContainers[0].image=x" \
    | grep -ci "annotation-filter\|zone-type" || true
  echo; echo "# the chart's own values and templates mention annotationFilter how often?"
  tar xzOf "$chart" external-dns/values.yaml external-dns/templates/deployment.yaml | grep -ci "annotationFilter\|annotation-filter" || true
} | tee "$EV/03a-rendered-args.txt"

say "3b: Ingress and (later, step 7) HTTPRoute with NO annotation at all"
ing $NS noann noann.k8s-prod.hotosm.org $ELB_NGINX
act 03b-ingress-no-annotation "Ingress without any annotation, HOT's real values (annotationFilter: true is set)" 1 true
grep noann "$EV/03b-ingress-no-annotation.zone.txt" | cut -c1-150 || true

say "3c: what --annotation-filter=true WOULD do, if the chart passed it (extraArgs). Ingress af-plain has no annotation, af-key has one named 'true'"
install_edns --set 'extraArgs[0]=--annotation-filter=true' >/dev/null
ing $NS af-plain af-plain.k8s-prod.hotosm.org $ELB_NGINX
ing $NS af-key af-key.k8s-prod.hotosm.org $ELB_NGINX true=yes
act 03c-flag-true "with --annotation-filter=true: af-plain (no annotation) and af-key (annotation key 'true')" 0 true
grep "af-" "$EV/03c-flag-true.zone.txt" | cut -c1-120 || echo "(no af- records)"
say "3d: back to HOT's values"
install_edns >/dev/null
act 03d-back "flag removed again; af-plain and af-key should now get records" 1 true
grep "af-" "$EV/03d-back.zone.txt" | cut -c1-120 || true
k delete ingress af-plain af-key noann -n $NS >/dev/null
