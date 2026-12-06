#!/usr/bin/env bash
# GitLab CI entrypoint: resolve SlopKit Push ci scripts, configure target, wait for rollout.
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/push-clone.sh
. "$SCRIPT_DIR/lib/push-clone.sh"
# shellcheck source=lib/preview-mr.sh
. "$SCRIPT_DIR/lib/preview-mr.sh"

ci_dir="$(resolve_push_ci_dir "$ROOT")"
# shellcheck source=setup-deploy-ci.sh
. "$ci_dir/setup-deploy-ci.sh"

WAIT_SCRIPT="${ci_dir}/wait-rollout.sh"

# The MR was merged or closed while this preview deployed. GitLab's merge-time
# stop either found no environment yet or raced the deploy, so tear it down.
if [ "${PUSH_PREVIEW:-}" = "1" ] && push_preview_mr_gone; then
  echo "Source branch ${CI_MERGE_REQUEST_SOURCE_BRANCH_NAME} is gone (MR merged or closed); removing the preview instead of waiting." >&2
  exec bash "${ci_dir}/stop-preview.sh"
fi

if [ -n "${KUBECONFIG:-}" ]; then
  exec bash "$WAIT_SCRIPT" "$DEPLOY_NIX"
else
  exec bash "$WAIT_SCRIPT" "$DEPLOY_NIX" "${DEPLOY_HOST:-}"
fi
