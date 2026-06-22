#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ARGS_FILE="$REPO_ROOT/test/state/e2e-args"
ENV_FILE="$REPO_ROOT/test/state/e2e-env.sh"

cd "$REPO_ROOT"
export DEPLOYER_E2E_ZELLIJ=1

printf '\033]0;deployer e2e\033\\'
echo "==> deployer e2e (top pane)"
echo "    repo: $REPO_ROOT"
echo ""

args=""
if [ -f "$ARGS_FILE" ]; then
  args="$(tr -d '\n' <"$ARGS_FILE")"
fi

if [ -f "$ENV_FILE" ]; then
  set -a
  # shellcheck source=test/state/e2e-env.sh
  source "$ENV_FILE"
  set +a
fi

if command -v gitlab-ci-local >/dev/null && command -v podman >/dev/null && command -v nix >/dev/null; then
  exec ./test/e2e.sh --internal ${args:+$args}
fi

echo "==> Dev tools not in pane PATH; entering nix develop..."
exec nix develop -c ./test/e2e.sh --internal ${args:+$args}
