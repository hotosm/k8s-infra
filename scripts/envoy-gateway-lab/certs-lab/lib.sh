# Shared helpers for the certificate scripts. Source it; do not run it. Everything goes through ../lab.sh.
LAB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
C="$LAB/certs-lab"
. "$LAB/versions.env"
EV="$LAB/results/evidence-1e"
W="$LAB/.work/certs-lab"
CA_CRT="$W/ca.crt"
CM=cert-manager
NSG=certlab-gw        # the Gateway's namespace
NSA=certlab-app       # the "app" namespace: backend, routes, Ingresses, Secrets beside the app
PORT=38443            # host port -> node port 32443 -> Gateway "certlab" listener port 443
PPORT=38080           # host port -> node port 32080 -> Gateway "plain" listener port 8443
export LAB_WAIT=120

k() { "$LAB/lab.sh" k "$@"; }
helmx() { "$LAB/lab.sh" helm "$@"; }
say() { printf '\n== %s\n' "$*"; }
die() { echo "certs-lab: $*" >&2; exit 1; }
now() { python3 -c 'import time;print("%.3f" % time.time())'; }

# ---- evidence. A file that exists is moved to results/evidence-1e/earlier/, never overwritten.
FAILS=0
evstart() {
  mkdir -p "$EV/earlier"; EVF="$EV/$1"
  [ ! -e "$EVF" ] || mv "$EVF" "$EV/earlier/$(date +%y%m%d-%H%M%S)-$1"
  echo "# $1  $(date -u +%FT%TZ)" >"$EVF"; FAILS=0
}
note() { echo "$*" | tee -a "$EVF"; }
# cap LABEL CMD...: run CMD, write its output (and exit code if not 0) to the evidence file only
cap() { local l="$1"; shift; { echo "--- $l"; "$@" 2>&1 || echo "(exit $?)"; } >>"$EVF"; }
# expect DESCRIPTION ACTUAL EXPECTED: records PASS or FAIL
expect() {
  if [ "$2" = "$3" ]; then note "PASS $1: $2"; else note "FAIL $1: got [$2], expected [$3]"; FAILS=$((FAILS + 1)); fi
}
endstep() { if [ $FAILS -eq 0 ]; then note "STEP OK"; else note "STEP FAILED: $FAILS check(s)"; exit 1; fi; }
# waitfor DESC SECONDS CMD...: poll once a second; prints the seconds it took, or fails
waitfor() {
  local d="$1" n="$2" t0=$SECONDS; shift 2
  until "$@" >/dev/null 2>&1; do
    [ $((SECONDS - t0)) -lt "$n" ] || { echo "TIMEOUT($d)" >&2; return 1; }
    sleep 1
  done
  echo $((SECONDS - t0))
}

# ---- cert-manager. Same values as HOT's apps/cert-manager.yaml (installCRDs: true) plus the pinned image digests.
cm_values() {
  cat >"$W/cm-values.yaml" <<EOV
installCRDs: true
image: {digest: $CM_DIGEST_CONTROLLER}
webhook: {image: {digest: $CM_DIGEST_WEBHOOK}}
cainjector: {image: {digest: $CM_DIGEST_CAINJECTOR}}
startupapicheck: {image: {digest: $CM_DIGEST_STARTUPAPICHECK}}
EOV
}
cm_helm() { # cm_helm [extra helm args]; installs or upgrades release cert-manager
  local name version sum chart; IFS=: read -r name version sum <<<"$CHART_CERT_MANAGER"
  chart="$LAB/.work/charts/$name-$version.tgz"
  [ -f "$chart" ] || helmx pull cert-manager --repo https://charts.jetstack.io --version "$version" --destination "$LAB/.work/charts"
  echo "$sum  $chart" | shasum -a 256 -c - >/dev/null || die "chart sha256 mismatch"
  cm_values
  helmx upgrade --install cert-manager "$chart" -n $CM --create-namespace -f "$W/cm-values.yaml" --wait --timeout 6m "$@"
}

# ---- the Gateway "certlab" (annotated with the issuer) is rendered from a list of listeners: name|host|secret|secret-namespace
GWF="$W/listeners.txt"
gw_set() { : >"$GWF"; local l; for l in "$@"; do echo "$l" >>"$GWF"; done; }
gw_add() { echo "$1" >>"$GWF"; }
gw_render() {
  cat <<EOG
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: certlab
  namespace: $NSG
  annotations:
    cert-manager.io/cluster-issuer: lab-ca
spec:
  gatewayClassName: envoy
  infrastructure:
    parametersRef: {group: gateway.envoyproxy.io, kind: EnvoyProxy, name: certlab-proxy}
  listeners:
  - name: http
    port: 80
    protocol: HTTP
    allowedRoutes: {namespaces: {from: All}}
EOG
  local n h s ns
  while IFS='|' read -r n h s ns; do
    [ -n "$n" ] || continue
    cat <<EOG
  - name: $n
    hostname: '$h'
    port: 443
    protocol: HTTPS
    tls:
      mode: Terminate
      certificateRefs:
      - {name: $s${ns:+, namespace: $ns}}
    allowedRoutes: {namespaces: {from: All}}
EOG
  done <"$GWF"
}
gw_apply() { gw_render | k apply -f - >/dev/null; }
BASE=('normal|normal.lab.example|normal-tls|' 'wild|*.wild.lab.example|wild-tls|')

# route GATEWAY NAME HOST...: an HTTPRoute in the app namespace to the backend
route() {
  local gw="$1" name="$2" h; shift 2
  { cat <<EOR
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: $name, namespace: $NSA}
spec:
  parentRefs: [{name: $gw, namespace: $NSG}]
  hostnames:
EOR
    for h in "$@"; do echo "  - '$h'"; done
    echo "  rules: [{backendRefs: [{name: web, port: 80}]}]"; } | k apply -f - >/dev/null
}

# ---- what a client sees. tlsinfo HOST [PORT] [SNI]: key=value lines, one connection, no request.
tlsinfo() {
  local host="$1" port="${2:-$PORT}" sni="${3:-$1}" out pem
  out="$(openssl s_client -connect "127.0.0.1:$port" -servername "$sni" -alpn h2,http/1.1 -CAfile "$CA_CRT" \
        -verify_hostname "$host" -showcerts </dev/null 2>&1)" || true
  if ! grep -q 'BEGIN CERTIFICATE' <<<"$out"; then echo "handshake=FAILED"; return 0; fi
  pem="$(awk '/BEGIN CERTIFICATE/{f=1} f{print} /END CERTIFICATE/{exit}' <<<"$out")"
  echo "handshake=ok"
  echo "alpn=$(sed -n 's/^ALPN protocol: //p' <<<"$out" | head -1)"
  echo "verify=$(sed -n 's/^ *Verify return code: //p' <<<"$out" | head -1)"
  echo "chain=$(grep -c 'BEGIN CERTIFICATE' <<<"$out")"
  echo "subject=$(openssl x509 -noout -subject <<<"$pem" | sed 's/^subject= *//')"
  echo "issuer=$(openssl x509 -noout -issuer <<<"$pem" | sed 's/^issuer= *//')"
  echo "serial=$(openssl x509 -noout -serial <<<"$pem" | cut -d= -f2)"
  echo "san=$(openssl x509 -noout -ext subjectAltName <<<"$pem" | grep -o 'DNS:[^,]*' | sed 's/DNS://' | tr -d ' ' | paste -sd, -)"
}
tv() { sed -n "s/^$2=//p" <<<"$1" | head -1; }   # tv INFO KEY
# curlh2 HOST [PORT]: "HTTP-status http-version" over TLS via curl --http2
curlh2() {
  curl -sk --http2 --max-time 8 --resolve "$1:${2:-$PORT}:127.0.0.1" -o /dev/null -w '%{http_code} h%{http_version}' "https://$1:${2:-$PORT}/" || echo "curl-failed"
}
# status helpers for the Gateway
lcond() { # lcond GATEWAY LISTENER TYPE -> status;reason
  k -n $NSG get gateway "$1" -o jsonpath="{.status.listeners[?(@.name==\"$2\")].conditions[?(@.type==\"$3\")]['status','reason']}" | tr ' ' ';'
}
secret_serial() { k -n "$1" get secret "$2" -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -serial | cut -d= -f2; }
cert_ready() { [ "$(k -n "$1" get certificate "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }
