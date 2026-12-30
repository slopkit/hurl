#!/usr/bin/env bash
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test/lib/common.sh
source "$TEST_DIR/lib/common.sh"

resolve_ci_deploy_job() {
  case "${DEPLOY_NIX}" in
    apps/example/deploy.nix) printf '%s' "deploy:example" ;;
    apps/example-static/deploy.nix) printf '%s' "deploy:example-static" ;;
    apps/example-web/deploy.nix) printf '%s' "deploy:example-web" ;;
    apps/example-data/deploy.nix) printf '%s' "deploy:example-data" ;;
    *) die "No gitlab-ci-local job for DEPLOY_NIX=${DEPLOY_NIX}" ;;
  esac
}

resolve_ci_wait_job() {
  case "${DEPLOY_NIX}" in
    apps/example/deploy.nix) printf '%s' "wait:example" ;;
    apps/example-static/deploy.nix) printf '%s' "wait:example-static" ;;
    apps/example-web/deploy.nix) printf '%s' "wait:example-web" ;;
    apps/example-data/deploy.nix) printf '%s' "wait:example-data" ;;
    *) die "No gitlab-ci-local wait job for DEPLOY_NIX=${DEPLOY_NIX}" ;;
  esac
}

run_deploy_job() {
  require_cmd gitlab-ci-local
  require_cmd nix
  require_cmd podman

  export_deploy_env
  cd "$REPO_ROOT"
  local job
  job="$(resolve_ci_deploy_job)"

  if git rev-parse --git-dir >/dev/null 2>&1 && \
     git remote get-url origin >/dev/null 2>&1 && \
     ! git symbolic-ref --quiet refs/remotes/origin/HEAD >/dev/null 2>&1; then
    git remote set-head origin -a >/dev/null 2>&1 || git remote set-head origin main >/dev/null 2>&1 || true
  fi

  local wait_job
  wait_job="$(resolve_ci_wait_job)"

  provision_e2e_app "$APP_NAME"
  local slug token
  slug="$(app_slug "$APP_NAME")"
  token="e2e-token-${APP_NAME}"

  # Local e2e runs from a feature checkout and gitlab-ci-local sets
  # CI_COMMIT_BRANCH from it, so use the documented local opt-in.
  run_gitlab_ci_local() {
    local name="$1"
    log "Running ${name} via gitlab-ci-local (shell executor)"
    gitlab-ci-local "$name" \
      --cwd . \
      --shell-executor-no-image \
      --variable "DEPLOY_HOST=${DEPLOY_HOST}" \
      --variable "PUSH_ROOT_DOMAIN=${PUSH_ROOT_DOMAIN:-127.0.0.1.nip.io}" \
      --variable "DOCKER_REGISTRY=push.local/apps" \
      --variable "CONTAINER_RUNTIME=podman" \
      --variable "CONTAINER_PLATFORM=${CONTAINER_PLATFORM:-linux/amd64}" \
      --variable "PUSH_PROVISION_URL=${PROVISION_URL}" \
      --variable "PUSH_PROVISION_TOKEN_${slug}=${token}" \
      --variable "PUSH_DEPLOY_KUBECONFIG_${slug}=${STATE_DIR}/kubeconfig-${APP_NAME}" \
      --variable "CI_PIPELINE_SOURCE=web" \
      --variable "PUSH_ALLOW_NON_DEFAULT_BRANCH=1" \
      --ignore-predefined-vars CI_PIPELINE_SOURCE \
      --cleanup
  }

  run_gitlab_ci_local "$job"
  run_gitlab_ci_local "$wait_job"
}

DEPLOY_NIX="${DEPLOY_NIX:?DEPLOY_NIX must be set}"
export DEPLOY_NIX

run_deploy_job
