#!/usr/bin/env bash
# Unit tests: deploy.nix may only contribute app options, and app.name must be
# an RFC 1123 DNS label that is not a system namespace.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURES="$ROOT/test/fixtures"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_contains() {
  local label="$1" haystack="$2" needle="$3"
  if ! grep -Fq -- "$needle" <<<"$haystack"; then
    echo "FAIL: $label" >&2
    echo "  missing: $needle" >&2
    echo "  output:  $haystack" >&2
    exit 1
  fi
}

assert_eq() {
  local label="$1" got="$2" want="$3"
  if [ "$got" != "$want" ]; then
    fail "$label: got $(printf %q "$got") want $(printf %q "$want")"
  fi
  echo "ok: $label"
}

call_deploy_expr() {
  local fixture="$1"
  printf 'let deployLib = import "%s/lib/normalize-deploy.nix" {}; in (deployLib.callDeploy (/. + "%s")).app.name' \
    "$ROOT" "${fixture#/}"
}

list_deploy_app_expr() {
  local fixture="$1"
  printf 'let deployLib = import "%s/lib/normalize-deploy.nix" {}; in (deployLib.listDeployApp (/. + "%s")).name' \
    "$ROOT" "${fixture#/}"
}

mk_app_eval_expr() {
  local fixture="$1"
  printf 'let push = builtins.getFlake "%s"; eval = push.lib.x86_64-linux.mkAppEval { deployNix = /. + "%s"; }; in eval.config.kubernetes.result' \
    "$ROOT" "${fixture#/}"
}

expect_reject() {
  local label="$1" fixture="$2" expression="$3"
  shift 3
  local output rc
  set +e
  output="$(nix eval --impure --raw --expr "$expression" 2>&1)"
  rc=$?
  set -e
  if [ "$rc" -eq 0 ]; then
    fail "$label: evaluation should have failed"
  fi
  assert_contains "$label names the deploy.nix" "$output" "$fixture"
  local needle
  for needle in "$@"; do
    assert_contains "$label names $needle" "$output" "$needle"
  done
  echo "ok: $label"
}

assert_valid() {
  local label="$1"
  shift
  local got
  got="$(nix eval --impure --raw --expr "$(call_deploy_expr "$1")")"
  assert_eq "$label" "$got" "$2"
}

# Valid shapes: plain attrset and `{ variables, ... }:` function.
assert_valid "plain attrset deploy.nix" "$FIXTURES/static-deploy.nix" "static"
assert_valid "function deploy.nix" "$FIXTURES/good-deploy.nix" "good"
assert_valid "hyphenated app name" "$ROOT/apps/example-static/deploy.nix" "example-static"

got="$(MY_SECRET=from-env nix eval --impure --raw --expr "
  let deployLib = import \"$ROOT/lib/normalize-deploy.nix\" {};
  in (deployLib.callDeploy (/. + \"${FIXTURES#/}/good-deploy.nix\")).app.env.SECRET
")"
assert_eq "function deploy.nix receives variables" "$got" "from-env"

# Top-level module keys.
for key in kubernetes imports modules options config; do
  fixture="$FIXTURES/reject-top-level-$key.nix"
  expect_reject "rejects top-level $key" "$fixture" "$(call_deploy_expr "$fixture")" "$key"
done

# Same rejection through listDeployApp (deploy validation) and mkAppEval (manifest generation).
KUBE_FIXTURE="$FIXTURES/reject-top-level-kubernetes.nix"
expect_reject "listDeployApp rejects top-level kubernetes" "$KUBE_FIXTURE" \
  "$(list_deploy_app_expr "$KUBE_FIXTURE")" "kubernetes"
expect_reject "mkAppEval rejects top-level kubernetes" "$KUBE_FIXTURE" \
  "$(mk_app_eval_expr "$KUBE_FIXTURE")" "kubernetes"

# Bad result shapes.
fixture="$FIXTURES/reject-non-attrset.nix"
expect_reject "rejects non-attrset result" "$fixture" "$(call_deploy_expr "$fixture")" \
  "must evaluate to an attrset"
fixture="$FIXTURES/reject-missing-app.nix"
expect_reject "rejects missing app" "$fixture" "$(call_deploy_expr "$fixture")" \
  "must set the 'app' attribute"
fixture="$FIXTURES/reject-app-mkforce.nix"
expect_reject "rejects merge-wrapped app" "$fixture" "$(call_deploy_expr "$fixture")" \
  "merge-wrapped value" "app must be a plain attrset"

# Bad app.name values.
fixture="$FIXTURES/reject-app-name-missing.nix"
expect_reject "rejects missing app.name" "$fixture" "$(call_deploy_expr "$fixture")" \
  "app.name is required"
fixture="$FIXTURES/reject-app-name-empty.nix"
expect_reject "rejects empty app.name" "$fixture" "$(call_deploy_expr "$fixture")" \
  "app.name ''" "RFC 1123"
fixture="$FIXTURES/reject-app-name-non-string.nix"
expect_reject "rejects non-string app.name" "$fixture" "$(call_deploy_expr "$fixture")" \
  "app.name must be a string" "int"
fixture="$FIXTURES/reject-app-name-mkforce.nix"
expect_reject "rejects merge-wrapped app.name" "$fixture" "$(call_deploy_expr "$fixture")" \
  "app.name must be a plain string" "merge-wrapped value"
fixture="$FIXTURES/reject-app-name-uppercase.nix"
expect_reject "rejects uppercase app.name" "$fixture" "$(call_deploy_expr "$fixture")" \
  "app.name 'Rogue'" "RFC 1123"
fixture="$FIXTURES/reject-app-name-underscore.nix"
expect_reject "rejects underscore app.name" "$fixture" "$(call_deploy_expr "$fixture")" \
  "app.name 'rogue_app'" "RFC 1123"
fixture="$FIXTURES/reject-app-name-leading-hyphen.nix"
expect_reject "rejects leading hyphen app.name" "$fixture" "$(call_deploy_expr "$fixture")" \
  "app.name '-rogue'" "RFC 1123"
fixture="$FIXTURES/reject-app-name-trailing-hyphen.nix"
expect_reject "rejects trailing hyphen app.name" "$fixture" "$(call_deploy_expr "$fixture")" \
  "app.name 'rogue-'" "RFC 1123"
fixture="$FIXTURES/reject-app-name-too-long.nix"
expect_reject "rejects app.name over 63 characters" "$fixture" "$(call_deploy_expr "$fixture")" \
  "exceeds 63 characters"

# Reserved system namespaces.
for reserved in kube-system kube-public kube-node-lease garage default; do
  fixture="$FIXTURES/reject-app-name-reserved-$reserved.nix"
  expect_reject "rejects reserved namespace $reserved" "$fixture" "$(call_deploy_expr "$fixture")" \
    "app.name '$reserved' is a reserved system namespace"
done

# Deploy validation runs before the image or static build step.
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
mkdir -p "$WORKDIR/bin"
REAL_NIX="$(command -v nix)"
cat >"$WORKDIR/bin/nix" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$WORKDIR/nix.log"
exec "$REAL_NIX" "\$@"
EOF
for tool in podman docker rclone kubectl; do
  cat >"$WORKDIR/bin/$tool" <<EOF
#!/usr/bin/env bash
printf '%s %s\n' "$tool" "\$*" >>"$WORKDIR/build.log"
exit 0
EOF
done
chmod +x "$WORKDIR/bin/nix" "$WORKDIR/bin/podman" "$WORKDIR/bin/docker" \
  "$WORKDIR/bin/rclone" "$WORKDIR/bin/kubectl"

set +e
(
  cd "$ROOT"
  # Bypass the deploy branch guard so the check reaches deploy validation.
  PUSH_ALLOW_NON_DEFAULT_BRANCH=1 PATH="$WORKDIR/bin:$PATH" \
    bash ci/deploy.sh "$KUBE_FIXTURE" \
    >"$WORKDIR/deploy.out" 2>"$WORKDIR/deploy.err"
)
rc=$?
set -e
if [ "$rc" -eq 0 ]; then
  fail "deploy.sh should refuse the rejected fixture"
fi
assert_contains "deploy validation reports the evaluation failure" \
  "$(cat "$WORKDIR/deploy.err")" "ERROR: failed to evaluate"
assert_contains "deploy validation names the key" "$(cat "$WORKDIR/deploy.err")" "kubernetes"
if [ -s "$WORKDIR/build.log" ]; then
  fail "build tools ran before deploy validation: $(cat "$WORKDIR/build.log")"
fi
if [ ! -s "$WORKDIR/nix.log" ]; then
  fail "expected deploy validation to run nix eval"
fi
if grep -qE '(^| )build( |$)' "$WORKDIR/nix.log"; then
  fail "nix build ran before deploy validation: $(cat "$WORKDIR/nix.log")"
fi
if grep -Fq -- '--- Building static site:' "$WORKDIR/deploy.out"; then
  fail "static build ran before deploy validation"
fi
echo "ok: deploy validation exits before build steps"

echo "All deploy.nix schema tests passed."
