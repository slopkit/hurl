#!/usr/bin/env bash
# Shared GitLab CI before_script for the omega shell runner (tag: nix).
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
cd "$ROOT"

if [ -f "$ROOT/ci/lib/push-clone.sh" ]; then
  CLONE_LIB="$ROOT/ci/lib/push-clone.sh"
elif [ -f "${PUSH_CLONE_DIR:-$ROOT/.push}/ci/lib/push-clone.sh" ]; then
  CLONE_LIB="${PUSH_CLONE_DIR:-$ROOT/.push}/ci/lib/push-clone.sh"
else
  project="${PUSH_PROJECT_PATH:-dev-agency/push}"
  ref="${PUSH_REF:-main}"
  raw="${PUSH_RAW_URL:-https://gitlab-ci-token:${CI_JOB_TOKEN}@${CI_SERVER_HOST}/${project}/-/raw/${ref}}"
  tmp="$(mktemp)"
  curl -fsSL "${raw}/ci/lib/push-clone.sh" -o "$tmp"
  CLONE_LIB="$tmp"
fi

# shellcheck source=/dev/null
. "$CLONE_LIB"
ci_dir="$(resolve_push_ci_dir "$ROOT")"
# shellcheck source=/dev/null
. "$ci_dir/nix-ci-cache.sh"
nix_ci_setup
nix_ci_ensure_tools
