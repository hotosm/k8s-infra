#!/bin/bash
# Offline: what does ingress2gateway v1.2.0 convert and drop for the 19 lab Ingresses? Never touches a cluster.
# Downloads the Darwin_arm64 release into .work/i2gw/, checks it against checksums.txt, then runs every variant.
set -euo pipefail
LAB="$(cd "$(dirname "$0")/.." && pwd)"
W="$LAB/.work/i2gw"
R="$LAB/results/i2gw"
V=v1.2.0
BASE="https://github.com/kubernetes-sigs/ingress2gateway/releases/download/$V"
TAR=ingress2gateway_Darwin_arm64.tar.gz
mkdir -p "$W" "$R"

# an empty kubeconfig: the tool cannot see ~/.kube/config
: > "$W/empty-kubeconfig"
export KUBECONFIG="$W/empty-kubeconfig"

[ -f "$W/checksums.txt" ] || curl -fsSL -o "$W/checksums.txt" "$BASE/checksums.txt"
[ -f "$W/$TAR" ] || curl -fsSL -o "$W/$TAR" "$BASE/$TAR"
(cd "$W" && grep " $TAR\$" checksums.txt | shasum -a 256 -c -) | tee "$R/checksum.txt"
if [ ! -x "$W/bin/ingress2gateway" ]; then mkdir -p "$W/bin"; tar -xzf "$W/$TAR" -C "$W/bin"; fi
BIN="$W/bin/ingress2gateway"
"$BIN" version > "$R/version.txt" 2>&1 || true
"$BIN" print --help > "$R/print-help.txt" 2>&1

# The tool can't resolve named Service ports offline (it ignores Service objects in --input-file and fails with
# "cannot find port with name http"). Keep the raw failure as evidence, then convert on copies where the only change
# is: port.name -> port.number, using the numbers in backend/services.txt.
files=()
for f in "$LAB"/ingresses/*.yaml; do files+=(--input-file "$f"); done
"$BIN" print --providers ingress-nginx "${files[@]}" > /dev/null 2> "$R/raw-named-ports-error.txt" || true
mkdir -p "$W/in"
python3 -I - "$LAB/backend/services.txt" "$LAB/ingresses" "$W/in" <<'PY'
import sys, re, glob, os
svc, src, dst = sys.argv[1:4]
num = {}
for l in open(svc):
    if l.startswith('#') or not l.strip(): continue
    ns, name, port, pname, bp = l.split()
    num[name] = port
for f in sorted(glob.glob(src + '/*.yaml')):
    out, cur = [], None
    for line in open(f).read().split('\n'):
        m = re.match(r'(\s+)name: (http|endpoint)\s*$', line)
        if m and cur in num:
            line = m.group(1) + 'number: ' + num[cur]
        else:
            m = re.match(r'\s+name: (\S+)\s*$', line)
            if m: cur = m.group(1)
        out.append(line)
    open(os.path.join(dst, os.path.basename(f)), 'w').write('\n'.join(out))
PY
files=()
for f in "$W"/in/*.yaml; do files+=(--input-file "$f"); done

# run NAME FLAGS...: stdout (manifests) and stderr (warnings) saved separately
run() {
  local name=$1; shift
  "$BIN" print --no-color --providers ingress-nginx "${files[@]}" --kubeconfig "$KUBECONFIG" "$@" \
    > "$R/$name.yaml" 2> "$R/$name.warnings.txt" || echo "exit $? for $name" >> "$R/$name.warnings.txt"
}
run standard --emitter standard
run standard-experimental --emitter standard --allow-experimental-gw-api
run envoy-gateway --emitter envoy-gateway
run envoy-gateway-experimental --emitter envoy-gateway --allow-experimental-gw-api

# Traefik: is there an emitter? (v1.2.0 lists only agentgateway airlock-microgateway envoy-gateway gce kgateway standard)
if "$BIN" print --providers ingress-nginx "${files[@]}" --emitter traefik > "$R/traefik-emitter.yaml" 2> "$R/traefik-emitter.txt"; then
  echo "traefik emitter: accepted" >> "$R/traefik-emitter.txt"
else
  echo "traefik emitter: rejected (exit $?)" >> "$R/traefik-emitter.txt"
fi
echo done; wc -l "$R"/*.warnings.txt
