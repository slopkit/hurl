# Shared SlopKit Push repo resolution for CI (sourced by setup-deploy-ci.sh and run-deploy.sh).

push_git_url() {
  if [ -n "${PUSH_CLONE_URL:-}" ]; then
    printf '%s\n' "$PUSH_CLONE_URL"
    return 0
  fi
  if [ -n "${CI_JOB_TOKEN:-}" ] && [ -n "${CI_SERVER_HOST:-}" ]; then
    local project_path="${PUSH_PROJECT_PATH:-slopkit/push}"
    printf 'https://gitlab-ci-token:%s@%s/%s.git' \
      "$CI_JOB_TOKEN" "$CI_SERVER_HOST" "$project_path"
    return 0
  fi
  return 1
}

push_clone_ref() {
  local ref="${PUSH_REF:-main}"
  if [ -z "$ref" ]; then
    ref=main
  fi
  printf '%s\n' "$ref"
}

clone_push_repo() {
  local clone_dir="${1:-${PUSH_CLONE_DIR:-.push}}"
  local url ref
  url="$(push_git_url)" || {
    echo "ERROR: Cannot clone SlopKit Push (set PUSH_CLONE_URL or run in GitLab CI)" >&2
    return 1
  }
  ref="$(push_clone_ref)"
  rm -rf "$clone_dir"
  git clone --depth 1 --branch "$ref" "$url" "$clone_dir"
}

# Print the directory containing setup-deploy-ci.sh (may clone into ${root}/.push).
resolve_push_ci_dir() {
  local root="${1:-.}"
  local clone_dir="${PUSH_CLONE_DIR:-${root}/.push}"

  if [ -f "${root}/ci/setup-deploy-ci.sh" ]; then
    printf '%s\n' "${root}/ci"
    return 0
  fi
  if [ -f "${clone_dir}/ci/setup-deploy-ci.sh" ]; then
    printf '%s\n' "${clone_dir}/ci"
    return 0
  fi

  clone_push_repo "$clone_dir"
  printf '%s\n' "${clone_dir}/ci"
}

# Ensure a SlopKit Push checkout exists when the importing project has no ./ci/ scripts.
ensure_push_checkout() {
  local root="${1:-.}"
  local clone_dir="${PUSH_CLONE_DIR:-${root}/.push}"

  if [ -f "${root}/ci/run-deploy.sh" ] || [ -f "${clone_dir}/ci/run-deploy.sh" ]; then
    return 0
  fi

  clone_push_repo "$clone_dir"
}
