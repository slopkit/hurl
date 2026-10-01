#!/usr/bin/env bash
# SSH helpers for deploy (local VM and remote hosts).
# Sourced by ci/deploy.sh and ci/build-push-image.sh.

ssh_common_opts() {
  local opts=(-p "${DEPLOY_SSH_PORT:-22}" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
  if [ -n "${SSH_KEY:-}" ]; then
    opts=(-i "$SSH_KEY" "${opts[@]}")
  fi
  printf '%s\n' "${opts[@]}"
}
