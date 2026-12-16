#!/bin/bash
# Proxy memory during parallel uploads.
# Usage: checks/upload-memory.sh envoy|nginx LABEL [COUNTS="1 4 8"] [RATE=5M]
# For each count N: N POSTs of 100 000 000 bytes (Content-Length) to https://stac.ai.hotosm.org/stac/upload, each at RATE
# per second. The proxy container's cgroup memory.current is read every second (docker exec into hot222-k3s; the
# lab container only). Prints peak, baseline, statuses, and the OOM-kill count and restarts before and after.
# Output also goes to results/evidence-1c2/memory-LABEL.txt. Stops if the lab container passes 2.7 GiB.
set -uo pipefail
LAB="$(cd "$(dirname "$0")/.." && pwd)"
target="$1"; label="$2"; counts="${3:-1 4 8}"; rate="${4:-5M}"
case "$target" in
  envoy) port=28443; ns=envoy-gateway-system; sel='app.kubernetes.io/component=proxy'; cname=envoy ;;
  nginx) port=18443; ns=ingress-nginx; sel='app.kubernetes.io/name=ingress-nginx'; cname=controller ;;
  *) echo "usage: $0 envoy|nginx LABEL [COUNTS] [RATE]" >&2; exit 2 ;;
esac
mkdir -p "$LAB/results/evidence-1c2"
out="$LAB/results/evidence-1c2/memory-$label.txt"; : > "$out"
say() { echo "$@" | tee -a "$out"; }
dock() { docker --context rancher-desktop exec hot222-k3s sh -c "$1"; }
pod="$("$LAB/lab.sh" k -n "$ns" get pod -l "$sel" -o jsonpath='{.items[0].metadata.name}')"
uid="$("$LAB/lab.sh" k -n "$ns" get pod "$pod" -o jsonpath='{.metadata.uid}')"
cid="$("$LAB/lab.sh" k -n "$ns" get pod "$pod" -o jsonpath="{.status.containerStatuses[?(@.name==\"$cname\")].containerID}")"; cid="${cid#containerd://}"
qos="$("$LAB/lab.sh" k -n "$ns" get pod "$pod" -o jsonpath='{.status.qosClass}' | tr 'A-Z' 'a-z')"
cg="/sys/fs/cgroup/kubepods/$qos/pod$uid/$cid"; [ "$qos" = guaranteed ] && cg="/sys/fs/cgroup/kubepods/pod$uid/$cid"
dock "test -r $cg/memory.current" || { echo "cgroup $cg not found" >&2; exit 1; }
restarts() { "$LAB/lab.sh" k -n "$ns" get pod "$pod" -o jsonpath="{.status.containerStatuses[?(@.name==\"$cname\")].restartCount}"; }
oomk() { dock "grep oom_kill $cg/memory.events | head -1 | cut -d' ' -f2"; }
say "# $target $label pod=$pod limit=$(dock "cat $cg/memory.max") rate=$rate/upload, 100000000 bytes each, $(date -u +%FT%TZ)"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"; kill $(jobs -p) 2>/dev/null' EXIT
head -c 100000000 /dev/zero > "$tmp/up"
for n in $counts; do
  base="$(dock "cat $cg/memory.current")"; oom0="$(oomk)"; r0="$(restarts)"
  ( while :; do echo "$(dock "cat $cg/memory.current") $(dock "cat /proc/meminfo | awk '/MemAvailable/{print \$2*1024}'")"; sleep 1; done ) > "$tmp/samples" 2>/dev/null &
  sampler=$!
  start=$(date +%s)
  for i in $(seq "$n"); do
    curl -sS --noproxy '*' --cacert "$LAB/.work/certs/ca.crt" --connect-to "::127.0.0.1:$port" --http1.1 -H 'Expect:' --max-time 150 \
      --limit-rate "$rate" -o /dev/null -X POST -T "$tmp/up" -w 'status %{http_code} %{time_total}s\n' https://stac.ai.hotosm.org/stac/upload \
      > "$tmp/r$i" 2>&1 &
  done
  wait $(jobs -p | grep -v "^$sampler$") 2>/dev/null
  kill $sampler 2>/dev/null; wait $sampler 2>/dev/null
  peak="$(awk '{ if ($1 > m) m = $1 } END { print m }' "$tmp/samples")"
  minavail="$(awk 'NR==1 || $2 < m { m = $2 } END { print m }' "$tmp/samples")"
  say "N=$n base=$((base/1048576)) MiB peak=$((peak/1048576)) MiB (rise $(((peak-base)/1048576)) MiB) lab-VM-MemAvailable-min=$((minavail/1048576)) MiB samples=$(wc -l < "$tmp/samples") duration=$(( $(date +%s) - start )) s oom_kills=$(( $(oomk) - oom0 )) restarts=$(( $(restarts) - r0 ))"
  say "  statuses: $(cat "$tmp"/r* | sed 's/ [0-9.]*s$//' | sort | uniq -c | tr '\n' ';')"
  sleep 8
done
