# shellcheck shell=bash
# Is this preview's merge request already merged or closed?
#
# GitLab stops a review environment when its MR is merged or closed, but only
# if the environment exists by then. A pipeline still running at merge time
# creates the environment afterwards and nothing ever stops it. SlopKit MRs
# delete their source branch on merge, so a missing source branch means the
# MR is done. Any error (no MR context, fork MR, git failure) answers "no":
# the guard must never block a real preview.
push_preview_mr_gone() {
  local branch="${CI_MERGE_REQUEST_SOURCE_BRANCH_NAME:-}"
  [ -n "$branch" ] && [ -n "${CI_REPOSITORY_URL:-}" ] || return 1
  [ "${CI_MERGE_REQUEST_SOURCE_PROJECT_ID:-}" = "${CI_PROJECT_ID:-}" ] || return 1
  local rc=0
  git ls-remote --exit-code --heads "$CI_REPOSITORY_URL" "refs/heads/${branch}" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ]
}
