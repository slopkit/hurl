#!/usr/bin/env bash
# Log in to the container registry before image push.
set -euo pipefail

registry_host() {
  local url="${1:-${CI_REGISTRY:-}}"
  printf '%s' "${url%%/*}"
}

login_container_registry() {
  local runtime="${CONTAINER_RUNTIME:-podman}"
  local registry="${REGISTRY_PUSH_SERVER:-${REGISTRY_PULL_SERVER:-$(registry_host "${DOCKER_REGISTRY:-${CI_REGISTRY:-}}")}}"
  local user="" pass=""

  if [ -n "${REGISTRY_PUSH_USER:-}" ] && [ -n "${REGISTRY_PUSH_PASSWORD:-}" ]; then
    user="$REGISTRY_PUSH_USER"
    pass="$REGISTRY_PUSH_PASSWORD"
  elif [ -n "${REGISTRY_PULL_USER:-}" ] && [ -n "${REGISTRY_PULL_PASSWORD:-}" ]; then
    user="$REGISTRY_PULL_USER"
    pass="$REGISTRY_PULL_PASSWORD"
  elif [ -n "${CI_REGISTRY:-}" ] && [ -n "${CI_REGISTRY_PASSWORD:-}" ]; then
    user="${CI_REGISTRY_USER:-gitlab-ci-token}"
    pass="$CI_REGISTRY_PASSWORD"
    registry="$(registry_host "$CI_REGISTRY")"
  else
    echo "WARNING: No registry credentials configured; image push may fail." >&2
    return 0
  fi

  echo "Logging in to ${registry}"
  printf '%s' "$pass" | "$runtime" login -u "$user" --password-stdin "$registry"
}
