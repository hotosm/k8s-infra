#!/usr/bin/env bash
# Watch CNPG during an EKS node group upgrade. See docs/usage/upgrading-eks.md (step 4).
# Prints a line whenever something changes: healthy clusters, cordoned nodes,
# primaries still on cordoned nodes and Pending pods.
#
# Usage: CONTEXT=<kube-context> ./cnpg-roll-watch.sh
# Optional: NS=postgres INTERVAL=15
set -uo pipefail  # no -e: keep watching through API blips

: "${CONTEXT:?set CONTEXT}"
NS=${NS:-postgres} INTERVAL=${INTERVAL:-15}

k() { kubectl --context "$CONTEXT" "$@"; }

last=""
while true; do
  cordoned=$(k get nodes -o json | jq -c '[.items[] | select(.spec.unschedulable == true) | .metadata.name]')
  pending=$(k get pods -n "$NS" --field-selector status.phase=Pending -o jsonpath='{.items[*].metadata.name}')
  status=$(jq -rn --argjson cordoned "${cordoned:-[]}" --arg pending "$pending" \
      --slurpfile c <(k get clusters.postgresql.cnpg.io -n "$NS" -o json) \
      --slurpfile p <(k get pods -n "$NS" -l cnpg.io/podRole=instance -o json) '
    $c[0].items as $cl
    | [$p[0].items[]
       | select(.metadata.labels["cnpg.io/instanceRole"] == "primary")
       | select(.spec.nodeName as $n | $cordoned | index($n))
       | .metadata.labels["cnpg.io/cluster"]] as $stuck
    | "cnpg=\([$cl[] | select(.status.readyInstances == .spec.instances)] | length)/\($cl | length)"
      + " cordoned=\($cordoned | length)"
      + " primaries-on-cordoned=[\($stuck | join(" "))]"
      + " pending=[\($pending)]"' 2>/dev/null) || status="could not read cluster state"

  [ "$status" != "$last" ] && echo "$(date -u +%T) $status"
  last=$status
  sleep "$INTERVAL"
done
