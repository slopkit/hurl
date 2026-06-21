#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ARGS_FILE="$REPO_ROOT/test/state/e2e-args"

cd "$REPO_ROOT"
export DEPLOYER_E2E_ZELLIJ=1

args=""
if [ -f "$ARGS_FILE" ]; then
  # shellcheck disable=SC2162
  read -r args < "$ARGS_FILE"
fi

exec nix develop -c bash --norc --noprofile -c "./test/e2e.sh --internal ${args}"
