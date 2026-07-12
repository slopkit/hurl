#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ARGS_FILE="$REPO_ROOT/test/state/e2e-args"
ENV_FILE="$REPO_ROOT/test/state/e2e-env.sh"

cd "$REPO_ROOT"
export PUSH_E2E_ZELLIJ=1

printf '\033]0;SlopKit Push e2e\033\\'
echo "==> SlopKit Push e2e (top pane)"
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

exec ./test/e2e.sh --internal ${args:+$args}
