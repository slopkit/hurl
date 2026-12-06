#!/usr/bin/env bash
# Unit tests for static site builds: build command and staticRoot upload set.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=ci/static-build.sh
. "$ROOT/ci/static-build.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_eq() {
  local label="$1" got="$2" want="$3"
  if [ "$got" != "$want" ]; then
    fail "$label: got $(printf %q "$got") want $(printf %q "$want")"
  fi
  echo "ok: $label"
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

APP_DIR="$WORKDIR/app"
mkdir -p "$APP_DIR"
STATIC_ROOT=""
STATIC_PATHS_JSON='["index.html"]'
BUILD_PACKAGES_JSON='[]'
BUILD_COMMAND='mkdir -p dist/.well-known/cram/channels && echo hi > dist/index.html && echo u > dist/.well-known/cram/channels/stable'

static_build_run
[ -f "$APP_DIR/dist/index.html" ] || fail "build command ran in APP_DIR"
echo "ok: build command runs in APP_DIR"

static_build_upload_set
assert_eq "staticPaths kept without staticRoot" "$STATIC_PATHS_JSON" '["index.html"]'
assert_eq "upload dir is APP_DIR without staticRoot" "$STATIC_UPLOAD_DIR" "$APP_DIR"

STATIC_ROOT="dist/"
static_build_upload_set
assert_eq "staticRoot uploads its whole tree, dotfiles included" \
  "$STATIC_PATHS_JSON" '[".well-known/cram/channels/stable","index.html"]'
assert_eq "upload dir is the staticRoot" "$STATIC_UPLOAD_DIR" "$APP_DIR/dist"

STATIC_ROOT="missing"
if static_build_upload_set 2>/dev/null; then
  fail "missing staticRoot should fail"
fi
echo "ok: missing staticRoot fails"

BUILD_COMMAND='false'
if static_build_run 2>/dev/null; then
  fail "failing build command should fail"
fi
echo "ok: failing build fails the deploy"
