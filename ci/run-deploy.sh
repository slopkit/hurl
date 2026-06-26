#!/usr/bin/env bash
# GitLab CI entrypoint: resolve deployer ci scripts, configure SSH, run deploy.sh.
set -euo pipefail

resolve_ci_dir() {
  if [ -f ./ci/setup-deploy-ci.sh ]; then
    printf '%s\n' ./ci
    return 0
  fi
  if [ -f ./.deployer/ci/setup-deploy-ci.sh ]; then
    printf '%s\n' ./.deployer/ci
    return 0
  fi
  if [ -n "${CI_JOB_TOKEN:-}" ] && [ -n "${CI_SERVER_HOST:-}" ]; then
    local project_path="${DEPLOYER_PROJECT_PATH:-dev-agency/deployer}"
    local ref="${DEPLOYER_REF:-main}"
    git clone --depth 1 --branch "$ref" \
      "https://gitlab-ci-token:${CI_JOB_TOKEN}@${CI_SERVER_HOST}/${project_path}.git" .deployer
    printf '%s\n' ./.deployer/ci
    return 0
  fi

  echo "ERROR: Cannot find deployer ci scripts (run from deployer repo or GitLab CI)" >&2
  return 1
}

ci_dir="$(resolve_ci_dir)"
# shellcheck source=/dev/null
. "$ci_dir/setup-deploy-ci.sh"
if [ -n "${KUBECONFIG:-}" ]; then
  exec "$DEPLOYER_SCRIPT" "$DEPLOY_NIX"
else
  exec "$DEPLOYER_SCRIPT" "$DEPLOY_NIX" "${DEPLOY_HOST:-}"
fi
