#!/usr/bin/env bash
# Unit tests: no preview for a merge request that is already merged or closed.
# The guard must answer "deploy" for an open merge request and for any error.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
mkdir -p "$WORKDIR/bin" "$WORKDIR/home"
export HOME="$WORKDIR/home"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com

FORGE="$WORKDIR/forge"
git init -q -b main "$FORGE"
git -C "$FORGE" config uploadpack.allowFilter true
# commits <count> <subject>: add commits to the forge's current branch.
commits() {
  local i
  for ((i = 0; i < $1; i++)); do git -C "$FORGE" commit -q --allow-empty -m "$2 $i"; done
}
commits 30 before
BASE="$(git -C "$FORGE" rev-parse HEAD)"
for branch in merged open moved; do
  git -C "$FORGE" checkout -q -b "$branch" "$BASE"
  commits 2 "$branch"
done
git -C "$FORGE" branch untouched "$BASE"
MOVED_FROM="$(git -C "$FORGE" rev-parse moved)"
git -C "$FORGE" checkout -q main
git -C "$FORGE" merge -q --no-ff -m "Merge merged" merged
git -C "$FORGE" merge -q --no-ff -m "Merge moved" moved
commits 30 after
git -C "$FORGE" checkout -q moved
commits 1 newer
git -C "$FORGE" checkout -q main

# mr <source branch> [commit]: the job of a merge request pipeline, in the
# 20-commit checkout GitLab's runner makes.
mr() {
  export CI_MERGE_REQUEST_SOURCE_BRANCH_NAME="$1" CI_MERGE_REQUEST_TARGET_BRANCH_NAME=main
  export CI_MERGE_REQUEST_SOURCE_PROJECT_ID=7 CI_PROJECT_ID=7
  export CI_REPOSITORY_URL="file://$FORGE" CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE"
  export CI_MERGE_REQUEST_SOURCE_BRANCH_SHA=""
  CI_COMMIT_SHA="${2:-$(git -C "$FORGE" rev-parse -q --verify "$1" || echo "$BASE")}"
  export CI_COMMIT_SHA
  export CI_PROJECT_DIR="$WORKDIR/checkout"
  rm -rf "$CI_PROJECT_DIR"
  git clone -q --depth 20 --no-single-branch "file://$FORGE" "$CI_PROJECT_DIR"
}

gone() {
  (
    cd "$CI_PROJECT_DIR"
    # shellcheck source=ci/lib/preview-mr.sh
    . "$ROOT/ci/lib/preview-mr.sh"
    push_preview_mr_gone
  )
}

mr deleted
gone || fail "a missing source branch means the merge request is done"
echo "ok: source branch deleted"

mr merged
[ "$(git -C "$CI_PROJECT_DIR" rev-parse --is-shallow-repository)" = true ] || fail "the checkout should be shallow"
if git -C "$CI_PROJECT_DIR" merge-base --is-ancestor "$CI_COMMIT_SHA" origin/main; then
  fail "the merge should lie outside the shallow checkout, or this proves nothing"
fi
gone || fail "a merged commit means the merge request is done, though the branch was kept"
echo "ok: merged with the branch kept, 30 commits ago, from a shallow checkout"

mr merged "$(git -C "$FORGE" rev-parse main)"
export CI_MERGE_REQUEST_SOURCE_BRANCH_SHA
CI_MERGE_REQUEST_SOURCE_BRANCH_SHA="$(git -C "$FORGE" rev-parse merged)"
gone || fail "a merged results pipeline should be judged by its source commit"
echo "ok: merged results pipeline"

mr open
if gone; then fail "commits outside the target branch still deploy"; fi
echo "ok: open merge request"

mr untouched
CI_MERGE_REQUEST_DIFF_BASE_SHA="$BASE"
if gone; then fail "a branch without commits of its own is not merged"; fi
CI_MERGE_REQUEST_DIFF_BASE_SHA=""
if gone; then fail "a branch whose base is unknown is not merged"; fi
echo "ok: fresh branch on an older target commit"

mr moved "$MOVED_FROM"
if gone; then fail "a branch with newer commits belongs to newer work"; fi
echo "ok: branch reused after its merge"

mr merged
CI_PROJECT_ID=8
if gone; then fail "a fork's merge request cannot be judged"; fi
mr merged
CI_REPOSITORY_URL="file://$WORKDIR/nowhere"
if gone; then fail "an unreachable GitLab must not stop a preview"; fi
mr merged
CI_MERGE_REQUEST_TARGET_BRANCH_NAME=absent
if gone; then fail "a target branch that cannot be fetched must not stop a preview"; fi
echo "ok: errors deploy"

# The job scripts, with the cluster and the deploy itself replaced.
cat >"$WORKDIR/bin/kubectl" <<KUBE
#!/usr/bin/env bash
echo "kubectl \$*" >>"$WORKDIR/kubectl.log"
[ "\$1" != get ] || [[ "\$2" != s3bucket.* ]]
KUBE
# The provisioner: every request succeeds.
cat >"$WORKDIR/bin/curl" <<CURL
#!/usr/bin/env bash
echo "curl \$*" >>"$WORKDIR/curl.log"
while [ \$# -gt 0 ]; do [ "\$1" != -o ] || out="\$2"; shift; done
echo '{"kubeconfig":"apiVersion: v1"}' >"\$out"
printf 200
CURL
printf '#!/usr/bin/env bash\nexit 1\n' >"$WORKDIR/bin/nix"
printf '#!/usr/bin/env bash\necho deployed >>"%s"\n' "$WORKDIR/deploy.log" >"$WORKDIR/bin/deploy"
chmod +x "$WORKDIR/bin/kubectl" "$WORKDIR/bin/nix" "$WORKDIR/bin/deploy" "$WORKDIR/bin/curl"
run_job() {
  : >"$WORKDIR/kubectl.log"
  : >"$WORKDIR/curl.log"
  : >"$WORKDIR/deploy.log"
  (
    cd "$CI_PROJECT_DIR"
    PATH="$WORKDIR/bin:$PATH" PUSH_PROVISION_URL=http://provisioner.test PUSH_PROVISION_TOKEN=token-123456789 PUSH_FLAKE="$ROOT" \
      PUSH_SCRIPT="$WORKDIR/bin/deploy" DEPLOY_NIX=deploy.nix PUSH_PREVIEW=1 \
      PUSH_APP_NAME=app-rev-branch PUSH_APP_TYPE=dockerfile \
      bash "$ROOT/ci/$1"
  ) >"$WORKDIR/job.log" 2>&1
}

mr merged
run_job run-deploy.sh || fail "the skipped deploy should be green: $(cat "$WORKDIR/job.log")"
[ ! -s "$WORKDIR/deploy.log" ] || fail "a merged merge request should not deploy a preview"
[ -f "$CI_PROJECT_DIR/push-environment.env" ] || fail "the skipped deploy should still write its dotenv"
run_job run-wait.sh || fail "the wait job should tear down: $(cat "$WORKDIR/job.log")"
grep -q /v1/preview/remove "$WORKDIR/curl.log" \
  || fail "the wait job should delete the preview of a merged merge request"
echo "ok: merged: deploy skips, wait tears down"

mr open
run_job run-deploy.sh || fail "an open merge request should deploy: $(cat "$WORKDIR/job.log")"
[ -s "$WORKDIR/deploy.log" ] || fail "an open merge request should deploy its preview"
run_job run-wait.sh || true
if grep -q ' delete ' "$WORKDIR/kubectl.log" || grep -q /v1/preview/remove "$WORKDIR/curl.log"; then
  fail "the wait job must not remove an open merge request's preview"
fi
echo "ok: open: deploy runs, wait removes nothing"

template="$ROOT/templates/deploy/template.yml"
retried="$(awk '/^[^ #]/ { job = $1 } $1 == "-" && $2 == "script_failure" { print job }' "$template")"
[ "$retried" = ".push:stop-review:" ] || fail "only the stop job retries a failed script, got: ${retried:-none}"
users="$(awk '/^[^ #]/ { job = $1 } $NF == ".push:stop-review" { print job }' "$template")"
[ "$users" = "stop_review:" ] || fail "only stop_review builds on the stop template, got: ${users:-none}"
echo "ok: only stop_review retries a failed script"

echo "All merge request preview tests passed."
