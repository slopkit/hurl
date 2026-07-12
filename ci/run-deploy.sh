#!/usr/bin/env bash
# GitLab CI entrypoint: resolve deployer ci scripts, configure target, run deploy.sh.
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=lib/deployer-clone.sh
. "$SCRIPT_DIR/lib/deployer-clone.sh"

ci_dir="$(resolve_deployer_ci_dir "$ROOT")"
# shellcheck source=setup-deploy-ci.sh
. "$ci_dir/setup-deploy-ci.sh"

if [ -n "${KUBECONFIG:-}" ]; then
  exec "$DEPLOYER_SCRIPT" "$DEPLOY_NIX"
else
  exec "$DEPLOYER_SCRIPT" "$DEPLOY_NIX" "${DEPLOY_HOST:-}"
fi
