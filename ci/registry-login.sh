#!/usr/bin/env bash
# Log in to the container registry before image push.
set -euo pipefail
# shellcheck source=lib/ci-env.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/ci-env.sh"

registry_host() {
  local url="${1:-$(ci_registry)}"
  printf '%s' "${url%%/*}"
}

login_container_registry() {
  local runtime="${CONTAINER_RUNTIME:-podman}"
  local registry="${REGISTRY_PUSH_SERVER:-${REGISTRY_PULL_SERVER:-$(registry_host "${DOCKER_REGISTRY:-$(ci_registry)}")}}"
  local user="" pass=""

  if [ -n "${REGISTRY_PUSH_USER:-}" ] && [ -n "${REGISTRY_PUSH_PASSWORD:-}" ]; then
    user="$REGISTRY_PUSH_USER"
    pass="$REGISTRY_PUSH_PASSWORD"
  elif ci_is_pile && [ "$registry" = "$(registry_host)" ]; then
    # A pull token for the cluster may be there too, and it may only read.
    user="$(ci_registry_user)"
    pass="$(ci_registry_password)"
  elif [ -n "${REGISTRY_PULL_USER:-}" ] && [ -n "${REGISTRY_PULL_PASSWORD:-}" ]; then
    user="$REGISTRY_PULL_USER"
    pass="$REGISTRY_PULL_PASSWORD"
  elif [ -n "$(ci_registry)" ] && [ -n "$(ci_registry_password)" ]; then
    user="$(ci_registry_user)"
    pass="$(ci_registry_password)"
    registry="$(registry_host)"
  else
    echo "WARNING: No registry credentials configured; image push may fail." >&2
    return 0
  fi

  echo "Logging in to ${registry}"
  printf '%s' "$pass" | "$runtime" login -u "$user" --password-stdin "$registry"
}
