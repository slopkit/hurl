#!/usr/bin/env bash
# E2e helper: run a preview deploy, wait and stop for one example app through
# gitlab-ci-local (deploy_review / wait_review) and stop-preview.sh.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test/lib/common.sh
source "$TEST_DIR/lib/common.sh"

DEPLOY_NIX="${DEPLOY_NIX:?DEPLOY_NIX must be set}"
export DEPLOY_NIX

preview_jobs_for() {
  case "${DEPLOY_NIX}" in
    apps/example/deploy.nix) printf '%s %s' "review:example" "wait:review:example" ;;
    apps/example-static/deploy.nix) printf '%s %s' "review:example-static" "wait:review:example-static" ;;
    *) die "No preview jobs for DEPLOY_NIX=${DEPLOY_NIX}" ;;
  esac
}

read -r review_job wait_job <<<"$(preview_jobs_for)"

require_cmd gitlab-ci-local
require_cmd nix
export_deploy_env
provision_e2e_app "$APP_NAME"

REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"
cd "$REPO_ROOT"
# shellcheck source=ci/preview.sh
. "$REPO_ROOT/ci/preview.sh"

APP_TYPE="$(grep -oP 'type\s*=\s*"\K[^"]+' "$REPO_ROOT/$DEPLOY_NIX" | head -1 || true)"
APP_TYPE="${APP_TYPE:-dockerfile}"
PUSH_ROOT_DOMAIN="${PUSH_ROOT_DOMAIN:-127.0.0.1.nip.io}"
PREVIEW_SLUG="e2e-preview"
preview_limit=63
if [ "$APP_TYPE" = "static" ]; then
  preview_limit="$(push_preview_name_limit "$PUSH_ROOT_DOMAIN")"
fi
PREVIEW_NAME="$(push_preview_app_name "$APP_NAME" "$PREVIEW_SLUG" "$preview_limit")"

slug="$(app_slug "$APP_NAME")"
token="e2e-token-${APP_NAME}"

preview_ci() {
  local name="$1"
  log "Running ${name} via gitlab-ci-local (preview)"
  gitlab-ci-local "$name" \
    --cwd . \
    --shell-executor-no-image \
    --variable "DEPLOY_HOST=${DEPLOY_HOST}" \
    --variable "PUSH_ROOT_DOMAIN=${PUSH_ROOT_DOMAIN}" \
    --variable "DOCKER_REGISTRY=push.local/apps" \
    --variable "CONTAINER_RUNTIME=podman" \
    --variable "CONTAINER_PLATFORM=${CONTAINER_PLATFORM:-linux/amd64}" \
    --variable "PUSH_PROVISION_URL=${PROVISION_URL}" \
    --variable "PUSH_PROVISION_TOKEN_${slug}=${token}" \
    --variable "CI_PIPELINE_SOURCE=merge_request_event" \
    --variable "CI_COMMIT_REF_SLUG=${PREVIEW_SLUG}" \
    --ignore-predefined-vars CI_PIPELINE_SOURCE \
    --ignore-predefined-vars CI_COMMIT_REF_SLUG \
    --cleanup
}

preview_ci "$review_job"
preview_ci "$wait_job"

log "Stopping preview ${PREVIEW_NAME}"
env \
  PUSH_PREVIEW=1 \
  DEPLOY_NIX="$DEPLOY_NIX" \
  CI_COMMIT_REF_SLUG="$PREVIEW_SLUG" \
  PUSH_ROOT_DOMAIN="$PUSH_ROOT_DOMAIN" \
  PUSH_PROVISION_URL="$PROVISION_URL" \
  "PUSH_PROVISION_TOKEN_${slug}=${token}" \
  bash "$REPO_ROOT/ci/stop-preview.sh"

if remote_kubectl "kubectl get namespace ${PREVIEW_NAME}" >/dev/null 2>&1; then
  die "preview namespace ${PREVIEW_NAME} still exists after stop"
fi
log "Preview ${PREVIEW_NAME} deployed, waited and stopped"
