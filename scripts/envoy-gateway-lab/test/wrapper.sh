#!/bin/bash
# Checks that lab.sh refuses every cluster except the lab's.
# Runs a copy of lab.sh with stand-in kubectl, helm and docker, so nothing here can reach a cluster.
# Usage: test/wrapper.sh [LAB_SH]   (another lab.sh, to check that a broken one fails)
set -u
LAB="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="${1:-$LAB/lab.sh}"
GOOD=https://127.0.0.1:16443
mkdir -p "$LAB/.work"
TMP="$(mktemp -d "$LAB/.work/wrapper-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/bin" "$TMP/.work"
cp "$SCRIPT" "$TMP/lab.sh"
cp "$LAB/versions.env" "$TMP/"

# The stand-ins print REACHED for any call that would have gone to a cluster.
cat > "$TMP/bin/kubectl" <<STUB
#!/bin/bash
case " \$* " in
  *" config view "*) exec "$(command -v kubectl)" "\$@" ;;
  *) echo "REACHED kubectl \$*" ;;
esac
STUB
cat > "$TMP/bin/helm" <<'STUB'
#!/bin/bash
echo "REACHED helm $* apiserver=${HELM_KUBEAPISERVER:-unset} context=${HELM_KUBECONTEXT:-unset}"
STUB
# k3s.yaml comes from $TMP/k3s.N on the Nth read, and from the last file after that.
cat > "$TMP/bin/docker" <<STUB
#!/bin/bash
case " \$* " in
  *" container inspect "*) exit 1 ;;
  *" exec "*)
    n=\$((\$(cat "$TMP/reads") + 1)); echo \$n > "$TMP/reads"
    [ -f "$TMP/k3s.\$n" ] || n=\$(ls "$TMP" | grep -c '^k3s[.]')
    cat "$TMP/k3s.\$n" ;;
esac
STUB
chmod +x "$TMP/bin/"*

# kubeconfig SERVER...: write a kubeconfig with one cluster per server, using the first
kubeconfig() {
  local n=0 server
  {
    echo 'apiVersion: v1'; echo 'kind: Config'; echo 'current-context: c0'; echo 'clusters:'
    for server in "$@"; do echo "- {name: k$n, cluster: {server: '$server'}}"; n=$((n + 1)); done
    echo 'contexts:'; echo '- {name: c0, context: {cluster: k0, user: ""}}'
  } > "$TMP/.work/kubeconfig"
}

failed=0
# check refused|allowed DESCRIPTION LAB_SH_ARGS...
check() {
  local want="$1" what="$2" out rc got=unclear
  shift 2
  out="$(PATH="$TMP/bin:$PATH" /bin/bash "$TMP/lab.sh" "$@" 2>&1)"; rc=$?
  case "$out" in
    *REACHED*" --kubeconfig $TMP/.work/kubeconfig "*) [ $rc -eq 0 ] && got=allowed ;;
    *REACHED*) got="a call without the lab kubeconfig" ;;
    *refusing*) [ $rc -ne 0 ] && got=refused ;;
  esac
  if [ "$got" = "$want" ]; then echo "ok    $want: $what"
  else echo "FAIL  wanted $want, got $got: $what"; echo "      $out"; failed=1; fi
}

kubeconfig "$GOOD"
check allowed "kubectl, lab server" k get nodes
check allowed "helm, lab server" helm list
check allowed "kubectl apply --server-side" k apply --server-side -f x
check allowed "-s belongs to the command after --" k exec pod -- curl -s --server x
check refused "kubectl --server" k --server https://192.0.2.1:6443 get nodes
check refused "kubectl --server=" k get nodes --server=https://192.0.2.1:6443
check refused "kubectl -s" k get nodes -s https://192.0.2.1:6443
check refused "kubectl --kubeconfig" k get nodes --kubeconfig /dev/null
check refused "kubectl --cluster" k --cluster other get nodes
check refused "kubectl --cluster=" k get nodes --cluster=other
check refused "kubectl grouped -As" k get nodes -As https://192.0.2.1:6443
check refused "kubectl grouped -fs" k apply -fs https://192.0.2.1:6443
check refused "kubectl -- as a flag value" k get nodes -n -- --server https://192.0.2.1:6443
check refused "helm -- as a flag value" helm list -n -- --kube-apiserver https://192.0.2.1:6443
check refused "kubectl --context" k --context other get nodes
check refused "helm --kube-apiserver" helm list --kube-apiserver https://192.0.2.1:6443
check refused "helm --kube-context" helm list --kube-context=other
check refused "helm --kubeconfig" helm list --kubeconfig=/dev/null

out="$(HELM_KUBEAPISERVER=https://192.0.2.1 HELM_KUBECONTEXT=other PATH="$TMP/bin:$PATH" /bin/bash "$TMP/lab.sh" helm list 2>&1)"
case "$out" in
  *"apiserver=unset context=unset"*) echo "ok    helm ignores HELM_KUBE* variables" ;;
  *) echo "FAIL  HELM_KUBE* variables reach helm: $out"; failed=1 ;;
esac

for server in https://192.0.2.1:6443 https://127.0.0.1:6443 https://127.0.0.1:164430 http://127.0.0.1:16443 https://127.0.0.1:16443.example.org; do
  kubeconfig "$server"
  check refused "kubectl, server $server" k get nodes
  check refused "helm, server $server" helm list
done
kubeconfig "$GOOD" https://192.0.2.1:6443
check refused "a second cluster in the kubeconfig" k get nodes
rm "$TMP/.work/kubeconfig"
check refused "missing kubeconfig" k get nodes

# up: run lab.sh up with the k3s.N files in place and a short time limit
up() {
  echo 0 > "$TMP/reads"
  out="$(LAB_WAIT=4 PATH="$TMP/bin:$PATH" /bin/bash "$TMP/lab.sh" up 2>&1)"; rc=$?
}
kubeconfig "$GOOD"; mv "$TMP/.work/kubeconfig" "$TMP/full"
head -c 60 "$TMP/full" > "$TMP/k3s.1"; cp "$TMP/full" "$TMP/k3s.2"
up
if [ $rc -eq 0 ] && [ "$(cat "$TMP/reads")" -eq 2 ]; then echo "ok    up reads a half-written k3s.yaml again"
else echo "FAIL  up with a half-written k3s.yaml: exit $rc after $(cat "$TMP/reads") read(s): $out"; failed=1; fi
rm "$TMP/k3s.2"
up
case "$rc $out" in
  0*) echo "FAIL  up succeeded without a usable k3s.yaml"; failed=1 ;;
  *"timed out"*refusing*) echo "ok    up gives the reason when it fails" ;;
  *) echo "FAIL  up failed (exit $rc) without the reason: '$out'"; failed=1 ;;
esac

exit $failed
