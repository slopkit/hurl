# Shared SlopKit Push resolution for CI.
# Prefetch the Push flake into the nix store (cached after the first job on a SHA).
# shellcheck source=ci-env.sh
. "$(dirname "${BASH_SOURCE[0]}")/ci-env.sh"

push_is_usable_tree() {
  local dir="${1:-}"
  [ -n "$dir" ] && [ -f "${dir}/ci/gitlab-ci-before.sh" ] && [ -f "${dir}/flake.nix" ]
}

push_existing_tree() {
  local root="${1:-.}"
  local clone_dir="${PUSH_CLONE_DIR:-${root}/.push}"

  if [ -n "${PUSH_FLAKE:-}" ] && push_is_usable_tree "$PUSH_FLAKE"; then
    realpath "$PUSH_FLAKE"
    return 0
  fi
  if push_is_usable_tree "$clone_dir"; then
    realpath "$clone_dir"
    return 0
  fi
  if [ -f "${root}/ci/setup-deploy-ci.sh" ] && [ -f "${root}/flake.nix" ] && [ -f "${root}/modules/app.nix" ]; then
    realpath "$root"
    return 0
  fi
  if [ -n "${PUSH_CLONE_URL:-}" ] && [ -d "${PUSH_CLONE_URL}" ] && push_is_usable_tree "$PUSH_CLONE_URL"; then
    realpath "$PUSH_CLONE_URL"
    return 0
  fi
  return 1
}

# Give Nix the job token, in a file of this job: ~/.config/nix/nix.conf on a
# shell runner is shared by every job.
push_ensure_nix_access() {
  local token
  token="$(ci_nix_access_token)"
  [ -n "$token" ] || return 0
  if [ -f "${NIX_USER_CONF_FILES:-}" ] && grep -q '^access-tokens' "$NIX_USER_CONF_FILES"; then
    return 0
  fi
  NIX_USER_CONF_FILES="$(mktemp)"
  export NIX_USER_CONF_FILES
  {
    echo "experimental-features = nix-command flakes"
    printf 'access-tokens = %s\n' "$token"
  } >"$NIX_USER_CONF_FILES"
}

# Flake installable for nix flake prefetch (git+https://...?rev=SHA).
push_flake_installable() {
  local sha="${PUSH_SHA:-}"
  local ref="${PUSH_REF:-}"
  local project="${PUSH_PROJECT_PATH:-slopkit/push}"
  local base

  if [ "$sha" = "null" ]; then
    sha=""
  fi
  if [ "$ref" = "null" ]; then
    ref=""
  fi

  if [ -n "${PUSH_CLONE_URL:-}" ]; then
    case "$PUSH_CLONE_URL" in
      git+*|path:*)
        printf '%s\n' "$PUSH_CLONE_URL"
        return 0
        ;;
      http://*|https://*)
        base="git+${PUSH_CLONE_URL}"
        ;;
      *)
        echo "ERROR: PUSH_CLONE_URL is not a git URL or Push tree: ${PUSH_CLONE_URL}" >&2
        return 1
        ;;
    esac
  elif [ -n "$(ci_gitlab_host)" ]; then
    base="git+https://$(ci_gitlab_host)/${project}"
  else
    echo "ERROR: Cannot fetch SlopKit Push (set PUSH_FLAKE, PUSH_CLONE_URL, or run in GitLab CI)" >&2
    return 1
  fi

  case "$base" in
    *'?rev='*|*'?ref='*)
      printf '%s\n' "$base"
      return 0
      ;;
  esac

  if [ -n "$sha" ]; then
    printf '%s?rev=%s\n' "$base" "$sha"
  elif [ -n "$ref" ]; then
    printf '%s?ref=%s\n' "$base" "$ref"
  else
    printf '%s?ref=main\n' "$base"
  fi
}

push_parse_store_path() {
  if command -v jq >/dev/null 2>&1; then
    jq -r .storePath
  else
    python3 -c 'import json,sys; print(json.load(sys.stdin)["storePath"])'
  fi
}

fetch_push_repo() {
  local url store
  url="$(push_flake_installable)" || return 1
  push_ensure_nix_access
  store="$(nix flake prefetch --json "$url" | push_parse_store_path)"
  if [ -z "$store" ] || [ ! -f "${store}/flake.nix" ]; then
    echo "ERROR: nix flake prefetch did not produce a Push flake (${url})" >&2
    return 1
  fi
  printf '%s\n' "$store"
}

# Print the Push tree path. Callers that need PUSH_FLAKE in this shell must
# assign: PUSH_FLAKE="$(resolve_push_tree "$root")"; export PUSH_FLAKE
resolve_push_tree() {
  local root="${1:-.}"
  local tree
  if tree="$(push_existing_tree "$root")"; then
    printf '%s\n' "$tree"
    return 0
  fi
  fetch_push_repo
}

resolve_push_flake_path() {
  resolve_push_tree "${1:-.}"
}

# Print the directory containing setup-deploy-ci.sh.
resolve_push_ci_dir() {
  local tree
  tree="$(resolve_push_tree "${1:-.}")" || return 1
  printf '%s\n' "${tree}/ci"
}

# Ensure a SlopKit Push tree exists when the importing project has no ./ci/ scripts.
ensure_push_checkout() {
  resolve_push_tree "${1:-.}" >/dev/null
}
