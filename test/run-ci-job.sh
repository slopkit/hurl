#!/usr/bin/env bash
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test/lib/common.sh
source "$TEST_DIR/lib/common.sh"

ensure_ci_image() {
  local tag="${DEPLOYER_IMAGE:-${DEPLOY_CI_IMAGE:-deployer:local}}"
  log "Ensuring deployer image ($tag)"
  nix build .#deployer-image --print-build-logs
  podman load < result
  podman tag deployer:latest "$tag"
}

needs_nested_containers() {
  local deploy_nix="${1:-${DEPLOY_NIX:-$DEFAULT_DEPLOY_NIX}}"
  grep -q 'type\s*=\s*"dockerfile"' "$REPO_ROOT/$deploy_nix"
}

podman_storage_mount_args() {
  if ! needs_nested_containers; then
    return 0
  fi

  mkdir -p "${STATE_DIR}/ci-podman-storage"
  printf '%s\n' --volume "${STATE_DIR}/ci-podman-storage:/var/lib/containers"
}

podman_socket_mount_args() {
  if ! needs_nested_containers; then
    return 0
  fi

  local sock
  for sock in \
    "${XDG_RUNTIME_DIR:-}/podman/podman.sock" \
    "/run/user/$(id -u)/podman/podman.sock" \
    /run/podman/podman.sock \
    /var/run/podman/podman.sock; do
    if [ -S "$sock" ]; then
      printf '%s\n' \
        --volume "${sock}:/var/run/podman/podman.sock" \
        --variable "CONTAINER_HOST=unix:///var/run/podman/podman.sock"
      return 0
    fi
  done

  printf 'NOTE: No podman socket on host; CI container will use its own podman\n' >&2
}

ssh_key_mount_args() {
  ensure_ssh_key
  if [ ! -f "$SSH_KEY" ]; then
    die "SSH key not found: $SSH_KEY"
  fi
  # gitlab-ci-local copies the repo into an isolated volume; test/state is gitignored
  # and not included. Bind-mount the key dir at the same path so SSH_KEY works in-container.
  printf '%s\n' --volume "${SSH_DIR}:${SSH_DIR}:ro"
}

run_deploy_job() {
  require_cmd gitlab-ci-local
  require_cmd podman

  export_deploy_env
  cd "$REPO_ROOT"

  ensure_ci_image

  if git rev-parse --git-dir >/dev/null 2>&1 && \
     git remote get-url origin >/dev/null 2>&1 && \
     ! git symbolic-ref --quiet refs/remotes/origin/HEAD >/dev/null 2>&1; then
    git remote set-head origin -a >/dev/null 2>&1 || git remote set-head origin main >/dev/null 2>&1 || true
  fi

  local gcl_args=(
    --cwd .
    --container-executable podman
    --variable "DEPLOY_HOST=${DEPLOY_HOST}"
    --variable "DEPLOY_SSH_PORT=${DEPLOY_SSH_PORT}"
    --variable "SSH_KEY=${SSH_KEY}"
    --variable "DEPLOY_NIX=${DEPLOY_NIX}"
    --variable "DEPLOYER_IMAGE=${DEPLOYER_IMAGE:-${DEPLOY_CI_IMAGE:-deployer:local}}"
    --variable "DEPLOY_CI_IMAGE=${DEPLOYER_IMAGE:-${DEPLOY_CI_IMAGE:-deployer:local}}"
    --variable "CONTAINER_RUNTIME=podman"
    --variable "CONTAINER_PLATFORM=${CONTAINER_PLATFORM:-linux/amd64}"
    --variable "CI_PIPELINE_SOURCE=web"
    --ignore-predefined-vars CI_PIPELINE_SOURCE
    --network host
    --cleanup
  )

  if needs_nested_containers "$DEPLOY_NIX"; then
    gcl_args+=(--privileged)
  fi

  # gitlab-runner exec was removed in Runner 17+. gitlab-ci-local runs the job
  # container via podman. Nested podman is only needed for dockerfile app deploys.
  log "Running deploy job via gitlab-ci-local (podman executor)"
  mapfile -t podman_mount_args < <(podman_socket_mount_args)
  mapfile -t podman_storage_args < <(podman_storage_mount_args)
  mapfile -t ssh_mount_args < <(ssh_key_mount_args)
  gitlab-ci-local deploy "${gcl_args[@]}" "${podman_mount_args[@]}" "${podman_storage_args[@]}" "${ssh_mount_args[@]}"
}

DEPLOY_NIX="${DEPLOY_NIX:?DEPLOY_NIX must be set}"
export DEPLOY_NIX

run_deploy_job
