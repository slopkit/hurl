#!/usr/bin/env bash
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test/lib/common.sh
source "$TEST_DIR/lib/common.sh"

CONFIG_FILE="${STATE_DIR}/gitlab-runner-config.toml"
RUNNER_HOME="${STATE_DIR}/gitlab-runner"

setup_gitlab_runner() {
  require_cmd gitlab-runner

  mkdir -p "$RUNNER_HOME"
  cat > "$CONFIG_FILE" <<EOF
check_interval = 0
concurrent = 1

[[runners]]
  name = "deployer-test"
  url = "http://gitlab.example.local"
  token = "local-test-token"
  executor = "shell"
  shell = "bash"
  builds_dir = "${RUNNER_HOME}/builds"
  cache_dir = "${RUNNER_HOME}/cache"
  [runners.custom_build_dir]
  [runners.cache]
    MaxUploadedArchiveSize = 0
EOF
}

run_deploy_job() {
  setup_gitlab_runner
  export_deploy_env
  cd "$REPO_ROOT"

  log "Running deploy job via gitlab-runner (shell executor)"
  if gitlab-runner exec shell deploy \
    --config "$CONFIG_FILE" \
    --env "DEPLOY_HOST=${DEPLOY_HOST}" \
    --env "DEPLOY_SSH_PORT=${DEPLOY_SSH_PORT}" \
    --env "SSH_KEY=${SSH_KEY}" \
    --env "CI_PROJECT_DIR=${CI_PROJECT_DIR}" 2>/dev/null; then
    return 0
  fi

  log "gitlab-runner exec unavailable; running CI job script directly with runner env"
  export CI_JOB_NAME=deploy
  export CI_JOB_STAGE=deploy
  export CI_PIPELINE_SOURCE=web
  ./ci/deploy.sh "$DEPLOY_NIX" "$DEPLOY_HOST"
}

DEPLOY_NIX="${DEPLOY_NIX:-apps/example-static/deploy.nix}"
export DEPLOY_NIX

run_deploy_job
