#!/usr/bin/env bash
# Log in to the container registry before image push.
set -euo pipefail
# shellcheck source=lib/ci-env.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/ci-env.sh"

registry_host() {
  local url="${1:-$(ci_registry)}"
  printf '%s' "${url%%/*}"
}

# The directory with this deploy's own login file, or "" before the login.
_REGISTRY_CONFIG_DIR=""

# `docker` can be podman under that name.
registry_runtime_is_docker() {
  case "$("$1" --version 2>/dev/null </dev/null || true)" in
    [Dd]ocker*) return 0 ;;
    *) return 1 ;;
  esac
}

# The files podman and buildah read logins from now, the one that wins first.
# Once REGISTRY_AUTH_FILE is set they read that file only.
registry_auth_files() {
  local uid
  if [ -n "${REGISTRY_AUTH_FILE:-}" ]; then
    printf '%s\n' "$REGISTRY_AUTH_FILE"
    return 0
  fi
  if [ -n "${DOCKER_CONFIG:-}" ]; then
    printf '%s\n' "$DOCKER_CONFIG/config.json"
    return 0
  fi
  if [ -n "${XDG_RUNTIME_DIR:-}" ]; then
    printf '%s\n' "$XDG_RUNTIME_DIR/containers/auth.json"
  else
    uid="$(id -u)"
    printf '%s\n' "/run/user/$uid/containers/auth.json"
    # Everyone can write to /tmp: only take a file of this user.
    if [ -O "${TMPDIR:-/tmp}/storage-run-$uid/containers/auth.json" ]; then
      printf '%s\n' "${TMPDIR:-/tmp}/storage-run-$uid/containers/auth.json"
    fi
    printf '%s\n' "/run/containers/$uid/auth.json"
    # Pile's buildah is root in a namespace of its own.
    [ "$uid" = 0 ] || printf '%s\n' /run/containers/0/auth.json
  fi
  printf '%s\n' "${XDG_CONFIG_HOME:-$HOME/.config}/containers/auth.json" "$HOME/.docker/config.json"
}

# Give this deploy a login file of its own. All jobs of a shell runner are one
# user and would share the default file: the login of a second job replaces the
# first one's, whose push is then denied. The logins that are there already are
# copied, for private base images and Docker Hub.
use_own_registry_config() {
  local runtime="$1" registry="$2" file source entry
  local files=()
  [ -z "$_REGISTRY_CONFIG_DIR" ] || return 0
  _REGISTRY_CONFIG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/push-registry.XXXXXX")" # mode 700

  if registry_runtime_is_docker "$runtime"; then
    source="${DOCKER_CONFIG:-$HOME/.docker}"
    # Contexts, plugins and certificates are found through DOCKER_CONFIG too.
    for entry in "$source"/* "$source"/.[!.]*; do
      if [ -e "$entry" ] && [ "${entry##*/}" != config.json ]; then
        ln -s "$(realpath "$entry")" "$_REGISTRY_CONFIG_DIR/"
      fi
    done
    case "$registry" in
      docker.io | index.docker.io | registry-1.docker.io) registry="https://index.docker.io/v1/" ;;
    esac
    file="$source/config.json"
    [ -s "$file" ] || file=/dev/null
    # A credential helper is shared like the file was. "" means: in this file.
    jq -s --arg registry "$registry" '
      (.[0] // {})
      | if .credsStore or .credHelpers[$registry]? then .credHelpers[$registry] = "" else . end
    ' "$file" >"$_REGISTRY_CONFIG_DIR/config.json"
    export DOCKER_CONFIG="$_REGISTRY_CONFIG_DIR"
    return 0
  fi

  while IFS= read -r file; do
    [ -s "$file" ] && [ -r "$file" ] || continue
    if jq -e 'type == "object"' "$file" >/dev/null 2>&1; then
      files+=("$file")
    else
      echo "WARNING: $file is not a login file; ignoring it" >&2
    fi
  done < <(registry_auth_files)
  jq -s --arg registry "$registry" '
    reduce reverse[] as $f ({auths: {}, credHelpers: {}};
      ($f.auths // {} | with_entries(select(.value != {}))) as $auths
      | .auths += $auths
      | .credHelpers |= with_entries(select(.key | in($auths) | not))
      | .credHelpers += ($f.credHelpers // {}))
    | del(.credHelpers[$registry])
  ' "${files[@]:-/dev/null}" >"$_REGISTRY_CONFIG_DIR/auth.json"
  export REGISTRY_AUTH_FILE="$_REGISTRY_CONFIG_DIR/auth.json"
}

remove_own_registry_config() {
  [ -n "$_REGISTRY_CONFIG_DIR" ] || return 0
  rm -rf "$_REGISTRY_CONFIG_DIR"
  _REGISTRY_CONFIG_DIR=""
}

# The caller runs remove_own_registry_config when it is done with the registry.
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

  use_own_registry_config "$runtime" "$registry"
  echo "Logging in to ${registry}"
  printf '%s' "$pass" | "$runtime" login -u "$user" --password-stdin "$registry"
}
