# shellcheck shell=bash
# What the deploy knows about the run it is part of: the only place that reads
# GitLab's CI_* and Pile's PILE_* variables for it. Everything else asks these
# functions, so both servers run the same deploy. GitLab's variables win where
# both are set. Outside of CI the functions print nothing.
#
# lib/preview-mr.sh and the *-server-vm-image*.sh scripts read CI_* themselves:
# what they do exists on GitLab only.

ci_is_pile() { [ "${PILE:-}" = true ]; }

# Address of this repository in Pile. Git signs in there by itself in a Check.
_ci_pile_repo() { printf '%s/%s/%s.git' "${PILE_URL:-}" "${PILE_ORG:-}" "${PILE_REPO:-}"; }

# The branch, or nothing on a tag.
ci_branch() {
  if [ -n "${CI_COMMIT_BRANCH:-}" ]; then
    printf '%s' "$CI_COMMIT_BRANCH"
  elif [ -n "${PILE_BRANCH:-}" ]; then
    # On a tag PILE_BRANCH holds the tag's name, and a tag can be called `main`.
    # When git cannot tell, it counts as a tag: nothing is deployed then.
    local tag
    tag="$(git ls-remote --tags "$(_ci_pile_repo)" "refs/tags/${PILE_BRANCH}")" || return 0
    [ -n "$tag" ] || printf '%s' "$PILE_BRANCH"
  fi
}

ci_default_branch() {
  if [ -n "${CI_DEFAULT_BRANCH:-}" ]; then
    printf '%s' "$CI_DEFAULT_BRANCH"
  elif ci_is_pile; then
    git ls-remote --symref "$(_ci_pile_repo)" HEAD | sed -n 's|^ref: refs/heads/\([^[:space:]]*\)[[:space:]]*HEAD$|\1|p'
  fi
}

ci_commit() { printf '%s' "${CI_COMMIT_SHA:-${PILE_COMMIT:-}}"; }

ci_commit_short() {
  local commit="${PILE_COMMIT:-}"
  printf '%s' "${CI_COMMIT_SHORT_SHA:-${commit:0:8}}"
}

ci_environment() { printf '%s' "${CI_ENVIRONMENT_NAME:-${PILE_ENVIRONMENT:-}}"; }

# What tells one preview of an app from another.
ci_preview_slug() {
  if [ -n "${CI_COMMIT_REF_SLUG:-${CI_ENVIRONMENT_SLUG:-}}" ]; then
    printf '%s' "${CI_COMMIT_REF_SLUG:-$CI_ENVIRONMENT_SLUG}"
    return 0
  fi
  # `review/{branch}` or `review/{thread}`. The run that stops a preview gets
  # the same name, whatever happened to the branch since.
  local slug="${PILE_ENVIRONMENT:-}"
  slug="${slug##*/}"
  # Threads work on `thread/<title>-<id>`.
  slug="${slug#thread-}"
  # preview.sh cuts names that are too long for DNS, and two long names that
  # begin alike would then share one preview. A short one is never cut.
  if [ "${#slug}" -gt 24 ]; then
    local hash
    hash="$(printf '%s' "$slug" | sha256sum | cut -c1-6)"
    slug="${slug:0:17}"
    slug="${slug%-}-$hash"
  fi
  printf '%s' "${slug:-preview}"
}

# Where files for later jobs go.
ci_project_dir() { printf '%s' "${CI_PROJECT_DIR:-$PWD}"; }

# Where the GitLab component fetches Push from. A Check in Pile brings Push along.
ci_gitlab_host() { printf '%s' "${CI_SERVER_HOST:-}"; }

# `host=token` for Nix's access-tokens. Not in Pile: Nix fetches with git there,
# which signs in by itself.
ci_nix_access_token() {
  if [ -n "${CI_JOB_TOKEN:-}" ] && [ -n "${CI_SERVER_HOST:-}" ]; then
    printf '%s=%s' "$CI_SERVER_HOST" "$CI_JOB_TOKEN"
  fi
}

# The server's own container registry: its address, this repository's images
# there, and the run's own sign-in, which ends with the run.
ci_registry() {
  local pile="${PILE_URL:-}"
  printf '%s' "${CI_REGISTRY:-${pile#*://}}"
}

ci_registry_image() {
  if [ -n "${CI_REGISTRY_IMAGE:-}" ]; then
    printf '%s' "$CI_REGISTRY_IMAGE"
  elif ci_is_pile; then
    # An image's name has small letters only; Pile finds the repository anyway.
    printf '%s/%s/%s' "$(ci_registry)" "${PILE_ORG:-}" "${PILE_REPO:-}" | tr '[:upper:]' '[:lower:]'
  fi
}

ci_registry_user() {
  if ci_is_pile; then
    printf '%s' "${CI_REGISTRY_USER:-pile}"
  else
    printf '%s' "${CI_REGISTRY_USER:-gitlab-ci-token}"
  fi
}

ci_registry_password() { printf '%s' "${CI_REGISTRY_PASSWORD:-${PILE_TOKEN:-}}"; }

# Tell the server the address of what was deployed. GitLab reads it from the
# dotenv that write_preview_dotenv leaves.
ci_report_url() {
  [ -z "${PILE_OUTPUT:-}" ] || printf 'url=%s\n' "$1" >>"$PILE_OUTPUT"
}

# And when its data was copied from the live app, or `never` when it could have
# been. Pile shows that and offers a fresh copy.
ci_report_data() {
  [ -z "${PILE_OUTPUT:-}" ] || printf 'data_copied_at=%s\n' "$1" >>"$PILE_OUTPUT"
}

# Somebody asked for a fresh copy: with the button in Pile, or with this
# variable on a deploy job in GitLab.
ci_fresh_data() { [ "${PUSH_FRESH_DATA:-}" = 1 ] || [ "${PILE_FRESH_DATA:-}" = true ]; }
