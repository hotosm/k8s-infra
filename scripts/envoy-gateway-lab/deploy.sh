#!/bin/bash
# Puts the lab CA and certificates, the test backend and HOT's Ingresses into the lab cluster. Safe to repeat.
#   ./deploy.sh         deploy everything, then check that every Service answers
#   ./deploy.sh diff    show how the Ingresses in the cluster differ from ingresses/ (exit 1 if they do)
set -euo pipefail
LAB="$(cd "$(dirname "$0")" && pwd)"
. "$LAB/versions.env"
CERTS="$LAB/.work/certs"
SERVICES="$LAB/backend/services.txt"
k() { "$LAB/lab.sh" k "$@"; }
table() { grep -v '^#' "$SERVICES"; }

make_ca() {
  openssl req -x509 -newkey rsa:2048 -nodes -days 365 -subj "/CN=hot222 lab CA" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -keyout "$CERTS/ca.key" -out "$CERTS/ca.crt" 2>/dev/null
}

# certificate NAMESPACE SECRET HOST: a certificate for HOST, signed by the lab CA, as a TLS secret.
# Its common name is the secret's name, so a test can see which one is served.
certificate() {
  local file="$CERTS/$2"
  if [ ! -f "$file.crt" ]; then
    openssl req -newkey rsa:2048 -nodes -subj "/CN=$2" -keyout "$file.key" -out "$file.csr" 2>/dev/null
    printf '%s\n' "subjectAltName=DNS:$3" "basicConstraints=critical,CA:FALSE" "extendedKeyUsage=serverAuth" \
      "keyUsage=critical,digitalSignature,keyEncipherment" "subjectKeyIdentifier=hash" "authorityKeyIdentifier=keyid" > "$file.ext"
    openssl x509 -req -in "$file.csr" -CA "$CERTS/ca.crt" -CAkey "$CERTS/ca.key" -CAcreateserial -days 365 \
      -extfile "$file.ext" -out "$file.crt" 2>/dev/null
  fi
  k -n "$1" create secret tls "$2" --cert="$file.crt" --key="$file.key" --dry-run=client -o yaml | k apply -f - >/dev/null
}

# One backend pod per namespace, because an Ingress can only use Services in its own namespace.
backend() {
  local ns="$1" service port name target
  k create namespace "$ns" --dry-run=client -o yaml | k apply -f - >/dev/null
  k -n "$ns" create configmap hot222-backend --from-file="$LAB/backend/server.py" --from-file="$SERVICES" \
    --dry-run=client -o yaml | k apply -f - >/dev/null
  {
    sed -e "s|PYTHON_IMAGE|$PYTHON_IMAGE|" -e "s|CHECKSUM|$(cat "$LAB/backend/server.py" "$SERVICES" | shasum | cut -c1-12)|" \
      "$LAB/backend/deployment.yaml"
    table | awk -v ns="$ns" '$1 == ns' | while read -r _ service port name target; do
      printf '%s\n' --- "apiVersion: v1" "kind: Service" "metadata: {name: $service}" \
        "spec: {selector: {app: hot222-backend}, ports: [{name: $name, port: $port, targetPort: $target}]}"
    done
  } | k -n "$ns" apply -f - >/dev/null
}

# From inside the cluster, every Service must answer with its own name. This doesn't involve a controller.
check_services() {
  table | k -n oam exec -i deploy/hot222-backend -- python3 -c '
import json, sys, urllib.request
bad = 0
for line in sys.stdin:
    ns, service, port = line.split()[:3]
    got = json.load(urllib.request.urlopen(f"http://{service}.{ns}:{port}/", timeout=10))["service"]
    bad += got != service
    print("ok   " if got == service else "FAIL ", f"{service}.{ns}:{port}", "answers as", got)
sys.exit(bad)'
}

each_ingress_file() {
  local file status=0
  for file in "$LAB"/ingresses/*.yaml; do
    k -n "$(basename "$file" .yaml)" "$@" -f "$file" || status=1
  done
  return $status
}

if [ "${1:-}" = diff ]; then each_ingress_file diff; exit; fi
[ $# -eq 0 ] || { echo "usage: deploy.sh [diff]" >&2; exit 1; }

namespaces="$(table | awk '{print $1}' | sort -u)"
for ns in $namespaces; do backend "$ns"; done
mkdir -p "$CERTS"
chmod 700 "$CERTS"
[ -f "$CERTS/ca.crt" ] || make_ca
certificate oam eoapi-tls api.imagery.hotosm.org
certificate fair-prod fair-prod-eoapi-tls stac.ai.hotosm.org
certificate odm scaleodm-tls processing.drone.hotosm.org
certificate field qfield-ws-livefield-tls live.field.hotosm.org
certificate login-staging login-staging-host-tls staging.login.hotosm.org
certificate knative-serving fair-predict-wildcard-tls '*.predict.ai.hotosm.org'
for part in backend frontend-app frontend-assets frontend-root; do
  certificate login "login-prod-$part-tls" login.hotosm.org
done
certificate login hanko-tls login.hotosm.org
certificate oam-staging uploader-api-staging-tls upload.stage.imagery.hotosm.org
certificate oam-staging oam-s3-staging-tls s3.stage.imagery.hotosm.org
each_ingress_file apply
for ns in $namespaces; do k -n "$ns" rollout status deployment/hot222-backend --timeout=180s; done
check_services
