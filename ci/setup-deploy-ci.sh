#!/usr/bin/env bash
# Sourced by GitLab CI before deploy, wait and stop-preview. Resolves deploy.sh
# and the shared runtime defaults. Deploy credentials are resolved by
# ci/lib/deploy-credentials.sh after deploy.nix has been evaluated, so an app
# without a scoped credential fails before anything touches the cluster.
set -euo pipefail

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/push-clone.sh
. "$_SCRIPT_DIR/lib/push-clone.sh"
# shellcheck source=lib/ci-env.sh
. "$_SCRIPT_DIR/lib/ci-env.sh"

resolve_deploy_script() {
  if [ -n "${PUSH_SCRIPT:-}" ] && [ -x "$PUSH_SCRIPT" ]; then
    return 0
  fi

  local ci_dir
  ci_dir="$(resolve_push_ci_dir "$(git rev-parse --show-toplevel 2>/dev/null || pwd)")"
  PUSH_SCRIPT="${ci_dir}/deploy.sh"
}

resolve_deploy_script
export PUSH_SCRIPT

export DEPLOY_NIX="${DEPLOY_NIX:-deploy.nix}"
export CONTAINER_RUNTIME="${CONTAINER_RUNTIME:-podman}"
export CONTAINER_PLATFORM="${CONTAINER_PLATFORM:-linux/amd64}"
export GIT_COMMIT="${GIT_COMMIT:-$(ci_commit)}"
