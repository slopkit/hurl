# Shared deployer repo resolution for CI (sourced by setup-deploy-ci.sh and run-deploy.sh).

deployer_git_url() {
  if [ -n "${DEPLOYER_CLONE_URL:-}" ]; then
    printf '%s\n' "$DEPLOYER_CLONE_URL"
    return 0
  fi
  if [ -n "${CI_JOB_TOKEN:-}" ] && [ -n "${CI_SERVER_HOST:-}" ]; then
    local project_path="${DEPLOYER_PROJECT_PATH:-dev-agency/deployer}"
    printf 'https://gitlab-ci-token:%s@%s/%s.git' \
      "$CI_JOB_TOKEN" "$CI_SERVER_HOST" "$project_path"
    return 0
  fi
  return 1
}

clone_deployer_repo() {
  local clone_dir="${1:-${DEPLOYER_CLONE_DIR:-.deployer}}"
  local url ref
  url="$(deployer_git_url)" || {
    echo "ERROR: Cannot clone deployer (set DEPLOYER_CLONE_URL or run in GitLab CI)" >&2
    return 1
  }
  ref="${DEPLOYER_REF:-main}"
  rm -rf "$clone_dir"
  git clone --depth 1 --branch "$ref" "$url" "$clone_dir"
}

# Print the directory containing setup-deploy-ci.sh (may clone into ${root}/.deployer).
resolve_deployer_ci_dir() {
  local root="${1:-.}"
  local clone_dir="${DEPLOYER_CLONE_DIR:-${root}/.deployer}"

  if [ -f "${root}/ci/setup-deploy-ci.sh" ]; then
    printf '%s\n' "${root}/ci"
    return 0
  fi
  if [ -f "${clone_dir}/ci/setup-deploy-ci.sh" ]; then
    printf '%s\n' "${clone_dir}/ci"
    return 0
  fi

  clone_deployer_repo "$clone_dir"
  printf '%s\n' "${clone_dir}/ci"
}

# Ensure a deployer checkout exists when the importing project has no ./ci/ scripts.
ensure_deployer_checkout() {
  local root="${1:-.}"
  local clone_dir="${DEPLOYER_CLONE_DIR:-${root}/.deployer}"

  if [ -f "${root}/ci/run-deploy.sh" ] || [ -f "${clone_dir}/ci/run-deploy.sh" ]; then
    return 0
  fi

  clone_deployer_repo "$clone_dir"
}
