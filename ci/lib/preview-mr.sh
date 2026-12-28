# shellcheck shell=bash
# Is this preview's merge request already merged or closed?
#
# GitLab stops a review environment when its MR is merged or closed, but only
# if the environment exists by then. A pipeline still running at merge time
# creates the environment afterwards and nothing ever stops it. Two signs say
# the MR is done: its source branch is missing, or the branch still stands at
# this pipeline's commit and the target branch already contains that commit
# (merged, branch kept). Any error (no MR context, fork MR, git failure)
# answers "no": the guard must never block a real preview.
push_preview_mr_gone() {
  local branch="${CI_MERGE_REQUEST_SOURCE_BRANCH_NAME:-}"
  [ -n "$branch" ] && [ -n "${CI_REPOSITORY_URL:-}" ] || return 1
  [ "${CI_MERGE_REQUEST_SOURCE_PROJECT_ID:-}" = "${CI_PROJECT_ID:-}" ] || return 1
  local rc=0 tip
  tip="$(git ls-remote --exit-code --heads "$CI_REPOSITORY_URL" "refs/heads/${branch}" 2>/dev/null)" || rc=$?
  [ "$rc" -ne 2 ] || return 0
  [ "$rc" -eq 0 ] || return 1
  push_preview_commit_merged "${tip%%[[:space:]]*}"
}

# Does the target branch contain this pipeline's commit? $1: the source
# branch's current commit. If the branch has moved on, it serves newer work.
push_preview_commit_merged() {
  local target="${CI_MERGE_REQUEST_TARGET_BRANCH_NAME:-}"
  # Set in merged results pipelines only, where CI_COMMIT_SHA is a merge commit
  # GitLab made up.
  local head="${CI_MERGE_REQUEST_SOURCE_BRANCH_SHA:-${CI_COMMIT_SHA:-}}"
  local base="${CI_MERGE_REQUEST_DIFF_BASE_SHA:-}"
  [ -n "$target" ] && [ -n "$head" ] && [ "$1" = "$head" ] || return 1
  # A branch without commits of its own stands on an old target commit. That is
  # a branch nobody has worked on yet, not a merged one.
  [ -n "$base" ] && [ "$base" != "$head" ] || return 1

  # CI's checkout is shallow, and the runner keeps it between jobs: history cut
  # there makes a merged commit look unmerged. Read the target's whole history,
  # commits only, into a throwaway repository instead.
  local tmp rc=0
  tmp="$(mktemp -d)" || return 1
  git init -q --bare "$tmp" 2>/dev/null \
    && git --git-dir="$tmp" fetch -q --no-tags --filter=tree:0 "$CI_REPOSITORY_URL" "refs/heads/${target}" 2>/dev/null \
    && git --git-dir="$tmp" merge-base --is-ancestor "$head" FETCH_HEAD 2>/dev/null || rc=1
  rm -rf "$tmp"
  return "$rc"
}
