#!/usr/bin/env bash
# Unit tests for validate-deploy-env.sh: app.staticUpload and app.cors rules.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=ci/validate-deploy-env.sh
. "$ROOT/ci/validate-deploy-env.sh"

resolve_push_flake_path() { echo "$ROOT"; }
REPO_ROOT="$ROOT"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

# Writes $WORKDIR/<name>.nix with the given app body.
deploy_nix() {
  local name="$1" body="$2"
  printf '{ app = { name = "%s"; %s }; }\n' "$name" "$body" >"$WORKDIR/$name.nix"
  echo "$WORKDIR/$name.nix"
}

expect_ok() {
  local label="$1" file="$2"
  if ! (DEPLOY_NIX="$file" validate_deploy_env >/dev/null); then
    fail "$label"
  fi
  echo "ok: $label"
}

expect_error() {
  local label="$1" file="$2" message="$3" out
  if out="$(DEPLOY_NIX="$file" validate_deploy_env 2>&1)"; then
    fail "$label: validation passed"
  fi
  grep -Fq "$message" <<<"$out" || fail "$label: missing '$message' in: $out"
  echo "ok: $label"
}

f="$(deploy_nix repo 'type = "static"; staticUpload = false; cors.enable = true;')"
expect_ok "static without upload, with cors" "$f"
got="$(DEPLOY_NIX="$f" validate_deploy_env >/dev/null && echo "$STATIC_UPLOAD")"
[ "$got" = "false" ] || fail "STATIC_UPLOAD exported as false (got $got)"
echo "ok: STATIC_UPLOAD exported"

expect_ok "static upload defaults on" "$(deploy_nix site 'type = "static"; staticPaths = [ "index.html" ];')"

expect_error "staticUpload=false with staticPaths" \
  "$(deploy_nix both 'type = "static"; staticUpload = false; staticPaths = [ "index.html" ];')" \
  "app.staticUpload = false uploads nothing"
expect_error "staticUpload=false with a build command" \
  "$(deploy_nix built 'type = "static"; staticUpload = false; build.command = "true";')" \
  "app.staticUpload = false uploads nothing"
expect_error "staticUpload=false on dockerfile" \
  "$(deploy_nix web 'type = "dockerfile"; staticUpload = false;')" \
  'app.staticUpload needs type = "static"'
expect_error "cors on dockerfile" \
  "$(deploy_nix api 'type = "dockerfile"; cors.enable = true;')" \
  'app.cors.enable needs type = "static"'
