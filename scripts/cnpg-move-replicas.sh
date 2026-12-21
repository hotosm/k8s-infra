#!/usr/bin/env bash
# Move CNPG replicas off cordoned nodes during an EKS node group upgrade.
# See docs/usage/upgrading-eks.md (step 4).
#
# Run it once EKS has launched the new nodes and cordoned the old ones.
#   Phase 1: for each healthy cluster with 2+ instances, delete every replica pod
#            on a cordoned node. It restarts on a new node in its volume's zone and
#            the operator switches the primary over to it. Primaries are never touched.
#   Phase 2: the operator can miss a switchover, so until no primary is left on a
#            cordoned node, annotate its Ready replica to trigger a reconcile.
#
# Usage: CONTEXT=<kube-context> ./cnpg-move-replicas.sh            # dry run
#        CONTEXT=<kube-context> DRY_RUN=0 ./cnpg-move-replicas.sh  # for real
# Optional: NS=postgres NG=core NUDGE_MINUTES=30 NUDGE_EVERY=20
set -euo pipefail

: "${CONTEXT:?set CONTEXT}"
DRY_RUN=${DRY_RUN:-1} NS=${NS:-postgres} NG=${NG:-core}
NUDGE_MINUTES=${NUDGE_MINUTES:-30} NUDGE_EVERY=${NUDGE_EVERY:-20}

k() { kubectl --context "$CONTEXT" "$@" </dev/null; }
log() { echo "$(date -u +%T) $*"; }

cordoned_nodes() {  # JSON array of cordoned node names
  k get nodes -o json | jq -c '[.items[] | select(.spec.unschedulable == true) | .metadata.name]'
}

volume_zones() {  # zones the pod's volumes are bound to, one per line
  local pvc pv
  for pvc in $(k get pod -n "$NS" "$1" -o jsonpath='{.spec.volumes[*].persistentVolumeClaim.claimName}'); do
    pv=$(k get pvc -n "$NS" "$pvc" -o jsonpath='{.spec.volumeName}')
    k get pv "$pv" -o json | jq -r '
      .spec.nodeAffinity.required.nodeSelectorTerms[]?.matchExpressions[]?
      | select(.key | test("zone")) | .values[]'
  done | sort -u
}

# Zones with at least one Ready, schedulable node in the node group (count per zone)
zone_counts=$(k get nodes -o json | jq -r --arg ng "$NG" '
  .items[]
  | select(.metadata.labels["eks.amazonaws.com/nodegroup"] == $ng and .spec.unschedulable != true)
  | select(any(.status.conditions[]; .type == "Ready" and .status == "True"))
  | .metadata.labels["topology.kubernetes.io/zone"]' | sort | uniq -c)
echo "Schedulable $NG nodes: $(awk '{printf "%s=%s ", $2, $1}' <<<"$zone_counts")"

cordoned=$(cordoned_nodes)
if [ "$cordoned" = "[]" ]; then
  echo "No cordoned nodes, nothing to do. Has EKS started the roll?"
  exit 0
fi

# Phase 1: move replicas
clusters=$(k get clusters.postgresql.cnpg.io -n "$NS" -o json)
pods=$(k get pods -n "$NS" -l cnpg.io/podRole=instance -o json)
moved=0 skipped=0
skip() { echo "SKIP $*"; skipped=$((skipped + 1)); }

while read -r cluster ready instances primary; do
  if [ "$ready" != "$instances" ]; then
    skip "$cluster: not healthy ($ready/$instances ready)"
    continue
  fi
  while read -r pod node; do
    zone=$(volume_zones "$pod")
    if [ "$(grep -c . <<<"$zone" || true)" != 1 ]; then
      skip "$cluster/$pod: volumes not in exactly one zone (${zone//$'\n'/ })"
    elif ! awk '{print $2}' <<<"$zone_counts" | grep -qx "$zone"; then
      skip "$cluster/$pod: no schedulable $NG node in $zone"
    else
      if [ "$DRY_RUN" = 1 ]; then
        echo "WOULD MOVE $cluster/$pod ($node, $zone)"
      else
        echo "MOVE $cluster/$pod ($node, $zone)"
        k delete pod -n "$NS" "$pod" --wait=false >/dev/null
      fi
      moved=$((moved + 1))
    fi
  done < <(jq -r --arg c "$cluster" --arg p "$primary" --argjson cordoned "$cordoned" '
    .items[]
    | select(.metadata.labels["cnpg.io/cluster"] == $c and .metadata.name != $p)
    | select(.spec.nodeName as $n | $cordoned | index($n))
    | "\(.metadata.name) \(.spec.nodeName)"' <<<"$pods")
done < <(jq -r '
  .items[] | select(.spec.instances > 1)
  | "\(.metadata.name) \(.status.readyInstances // 0) \(.spec.instances) \(.status.currentPrimary)"' <<<"$clusters")

if [ "$DRY_RUN" = 1 ]; then
  echo "Dry run: would move $moved, skipped $skipped. Run with DRY_RUN=0 to move them."
  exit 0
fi
log "Phase 1 done: moved $moved, skipped $skipped"

# Phase 2: nudge primaries still on cordoned nodes
deadline=$(( $(date +%s) + NUDGE_MINUTES * 60 ))
last=""
while [ "$(date +%s)" -lt "$deadline" ]; do
  cordoned=$(cordoned_nodes)
  # "<cluster> <ready replica on a schedulable node, or empty>" per primary on a cordoned node
  stuck=$(jq -rn --argjson cordoned "$cordoned" \
      --slurpfile c <(k get clusters.postgresql.cnpg.io -n "$NS" -o json) \
      --slurpfile p <(k get pods -n "$NS" -l cnpg.io/podRole=instance -o json) '
    $p[0].items as $pods
    | $c[0].items[] | select(.spec.instances > 1)
    | .metadata.name as $cl | .status.currentPrimary as $prim
    | ($pods[] | select(.metadata.name == $prim) | .spec.nodeName) as $pnode
    | select($cordoned | index($pnode))
    | [$pods[]
       | select(.metadata.labels["cnpg.io/cluster"] == $cl and .metadata.name != $prim)
       | select(.spec.nodeName as $n | $cordoned | index($n) | not)
       | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))
       | .metadata.name][0] as $replica
    | "\($cl) \($replica // "")"')

  if [ -z "$stuck" ]; then
    log "Phase 2 done: no primary left on a cordoned node"
    exit 0
  fi
  while read -r cluster replica; do
    if [ -n "$replica" ]; then
      log "NUDGE $cluster: primary on a cordoned node, replica $replica ready on a schedulable node"
      k annotate pod -n "$NS" "$replica" upgrade-nudge="$(date +%s)" --overwrite >/dev/null
    fi
  done <<<"$stuck"

  waiting=$(awk '{print $1}' <<<"$stuck" | xargs)
  [ "$waiting" != "$last" ] && log "Waiting for switchover: $waiting"
  last=$waiting
  sleep "$NUDGE_EVERY"
done
log "Timed out after ${NUDGE_MINUTES}m, primaries still on cordoned nodes: $last. Check by hand."
exit 1
