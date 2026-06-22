#!/usr/bin/env bash
# Sourced by GitLab CI before deploy. Resolves deploy.sh and SSH credentials from CI variables.
set -euo pipefail

resolve_deploy_script() {
  if [ -n "${DEPLOYER_SCRIPT:-}" ] && [ -x "$DEPLOYER_SCRIPT" ]; then
    return 0
  fi
  if [ -x ./ci/deploy.sh ]; then
    DEPLOYER_SCRIPT=./ci/deploy.sh
    return 0
  fi

  if [ -x ./.deployer/ci/deploy.sh ]; then
    DEPLOYER_SCRIPT=./.deployer/ci/deploy.sh
    return 0
  fi

  local project_path="${DEPLOYER_PROJECT_PATH:-dev-agency/deployer}"
  local ref="${DEPLOYER_REF:-main}"
  local clone_dir="${DEPLOYER_CLONE_DIR:-.deployer}"

  if [ -n "${DEPLOYER_CLONE_URL:-}" ]; then
    clone_url="$DEPLOYER_CLONE_URL"
  elif [ -n "${CI_JOB_TOKEN:-}" ] && [ -n "${CI_SERVER_HOST:-}" ]; then
    clone_url="https://gitlab-ci-token:${CI_JOB_TOKEN}@${CI_SERVER_HOST}/${project_path}.git"
  else
    echo "ERROR: Cannot clone deployer (set DEPLOYER_CLONE_URL or run in GitLab CI)" >&2
    return 1
  fi

  rm -rf "$clone_dir"
  git clone --depth 1 --branch "$ref" "$clone_url" "$clone_dir"
  DEPLOYER_SCRIPT="$clone_dir/ci/deploy.sh"
  [ -x "$DEPLOYER_SCRIPT" ] || chmod +x "$DEPLOYER_SCRIPT"
}

setup_ssh_key() {
  if [ -n "${SSH_KEY:-}" ] && [ -f "$SSH_KEY" ]; then
    return 0
  fi

  # GitLab "File" CI variable (path to key on disk)
  if [ -n "${DEPLOY_SSH_KEY:-}" ] && [ -f "$DEPLOY_SSH_KEY" ]; then
    export SSH_KEY="$DEPLOY_SSH_KEY"
    return 0
  fi

  # GitLab "Variable" CI variable (key contents)
  if [ -n "${DEPLOY_SSH_PRIVATE_KEY:-}" ]; then
    install -d -m 700 "${HOME}/.ssh"
    SSH_KEY="${HOME}/.ssh/deployer_ci_key"
    printf '%s\n' "$DEPLOY_SSH_PRIVATE_KEY" >"$SSH_KEY"
    chmod 600 "$SSH_KEY"
    export SSH_KEY
    return 0
  fi

  echo "ERROR: Set DEPLOY_SSH_KEY (file) or DEPLOY_SSH_PRIVATE_KEY CI variable" >&2
  return 1
}

require_remote_config() {
  if [ -z "${DEPLOY_HOST:-}" ]; then
    echo "ERROR: Set DEPLOY_HOST CI variable (e.g. deploy@your-k3s-server)" >&2
    exit 1
  fi
}

resolve_deploy_script
export DEPLOYER_SCRIPT
setup_ssh_key
require_remote_config

export DEPLOY_NIX="${DEPLOY_NIX:-deploy.nix}"
export CONTAINER_RUNTIME="${CONTAINER_RUNTIME:-podman}"
export CONTAINER_PLATFORM="${CONTAINER_PLATFORM:-linux/amd64}"
export GIT_COMMIT="${GIT_COMMIT:-${CI_COMMIT_SHA:-}}"
