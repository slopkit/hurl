#!/usr/bin/env bash
# Unit tests: a non-preview deploy refuses to run off the default branch before
# it evaluates the app or calls any tool; previews, the default branch and the
# local opt-in still deploy.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
mkdir -p "$WORKDIR/bin" "$WORKDIR/logs"

cat >"$WORKDIR/bin/nix" <<EOF
#!/usr/bin/env bash
echo "nix \$*" >>"$WORKDIR/logs/nix"
if [ "\$1" = eval ]; then
  printf '%s\n' '{"name":"static","type":"static","components":{},"dockerfile":"Dockerfile","staticPaths":[],"staticRoot":"","buildCommand":"","buildPackages":["bun"],"env":{},"corsEnable":false,"staticUpload":false}'
  exit 0
fi
if [ "\$1" = build ]; then
  out=""
  prev=""
  for arg in "\$@"; do
    if [ "\$prev" = -o ]; then out="\$arg"; fi
    prev="\$arg"
  done
  [ -n "\$out" ] || exit 1
  printf '{"kind":"List","items":[{"apiVersion":"v1","kind":"ConfigMap","metadata":{"name":"probe","namespace":"static"}}]}' >"\$out"
fi
exit 0
EOF

for tool in podman kubectl ssh; do
  cat >"$WORKDIR/bin/$tool" <<EOF
#!/usr/bin/env bash
echo "$tool \$*" >>"$WORKDIR/logs/$tool"
exit 0
EOF
done
cat >"$WORKDIR/bin/curl" <<EOF
#!/usr/bin/env bash
echo "curl \$*" >>"$WORKDIR/logs/curl"
out=""
write_code=0
while [ \$# -gt 0 ]; do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    -w) write_code=1; shift 2 ;;
    *) shift ;;
  esac
done
printf '%s' '{"kubeconfig":"apiVersion: v1\\nkind: Config\\n"}' >"\$out"
[ "\$write_code" = 1 ] && printf '200'
exit 0
EOF
chmod +x "$WORKDIR/bin/"*
printf 'apiVersion: v1\nkind: Config\n' >"$WORKDIR/scoped.kubeconfig"

LOG_FILES=("$WORKDIR/logs/nix" "$WORKDIR/logs/podman" "$WORKDIR/logs/kubectl" "$WORKDIR/logs/ssh" "$WORKDIR/logs/curl")

reset_logs() {
  local f
  for f in "${LOG_FILES[@]}"; do
    : >"$f"
  done
}

assert_no_tool_calls() {
  local label="$1" f
  for f in "${LOG_FILES[@]}"; do
    if [ -s "$f" ]; then
      fail "$label: $(basename "$f") ran: $(tr '\n' ';' <"$f")"
    fi
  done
}

assert_has_tool_call() {
  local label="$1" tool="$2" pattern="$3"
  if ! grep -Fq -- "$pattern" "$WORKDIR/logs/$tool"; then
    fail "$label: expected $tool call matching '$pattern'"
  fi
}

run_deploy() {
  reset_logs
  local status
  set +e
  env -u CI_COMMIT_BRANCH -u CI_DEFAULT_BRANCH -u CI_ENVIRONMENT_NAME \
    -u CI_ENVIRONMENT_SLUG -u CI_COMMIT_REF_SLUG \
    -u PUSH_PREVIEW -u PUSH_ALLOW_NON_DEFAULT_BRANCH \
    -u KUBECONFIG -u VM_HOST -u DEPLOY_HOST -u PUSH_CLONE_DIR \
    -u CI_REGISTRY -u CI_REGISTRY_PASSWORD -u CI_REGISTRY_USER \
    -u PUSH_DEPLOY_KUBECONFIG -u PUSH_DEPLOY_KUBECONFIG_STATIC \
    -u PUSH_PROVISION_URL -u PUSH_PROVISION_TOKEN -u PUSH_PROVISION_TOKEN_STATIC \
    PATH="$WORKDIR/bin:$PATH" PUSH_FLAKE="$ROOT" CI_PROJECT_DIR="$WORKDIR" \
    PUSH_PRUNE=off "$@" bash "$ROOT/ci/deploy.sh" test/fixtures/static-deploy.nix \
    >"$WORKDIR/out" 2>"$WORKDIR/err"
  status=$?
  set -e
  LAST_STATUS="$status"
}

expect_refusal() {
  local label="$1"
  shift
  run_deploy "$@"
  if [ "$LAST_STATUS" -eq 0 ]; then
    fail "$label: expected a refusal, script succeeded"
  fi
  assert_no_tool_calls "$label"
}

expect_success() {
  local label="$1"
  shift
  run_deploy "$@"
  if [ "$LAST_STATUS" -ne 0 ]; then
    fail "$label: deploy failed: $(tr '\n' ';' <"$WORKDIR/err")"
  fi
}

# Off the default branch: refused before app evaluation or any tool call.
expect_refusal "off-branch refusal" CI_COMMIT_BRANCH=feature-x CI_DEFAULT_BRANCH=main
grep -Fq "feature-x" "$WORKDIR/err" || fail "off-branch message should name the seen branch"
grep -Fq "main" "$WORKDIR/err" || fail "off-branch message should name the default branch"
grep -Fq "CI_COMMIT_BRANCH" "$WORKDIR/err" || fail "off-branch message should name CI_COMMIT_BRANCH"
grep -Fq "CI_DEFAULT_BRANCH" "$WORKDIR/err" || fail "off-branch message should name CI_DEFAULT_BRANCH"
grep -Fq "PUSH_ALLOW_NON_DEFAULT_BRANCH" "$WORKDIR/err" || fail "off-branch message should mention the local opt-in"
echo "ok: off-branch deploy is refused before any tool runs"

# Empty branch variable: refused and named.
expect_refusal "empty CI_COMMIT_BRANCH refusal" CI_COMMIT_BRANCH= CI_DEFAULT_BRANCH=main
grep -Fq "CI_COMMIT_BRANCH is unset or empty" "$WORKDIR/err" \
  || fail "empty branch message should name CI_COMMIT_BRANCH"
grep -Fq "<unset>" "$WORKDIR/err" || fail "empty branch message should mark the branch value unset"
grep -Fq "main" "$WORKDIR/err" || fail "empty branch message should name the default branch"
echo "ok: empty CI_COMMIT_BRANCH is refused and named"

# Missing default branch: refused and named.
expect_refusal "unset CI_DEFAULT_BRANCH refusal" CI_COMMIT_BRANCH=feature-x
grep -Fq "CI_DEFAULT_BRANCH is unset or empty" "$WORKDIR/err" \
  || fail "missing default message should name CI_DEFAULT_BRANCH"
grep -Fq "feature-x" "$WORKDIR/err" || fail "missing default message should name the seen branch"
grep -Fq "<unset>" "$WORKDIR/err" || fail "missing default message should mark the default unset"
echo "ok: unset CI_DEFAULT_BRANCH is refused and named"

# Preview keeps working on a feature branch.
expect_success "preview deploy on feature branch" \
  PUSH_PREVIEW=1 CI_COMMIT_BRANCH=feature-x CI_DEFAULT_BRANCH=main CI_COMMIT_REF_SLUG=feature-x \
  PUSH_PROVISION_URL=http://provisioner.test PUSH_PROVISION_TOKEN=token-123456789
grep -Fq "preview app: static-rev-feature-x" "$WORKDIR/out" \
  || fail "preview deploy should use the preview app name"
assert_has_tool_call "preview deploy" nix "nix eval"
echo "ok: preview deploy is allowed off the default branch"

# A review/* environment counts as preview even without PUSH_PREVIEW.
expect_success "review environment preview deploy on feature branch" \
  CI_ENVIRONMENT_NAME=review/feature CI_COMMIT_BRANCH=feature-x CI_DEFAULT_BRANCH=main \
  PUSH_PROVISION_URL=http://provisioner.test PUSH_PROVISION_TOKEN=token-123456789
assert_has_tool_call "review environment preview deploy" nix "nix eval"
echo "ok: review/* environment preview is allowed off the default branch"

# Default branch deploys as before.
expect_success "default branch deploy" \
  CI_COMMIT_BRANCH=main CI_DEFAULT_BRANCH=main PUSH_DEPLOY_KUBECONFIG="$WORKDIR/scoped.kubeconfig"
grep -Fq "=== Deploying static (static) ===" "$WORKDIR/out" \
  || fail "default branch deploy should deploy the app"
assert_has_tool_call "default branch deploy" nix "nix eval"
echo "ok: default branch deploy runs"

# Documented local opt-in allows a feature checkout.
expect_success "opt-in local deploy" \
  PUSH_ALLOW_NON_DEFAULT_BRANCH=1 CI_COMMIT_BRANCH=feature-x CI_DEFAULT_BRANCH=main \
  PUSH_DEPLOY_KUBECONFIG="$WORKDIR/scoped.kubeconfig"
grep -Fq "=== Deploying static (static) ===" "$WORKDIR/out" \
  || fail "opt-in deploy should deploy the app"
assert_has_tool_call "opt-in local deploy" nix "nix eval"
echo "ok: PUSH_ALLOW_NON_DEFAULT_BRANCH=1 allows a local off-branch deploy"

echo "All deploy branch guard tests passed."
