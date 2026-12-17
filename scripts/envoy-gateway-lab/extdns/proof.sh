#!/bin/bash
# Proof that external-dns cannot reach real AWS: it has fake credentials, a fake endpoint, and an egress lock.
# This probe pod has the SAME labels as external-dns, so the NetworkPolicy applies to it in the same way.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
mkdir -p "$EV"
out="$EV/00-proof-no-aws.txt"
node_ip="$(k get endpoints kubernetes -o jsonpath='{.subsets[0].addresses[0].ip}')"
k delete pod extdns-probe -n $NS --ignore-not-found >/dev/null
k run extdns-probe -n $NS --image="$PYTHON_IMAGE" --restart=Never \
  --labels=app.kubernetes.io/name=external-dns,extdns-lab=probe -- python -c '
import socket,sys,time
time.sleep(25)   # the network policy controller needs a few seconds to program a new pod; a first probe without this one saw no block
def tcp(h,p):
    try: socket.create_connection((h,p),timeout=4).close(); return "CONNECTED"
    except Exception as e: return "blocked (%s)" % type(e).__name__
def dns(n):
    try: return "RESOLVED " + socket.gethostbyname(n)
    except Exception as e: return "blocked (%s)" % type(e).__name__
node=sys.argv[1]
print("moto 10.43.250.50:5000          ", tcp("10.43.250.50",5000), "(expected CONNECTED)")
print("k8s API %s:16443          " % node, tcp(node,16443), "(expected CONNECTED)")
print("public IP 1.1.1.1:443            ", tcp("1.1.1.1",443), "(expected blocked)")
print("public IP 8.8.8.8:53             ", tcp("8.8.8.8",53), "(expected blocked)")
print("coredns 10.43.0.10:53            ", tcp("10.43.0.10",53), "(expected blocked)")
print("resolve route53.amazonaws.com    ", dns("route53.amazonaws.com"), "(expected blocked)")
' "$node_ip" >/dev/null
k wait -n $NS --for=jsonpath='{.status.phase}'=Succeeded pod/extdns-probe --timeout=120s >/dev/null || true
{
  echo "# Probe pod with external-dns labels, run under NetworkPolicy external-dns-egress-lock ($(date -u +%FT%TZ))"
  k logs -n $NS extdns-probe
  echo; echo "# NetworkPolicy"; k get networkpolicy external-dns-egress-lock -n $NS -o yaml | sed -n '/^spec:/,$p'
} | tee "$out"
# keep a time-stamped copy too, so a later run does not overwrite this proof
cp "$out" "$EV/00-proof-no-aws-$(date -u +%Y%m%dT%H%M%SZ).txt"
k delete pod extdns-probe -n $NS --ignore-not-found >/dev/null
grep -q "1.1.1.1:443 *blocked (" "$out" && grep -q "8.8.8.8:53 *blocked (" "$out" && grep -q "route53.amazonaws.com *blocked (" "$out" \
  && grep -q "moto 10.43.250.50:5000 *CONNECTED" "$out" && grep -q "16443 *CONNECTED" "$out" \
  || die "egress lock does not work as expected, stop"
echo "proof ok"
