#!/bin/bash
# Step 1: Gateway support off (HOT today), then on with only config.enableGatewayAPI; CRDs missing at start (source only).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
evstart 01-gateway-api-config.txt

say "1a: Gateway with the issuer annotation, cert-manager without Gateway support"
gw_set "${BASE[@]}"; gw_apply
cap "helm values" helmx -n $CM get values cert-manager
cap "controller args" k -n $CM get deploy cert-manager -o jsonpath='{.spec.template.spec.containers[0].args}'
expect "ConfigMap cert-manager (the config block) exists" "$(k -n $CM get cm cert-manager -o name 2>/dev/null || echo none)" none
sleep 40
expect "Certificates in $NSG with Gateway support off (40 s after the Gateway)" "$(k -n $NSG get certificate -o name | wc -l | tr -d ' ')" 0
cap "Certificates" k get certificate -A
cap "events in $NSG" k -n $NSG get events
cap "controller log mentions of gateway" bash -c "$LAB/lab.sh k -n $CM logs deploy/cert-manager | grep -i gateway || echo '(no line mentions gateway)'"

say "1b: turn it on with only config.enableGatewayAPI=true"
t0=$SECONDS
cm_helm --set config.enableGatewayAPI=true >/dev/null
note "helm upgrade took $((SECONDS - t0)) s (it restarts the controller pod, because the config is mounted as a flag)"
cap "helm values after" helmx -n $CM get values cert-manager
cap "controller args after" k -n $CM get deploy cert-manager -o jsonpath='{.spec.template.spec.containers[0].args}'
cfg="$(k -n $CM get cm cert-manager -o jsonpath='{.data.config\.yaml}')"
cap "ConfigMap config.yaml" echo "$cfg"
expect "what the chart wrote into config.yaml" "$(tr '\n' '|' <<<"$cfg")" "apiVersion: controller.config.cert-manager.io/v1alpha1|enableGatewayAPI: true|kind: ControllerConfiguration|"
cap "controller log mentions of gateway" bash -c "$LAB/lab.sh k -n $CM logs deploy/cert-manager | grep -i gateway || echo '(no line mentions gateway)'"
t="$(waitfor "both certificates Ready" 90 bash -c "$LAB/lab.sh k -n $NSG get certificate normal-tls wild-tls -o jsonpath='{.items[*].status.conditions[?(@.type==\"Ready\")].status}' | grep -qx 'True True'")" || true
note "Certificates Ready $t s after helm returned"
expect "Certificates in $NSG after turning it on" "$(k -n $NSG get certificate -o name | sort | tr '\n' ' ')" "certificate.cert-manager.io/normal-tls certificate.cert-manager.io/wild-tls "
cap "Certificates" k -n $NSG get certificate -o wide
cap "events in $NSG" k -n $NSG get events

say "1c: Gateway API CRDs missing at start: source only (the lab's CRDs stay)"
SRC=https://raw.githubusercontent.com/cert-manager/cert-manager/v1.17.1/pkg/controller/context.go
code="$(curl -sf "$SRC" | sed -n '/Check if the Gateway API feature gate was enabled/,/gatewayAvailable = true/p')"
cap "cert-manager v1.17.1 pkg/controller/context.go (read from GitHub, not run)" echo "$code"
expect "source says missing CRDs make the controller crashloop" "$(grep -c 'crashloopbackoff' <<<"$code")" 1
note "NOT MEASURED: no second cluster (about 1.3 GB free in the VM), and the lab's Gateway API CRDs must stay. Read in source only."
endstep
