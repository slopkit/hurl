#!/usr/bin/env bash
# Unit tests: scoped credential resolution fails closed and never falls back to
# a host, user, in-cluster or SSH admin kubeconfig.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=ci/lib/deploy-credentials.sh
. "$ROOT/ci/lib/deploy-credentials.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
mkdir -p "$WORKDIR/home/.kube" "$WORKDIR/bin"
printf 'clusters: [{cluster: {server: https://admin.example}}]\n' >"$WORKDIR/home/.kube/config"
chmod 600 "$WORKDIR/home/.kube/config"
printf 'apiVersion: v1\nkind: Config\n' >"$WORKDIR/scoped.yaml"
chmod 600 "$WORKDIR/scoped.yaml"

# An admin kubeconfig in the user's home or ambient KUBECONFIG must not be used.
: >"$WORKDIR/log.env"
if env -u PUSH_DEPLOY_KUBECONFIG -u PUSH_DEPLOY_KUBECONFIG_EXAMPLE \
  HOME="$WORKDIR/home" KUBECONFIG="$WORKDIR/home/.kube/config" \
  bash -c '
    . "'"$ROOT"'/ci/lib/deploy-credentials.sh"
    push_resolve_deploy_kubeconfig example production example
  ' >"$WORKDIR/out" 2>"$WORKDIR/err"; then
  fail "resolution must fail without a scoped credential"
fi
grep -q 'PUSH_DEPLOY_KUBECONFIG_EXAMPLE' "$WORKDIR/err" \
  || fail "error should name the missing credential variable: $(cat "$WORKDIR/err")"
grep -q 'docs/guide.md#deploy-credentials-and-provisioning' "$WORKDIR/err" \
  || fail "error should point at the provisioning docs: $(cat "$WORKDIR/err")"
echo "ok: missing scoped credential fails even with a readable admin kubeconfig"

got="$(env -u KUBECONFIG PUSH_DEPLOY_KUBECONFIG="$WORKDIR/scoped.yaml" \
  HOME="$WORKDIR/home" bash -c '
    . "'"$ROOT"'/ci/lib/deploy-credentials.sh"
    push_resolve_deploy_kubeconfig example production example
  ')"
[ "$got" = "$WORKDIR/scoped.yaml" ] || fail "generic scoped variable should be used, got '$got'"
echo "ok: PUSH_DEPLOY_KUBECONFIG is used"

cp "$WORKDIR/scoped.yaml" "$WORKDIR/example.yaml"
got="$(env -u KUBECONFIG PUSH_DEPLOY_KUBECONFIG="$WORKDIR/scoped.yaml" \
  PUSH_DEPLOY_KUBECONFIG_EXAMPLE="$WORKDIR/example.yaml" \
  HOME="$WORKDIR/home" bash -c '
    . "'"$ROOT"'/ci/lib/deploy-credentials.sh"
    push_resolve_deploy_kubeconfig example production example
  ')"
[ "$got" = "$WORKDIR/example.yaml" ] || fail "per-app variable should win, got '$got'"
echo "ok: PUSH_DEPLOY_KUBECONFIG_<APP> wins over the generic variable"

# Preview credentials come from the provisioner and never from local files.
cat >"$WORKDIR/bin/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$WORKDIR/curl.log"
out=""
write_code=0
while [ \$# -gt 0 ]; do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    -w) write_code=1; shift 2 ;;
    *) shift ;;
  esac
done
printf '%s' '{"kubeconfig":"apiVersion: v1\nkind: Config\n"}' >"\$out"
if [ "\$write_code" = 1 ]; then printf '200'; fi
EOF
chmod +x "$WORKDIR/bin/curl"
export PATH="$WORKDIR/bin:$PATH"
: >"$WORKDIR/curl.log"

out="$(PUSH_PROVISION_URL=http://provisioner.test PUSH_PROVISION_TOKEN_EXAMPLE=token-123456789 \
  bash -c '
    . "'"$ROOT"'/ci/lib/deploy-credentials.sh"
    push_resolve_deploy_kubeconfig example-rev-feature preview example "'"$WORKDIR"'/preview.yaml"
  ')"
[ "$out" = "$WORKDIR/preview.yaml" ] || fail "preview credential should be written to the requested file"
grep -q 'apiVersion: v1' "$WORKDIR/preview.yaml" || fail "preview kubeconfig was not written"
grep -q 'Authorization: Bearer token-123456789' "$WORKDIR/curl.log" || fail "token was not sent"
grep -q '/v1/preview/ensure' "$WORKDIR/curl.log" || fail "preview ensure endpoint was not called"
grep -Eq '"preview":[[:space:]]*"example-rev-feature"' "$WORKDIR/curl.log" || fail "preview name was not sent"
echo "ok: preview credential is requested from the provisioner"

if env -u PUSH_PROVISION_TOKEN -u PUSH_PROVISION_TOKEN_EXAMPLE \
  PUSH_PROVISION_URL=http://provisioner.test \
  bash -c '
    . "'"$ROOT"'/ci/lib/deploy-credentials.sh"
    push_resolve_deploy_kubeconfig example-rev-feature preview example "'"$WORKDIR"'/p2.yaml"
  ' 2>"$WORKDIR/err"; then
  fail "preview without a provisioning token must fail"
fi
grep -q 'PUSH_PROVISION_TOKEN_EXAMPLE' "$WORKDIR/err" || fail "error should name the missing token variable"
echo "ok: missing provisioning token fails closed"

# In Pile the project's own account for previews takes the provisioner's place.
cat >"$WORKDIR/bin/kubectl" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$WORKDIR/kubectl.log"
[[ "\$*" != *" get namespace "* ]] || [ -e "$WORKDIR/preview-exists" ]
EOF
chmod +x "$WORKDIR/bin/kubectl"
own_preview() {
  : >"$WORKDIR/kubectl.log"
  : >"$WORKDIR/curl.log"
  env -u PUSH_PROVISION_URL PUSH_PREVIEW_KUBECONFIG="$WORKDIR/scoped.yaml" bash -c '
    . "$0/ci/lib/deploy-credentials.sh"
    "$@"
  ' "$ROOT" "$@"
}
rc=0
own_preview push_fetch_preview_kubeconfig example example-rev-x credential "$WORKDIR/own.yaml" || rc=$?
[ "$rc" = 3 ] || fail "a missing preview should give 3, got $rc"
own_preview push_resolve_deploy_kubeconfig example-rev-x preview example "$WORKDIR/own.yaml" >/dev/null
grep -q 'create namespace example-rev-x' "$WORKDIR/kubectl.log" || fail "the preview's namespace should be created"
[ "$(cat "$WORKDIR/scoped.yaml")" = "$(cat "$WORKDIR/own.yaml")" ] || fail "the preview should use the project's account"
own_preview push_remove_preview example example-rev-x
grep -q 'delete namespace example-rev-x' "$WORKDIR/kubectl.log" || fail "the preview's namespace should be removed"
[ ! -s "$WORKDIR/curl.log" ] || fail "no provisioner should be asked"
echo "ok: PUSH_PREVIEW_KUBECONFIG works without a provisioner"

echo "All deploy-credentials tests passed."
