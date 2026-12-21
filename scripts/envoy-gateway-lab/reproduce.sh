#!/bin/bash
# Builds the lab from nothing, runs the main tests, and checks the counts. About 15 minutes.
#   ./reproduce.sh          needs an empty start: it stops if the lab cluster already exists
#   ./reproduce.sh test     only the tests, on a lab that is already running
# Expected: nginx 75 pass, 0 fail; Envoy 48 pass, 26 fail, 1 control; none not run. Exit 0 only if both match.
# The nginx run is saved as results/nginx.json (Envoy is compared with it); the Envoy run goes to .work/.
set -euo pipefail
LAB="$(cd "$(dirname "$0")" && pwd)"
cd "$LAB"
mode="${1:-all}"
case "$mode" in all | test) ;; *) echo "usage: $0 [test]" >&2; exit 2 ;; esac
say() { echo; echo "== $(date +%H:%M:%S) $*"; }
awake=""; command -v caffeinate >/dev/null && awake="caffeinate -i"

mkdir -p results
say "Test files unchanged?"
shasum -a 256 -c test/frozen.sha256

if [ "$mode" = all ]; then
  docker --context rancher-desktop version >/dev/null
  if docker --context rancher-desktop container inspect hot222-k3s >/dev/null 2>&1; then
    echo "The lab cluster already exists. Run ./reproduce.sh test, or delete it first with ./lab.sh down" >&2
    exit 1
  fi
  say "Cluster"; ./lab.sh up
  say "nginx, as HOT runs it"; nginx/install.sh
  say "Test backend, certificates and Ingresses"; ./deploy.sh
  say "Envoy Gateway, routes and policies"; envoy/install.sh policies
fi

say "Does the test tool catch wrong answers?"
python3 test/run.py --self-test | tail -1
# Envoy is expected to fail some cases, so the exit code isn't the verdict. The counts below are.
say "nginx, 75 cases (saved as results/nginx.json, the baseline for Envoy)"
rm -f results/nginx.json
$awake python3 test/run.py nginx --long --save nginx || true
[ -f results/nginx.json ] || { echo "nginx: the run saved no result" >&2; exit 1; }
say "envoy, 75 cases"
rm -f .work/last-envoy.json
$awake python3 test/run.py envoy --long || true
[ -f .work/last-envoy.json ] || { echo "envoy: the run saved no result" >&2; exit 1; }

say "Expected counts?"
python3 - <<'P'
import json, sys
want = {"nginx": ("results/nginx.json", {"pass": 75, "fail": 0, "not run": 0, "control": 0}),
        "envoy": (".work/last-envoy.json", {"pass": 48, "fail": 26, "not run": 0, "control": 1})}
bad = 0
for target, (path, counts) in want.items():
    got = json.load(open(path))["count"]
    ok = all(got.get(k) == v for k, v in counts.items())
    print(f"{target}: pass {got.get('pass')}, fail {got.get('fail')}, not run {got.get('not run')}, control {got.get('control')}", "- as expected" if ok else f"- WRONG, expected {counts}")
    bad += not ok
sys.exit(1 if bad else 0)
P
