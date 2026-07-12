#!/usr/bin/env bash
# Shared GitLab CI before_script for the omega shell runner (tag: nix).
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
cd "$ROOT"

if [ -f "$ROOT/ci/lib/deployer-clone.sh" ]; then
  CLONE_LIB="$ROOT/ci/lib/deployer-clone.sh"
elif [ -f "${DEPLOYER_CLONE_DIR:-$ROOT/.deployer}/ci/lib/deployer-clone.sh" ]; then
  CLONE_LIB="${DEPLOYER_CLONE_DIR:-$ROOT/.deployer}/ci/lib/deployer-clone.sh"
else
  project="${DEPLOYER_PROJECT_PATH:-dev-agency/deployer}"
  ref="${DEPLOYER_REF:-main}"
  raw="${DEPLOYER_RAW_URL:-https://gitlab-ci-token:${CI_JOB_TOKEN}@${CI_SERVER_HOST}/${project}/-/raw/${ref}}"
  tmp="$(mktemp)"
  curl -fsSL "${raw}/ci/lib/deployer-clone.sh" -o "$tmp"
  CLONE_LIB="$tmp"
fi

# shellcheck source=/dev/null
. "$CLONE_LIB"
ci_dir="$(resolve_deployer_ci_dir "$ROOT")"
# shellcheck source=/dev/null
. "$ci_dir/nix-ci-cache.sh"
nix_ci_setup
nix_ci_ensure_tools
