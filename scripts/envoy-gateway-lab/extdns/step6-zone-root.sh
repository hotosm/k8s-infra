#!/bin/bash
# Step 6: a host that is the root of its own zone (login.hotosm.org has its own zone, like HOT's). The parent zone hotosm.org exists
# in moto, but is not in domainFilters (as in HOT's values).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
say "6a: login.hotosm.org (zone root) and dev.login.hotosm.org (inside the zone), parent zone NOT in domainFilters"
pause_edns; for h in login.hotosm.org dev.login.hotosm.org; do wipe_host $h login.hotosm.org; wipe_host $h hotosm.org; done
ing $NS root login.hotosm.org $ELB_NGINX; ing $NS dev dev.login.hotosm.org $ELB_NGINX
mark; t0=$(date -u +%FT%TZ); resume_edns; sleep 40
snap 06a-root-parent-not-filtered "root + dev ingresses; domainFilters as in HOT (hotosm.org not included)"; summarise 06a-root-parent-not-filtered "$t0" >/dev/null
say "6b: wipe the records, then add hotosm.org to domainFilters (everything else as before), so the root host starts fresh"
pause_edns; for h in login.hotosm.org dev.login.hotosm.org; do wipe_host $h login.hotosm.org; wipe_host $h hotosm.org; done
cat > "$LAB/.work/extdns-6b.yaml" <<'YAML'
domainFilters: [k8s-prod.hotosm.org, imagery.hotosm.org, login.hotosm.org, field.hotosm.org, drone.hotosm.org, sandbox.hotosm.org, export.hotosm.org, ai.hotosm.org, website.hotosm.org, hotosm.org]
YAML
install_edns -f "$LAB/.work/extdns-6b.yaml" >/dev/null
mark; t0=$(date -u +%FT%TZ); sleep 40
snap 06b-parent-filtered "domainFilters now include hotosm.org"; summarise 06b-parent-filtered "$t0" >/dev/null
say "6c: back to HOT's filters; remove the test Ingresses and records"
install_edns >/dev/null
k delete ingress root dev -n $NS >/dev/null
for h in login.hotosm.org dev.login.hotosm.org; do wipe_host $h login.hotosm.org; wipe_host $h hotosm.org; done
