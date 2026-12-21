# Shared helpers for the external-dns scripts. Source it; do not run it.
# Everything goes through ../lab.sh, so only the lab cluster is reachable.
LAB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
X="$LAB/extdns"
. "$LAB/versions.env"
EV="$LAB/results/evidence-1d"
mkdir -p "$EV"
NS=extdns-lab
NSB=extdns-lab-b
MARK="$LAB/.work/extdns-mark"
ELB_NGINX=hot-nginx-1111.us-east-1.elb.amazonaws.com    # fake; looks like HOT's nginx load balancer
ELB_ENVOY=hot-envoy-2222.us-east-1.elb.amazonaws.com    # fake; looks like the Envoy one
export LAB_WAIT=120

k() { "$LAB/lab.sh" k "$@"; }
helmx() { "$LAB/lab.sh" helm "$@"; }
say() { printf '\n== %s\n' "$*"; }
die() { echo "extdns: $*" >&2; exit 1; }

# zone: print every record of every moto zone
zone() { k exec -i -n $NS deploy/moto -- python - dump < "$X/moto-client.py"; }
moto() { k exec -i -n $NS deploy/moto -- python - "$@" < "$X/moto-client.py"; }

mark() { date -u +%Y-%m-%dT%H:%M:%SZ > "$MARK"; }
# edlog: external-dns log lines since the last mark, without the Kubernetes client noise
edlog() { k logs -n $NS deploy/external-dns --since-time="$(cat "$MARK")" 2>&1 | grep -v 'reflector\|Starting reflector\|Listing and watching' || true; }

# snap NAME [NOTE]: save the zone and the log lines since the last snap, then move the mark
snap() {
  mkdir -p "$EV"
  { [ -n "${2:-}" ] && echo "# $2"; zone; } > "$EV/$1.zone.txt"
  edlog > "$EV/$1.log.txt"
  mark
  echo "-- $1: $(grep -c . "$EV/$1.zone.txt") zone lines, $(grep -c . "$EV/$1.log.txt") log lines"
}

# await REGEX [SECONDS]: wait until the zone dump matches REGEX (grep -E), then print how long it took
await() {
  local t0=$SECONDS end=$((SECONDS + ${2:-90}))
  until zone | grep -Eq "$1"; do
    [ $SECONDS -lt $end ] || { echo "TIMEOUT waiting for: $1"; return 1; }
    sleep 1
  done
  echo "-- zone matched /$1/ after $((SECONDS - t0)) s"
}
# settle: wait for N more quiet external-dns rounds (default 2), so a "nothing changed" claim is real
rounds() { edlog | grep -c "${1:-All records are already up to date}" || true; }
settle() { local n=${1:-2} end=$((SECONDS + 90)); until [ "$(rounds)" -ge "$n" ]; do [ $SECONDS -lt $end ] || break; sleep 1; done; }

# ing NS NAME HOST ELB [KEY=VALUE annotations...]: create or update an Ingress and give it a fake load balancer
# address in its status. Class "extdns-nobody" is watched by no controller, so nothing overwrites the status.
ing() {
  local ns=$1 name=$2 host=$3 elb=$4; shift 4
  local ann="" a empty=" {}"
  for a in "$@"; do ann="$ann
    ${a%%=*}: \"${a#*=}\""; done
  k apply -f - <<YAML >/dev/null
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: $name
  namespace: $ns
  labels: {extdns-lab: "1"}
  annotations:${ann:-$empty}
spec:
  ingressClassName: extdns-nobody
  rules:
    - host: $host
      http:
        paths:
          - {path: /, pathType: Prefix, backend: {service: {name: none, port: {number: 80}}}}
YAML
  k patch ingress "$name" -n "$ns" --subresource=status --type=merge \
    -p "{\"status\":{\"loadBalancer\":{\"ingress\":[{\"hostname\":\"$elb\"}]}}}" >/dev/null
}
# annotate NS NAME KEY VALUE | unannotate NS NAME KEY
annotate() { k annotate ingress "$2" -n "$1" "$3=$4" --overwrite >/dev/null; }
unannotate() { k annotate ingress "$2" -n "$1" "$3-" >/dev/null; }
TARGET=external-dns.alpha.kubernetes.io/target
TTL=external-dns.alpha.kubernetes.io/ttl

# install_edns [extra helm args]: HOT's values, then the lab overlay, then any extra args (chart pinned by sha256)
install_edns() { # extra helm args...
  local name ver sum chart
  IFS=: read -r name ver sum <<<"$CHART_EXTERNAL_DNS"
  chart="$LAB/.work/charts/$name-$ver.tgz"
  [ -f "$chart" ] || helmx pull external-dns --repo https://kubernetes-sigs.github.io/external-dns --version "$ver" --destination "$LAB/.work/charts"
  echo "$sum  $chart" | shasum -a 256 -c - >/dev/null
  helmx upgrade --install external-dns "$chart" -n $NS -f "$X/hot-values.yaml" -f "$X/lab-values.yaml" --set "initContainers[0].image=$PYTHON_IMAGE" "$@" --wait --timeout 3m
}

# summarise NAME: from the saved log, print when the change was applied and how many sync rounds it took.
# A round starts at the line "Applying provider record filter". The first line "Desired change" is the round that wrote.
summarise() {
  python3 - "$EV/$1.log.txt" "$2" <<'PY' | tee "$EV/$1.summary.txt"
import re, sys, datetime as d
lines = open(sys.argv[1]).read().splitlines()
t = lambda l: d.datetime.strptime(re.search(r'time="([^"]+)"', l).group(1), "%Y-%m-%dT%H:%M:%SZ")
t0 = d.datetime.strptime(sys.argv[2], "%Y-%m-%dT%H:%M:%SZ") if len(sys.argv) > 2 and sys.argv[2] else None
rounds = [t(l) for l in lines if "Applying provider record filter" in l]
chg = [l for l in lines if "Desired change" in l]
print("change started at %s; %d sync rounds seen in this step" % (t0, len(rounds)))
if chg:
    first = t(chg[0]); n = sum(1 for r in rounds if r <= first)
    print("first write at %s = %.0f s after the change, sync round number %d after it" % (first, (first - t0).total_seconds() if t0 else -1, n))
    print("rounds that wrote anything: %d" % len({t(l) for l in chg}))
    for l in chg: print("  " + re.sub(r'^time="[^"]+" ', '', l)[:200])
else:
    print("no 'Desired change' line: external-dns wrote nothing in this step")
PY
}

# act NAME NOTE EXPECT_CHANGE(1|0) CMD...: run CMD, wait until the zone changes (or for 3 quiet rounds), settle, save evidence
act() {
  local name=$1 note=$2 chg=$3; shift 3
  local t0 i prev="$LAB/.work/extdns-prev.txt"
  zone > "$prev"; mark; t0=$(date -u +%FT%TZ)
  "$@"
  if [ "$chg" = 1 ]; then
    for i in $(seq 1 60); do zone | diff -q - "$prev" >/dev/null || break; sleep 1; done
    sleep 25     # two or three more rounds, to see whether it settles
  else
    sleep 35     # three or four rounds with no expected change
  fi
  snap "$name" "$note"
  summarise "$name" "$t0"
}

ELB_ENVOY_HIGH=zz-envoy-3333.us-east-1.elb.amazonaws.com   # sorts AFTER hot-nginx-... (used to show the tie-break is the target text)
Z=k8s-prod.hotosm.org
# pause_edns / resume_edns: scale external-dns to 0 / 1, so that a set of objects is there before the first sync
pause_edns() { k scale deploy/external-dns -n $NS --replicas=0 >/dev/null; k wait -n $NS --for=delete pod -l app.kubernetes.io/name=external-dns --timeout=60s >/dev/null 2>&1 || true; }
resume_edns() { k scale deploy/external-dns -n $NS --replicas=1 >/dev/null; k rollout status deploy/external-dns -n $NS --timeout=120s >/dev/null; }
# wipe_host HOST [ZONE]: remove every record of a host straight in moto (A, AAAA and the ownership TXT records), to start fresh.
# Uses "moto drop" (rebuilds the zone), because moto 5.1.22 refuses to CREATE a record again after a DELETE.
wipe_host() { moto drop "${2:-$Z}" "$1" >/dev/null 2>&1 || true; }
# drop_types HOST TYPES [ZONE]: remove only some record types of a host, e.g. A,AAAA or TXT
drop_types() { moto drop "${3:-$Z}" "$1" "$2"; }

# ---- Gateway API fakes (steps 7 and 8). The GatewayClass belongs to a controller nobody runs, so nothing touches the status.
GW_API=gateway.networking.k8s.io
# gw NAME ELB [labelled=yes|no]: Gateway with a fake address in its status
gw() {
  local labels='{extdns-lab: "1"}'; [ "${3:-yes}" = yes ] && labels='{extdns-lab: "1", extdns-gw: hot}'
  k apply -f - >/dev/null <<YAML
apiVersion: $GW_API/v1
kind: GatewayClass
metadata: {name: extdns-nobody}
spec: {controllerName: example.com/nobody}
---
apiVersion: $GW_API/v1
kind: Gateway
metadata: {name: $1, namespace: $NS, labels: $labels}
spec:
  gatewayClassName: extdns-nobody
  listeners: [{name: http, port: 80, protocol: HTTP, allowedRoutes: {namespaces: {from: Same}}}]
YAML
  k patch gateway "$1" -n $NS --subresource=status --type=merge \
    -p "{\"status\":{\"addresses\":[{\"type\":\"Hostname\",\"value\":\"$2\"}]}}" >/dev/null
}
# route NAME HOST GATEWAY: HTTPRoute (label extdns-lab=1, so --label-filter lets it through) plus an "Accepted" status
route() {
  k apply -f - >/dev/null <<YAML
apiVersion: $GW_API/v1
kind: HTTPRoute
metadata: {name: $1, namespace: $NS, labels: {extdns-lab: "1"}}
spec:
  parentRefs: [{name: $3}]
  hostnames: ["$2"]
  rules: [{backendRefs: [{name: none, port: 80}]}]
YAML
  k patch httproute "$1" -n $NS --subresource=status --type=merge -p "{\"status\":{\"parents\":[{\"parentRef\":{\"group\":\"$GW_API\",\"kind\":\"Gateway\",\"name\":\"$3\"},\"controllerName\":\"example.com/nobody\",\"conditions\":[{\"type\":\"Accepted\",\"status\":\"True\",\"reason\":\"Accepted\",\"message\":\"fake\",\"lastTransitionTime\":\"$(date -u +%FT%TZ)\",\"observedGeneration\":1}]}]}}" >/dev/null
}
routes_on() { install_edns -f "$X/values-route.yaml" >/dev/null; }
routes_on_nofilter() { install_edns -f "$X/values-route-nofilter.yaml" >/dev/null; }
routes_off() { install_edns >/dev/null; }
