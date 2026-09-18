#!/usr/bin/env bash
# Shared GitLab CI before_script for the omega shell runner (tag: nix).
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
cd "$ROOT"

clone_dir="${PUSH_CLONE_DIR:-${ROOT}/.push}"

if [ -f "$ROOT/ci/lib/push-clone.sh" ]; then
  CLONE_LIB="$ROOT/ci/lib/push-clone.sh"
elif [ -f "${clone_dir}/ci/lib/push-clone.sh" ]; then
  CLONE_LIB="${clone_dir}/ci/lib/push-clone.sh"
else
  echo "ERROR: SlopKit Push ci/ not found. Expected ${clone_dir}/ci (prefetch failed?)" >&2
  exit 1
fi

# shellcheck source=/dev/null
. "$CLONE_LIB"
ci_dir="$(resolve_push_ci_dir "$ROOT")"
# shellcheck source=/dev/null
. "$ci_dir/nix-ci-cache.sh"
nix_ci_setup
nix_ci_ensure_tools
