#!/usr/bin/env bash
# GitLab CI entrypoint: resolve SlopKit Push ci scripts, configure target, run deploy.sh.
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/push-clone.sh
. "$SCRIPT_DIR/lib/push-clone.sh"
# shellcheck source=lib/preview-mr.sh
. "$SCRIPT_DIR/lib/preview-mr.sh"

if [ "${PUSH_PREVIEW:-}" = "1" ] && push_preview_mr_gone; then
  echo "Source branch ${CI_MERGE_REQUEST_SOURCE_BRANCH_NAME} is gone (MR merged or closed); not deploying a preview." >&2
  : > "${CI_PROJECT_DIR:-.}/push-environment.env"
  exit 0
fi

ci_dir="$(resolve_push_ci_dir "$ROOT")"
# shellcheck source=setup-deploy-ci.sh
. "$ci_dir/setup-deploy-ci.sh"

if [ -n "${KUBECONFIG:-}" ]; then
  exec bash "$PUSH_SCRIPT" "$DEPLOY_NIX"
else
  exec bash "$PUSH_SCRIPT" "$DEPLOY_NIX" "${DEPLOY_HOST:-}"
fi
