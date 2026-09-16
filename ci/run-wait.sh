#!/usr/bin/env bash
# GitLab CI entrypoint: resolve SlopKit Push ci scripts, configure target, wait for rollout.
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/push-clone.sh
. "$SCRIPT_DIR/lib/push-clone.sh"

ci_dir="$(resolve_push_ci_dir "$ROOT")"
# shellcheck source=setup-deploy-ci.sh
. "$ci_dir/setup-deploy-ci.sh"

WAIT_SCRIPT="${ci_dir}/wait-rollout.sh"
[ -x "$WAIT_SCRIPT" ] || chmod +x "$WAIT_SCRIPT"

if [ -n "${KUBECONFIG:-}" ]; then
  exec "$WAIT_SCRIPT" "$DEPLOY_NIX"
else
  exec "$WAIT_SCRIPT" "$DEPLOY_NIX" "${DEPLOY_HOST:-}"
fi
