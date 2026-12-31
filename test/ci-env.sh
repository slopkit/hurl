#!/usr/bin/env bash
# Unit tests: GitLab's and Pile's variables mean the same to the deploy
# (ci/lib/ci-env.sh), and ci/run-pile.sh prepares what a shell runner has.
set -euo pipefail

# Only what a test names counts, also when these tests run in CI themselves: a
# runner sets a registry, a container runtime and more.
if [ -z "${CI_ENV_TEST_ALONE:-}" ]; then
  exec env -i CI_ENV_TEST_ALONE=1 PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" bash "${BASH_SOURCE[0]}"
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_eq() {
  [ "$2" = "$3" ] || fail "$1: got $(printf %q "$2") want $(printf %q "$3")"
  echo "ok: $1"
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

# A stand-in for Pile's git: file://<work>/pile/acme/tools/Shop.git
git_() { git -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false -c tag.gpgsign=false "$@"; }
repo="$WORKDIR/pile/acme/tools/Shop.git"
mkdir -p "$(dirname "$repo")"
git init -q --bare -b trunk "$repo"
git init -q -b trunk "$WORKDIR/src"
git_ -C "$WORKDIR/src" commit -q --allow-empty -m one
git -C "$WORKDIR/src" push -q "$repo" HEAD:refs/heads/trunk HEAD:refs/heads/fix HEAD:refs/heads/both HEAD:refs/tags/both HEAD:refs/tags/v1

# shellcheck source=ci/lib/ci-env.sh
. "$ROOT/ci/lib/ci-env.sh"

for f in ci_branch ci_default_branch ci_commit ci_commit_short ci_environment ci_nix_access_token ci_registry ci_registry_image ci_registry_password; do
  assert_eq "outside of CI: $f says nothing" "$($f)" ""
done

gitlab() {
  env CI_COMMIT_BRANCH=main CI_DEFAULT_BRANCH=main CI_COMMIT_SHA=0123456789abcdef CI_COMMIT_SHORT_SHA=01234567 \
    CI_COMMIT_REF_SLUG=my-branch CI_ENVIRONMENT_NAME=review/my-branch CI_SERVER_HOST=git.example.com CI_JOB_TOKEN=job \
    CI_REGISTRY=reg.example.com CI_REGISTRY_IMAGE=reg.example.com/acme/shop CI_REGISTRY_PASSWORD=pw \
    bash -euo pipefail -c '. "$0"; "$@"' "$ROOT/ci/lib/ci-env.sh" "$@"
}
assert_eq "GitLab: branch" "$(gitlab ci_branch)" main
assert_eq "GitLab: short commit" "$(gitlab ci_commit_short)" 01234567
assert_eq "GitLab: preview" "$(gitlab ci_preview_slug)" my-branch
assert_eq "GitLab: Nix signs in with the job token" "$(gitlab ci_nix_access_token)" git.example.com=job
assert_eq "GitLab: images" "$(gitlab ci_registry_image)" reg.example.com/acme/shop
assert_eq "GitLab: registry user" "$(gitlab ci_registry_user)" gitlab-ci-token

pile_env=(PILE=true "PILE_URL=file://$WORKDIR/pile" PILE_ORG=acme PILE_REPO=tools/Shop PILE_TOKEN=run-token
  PILE_COMMIT=0123456789abcdef PILE_BRANCH=trunk)
pile() {
  env "${pile_env[@]}" "${with[@]}" bash -euo pipefail -c '. "$0"; "$@"' "$ROOT/ci/lib/ci-env.sh" "$@"
}
with=()
assert_eq "Pile: branch" "$(pile ci_branch)" trunk
assert_eq "Pile: default branch" "$(pile ci_default_branch)" trunk
assert_eq "Pile: short commit" "$(pile ci_commit_short)" 01234567
assert_eq "Pile: Nix needs no token" "$(pile ci_nix_access_token)" ""
assert_eq "Pile: registry user" "$(pile ci_registry_user)" pile
assert_eq "Pile: registry password" "$(pile ci_registry_password)" run-token
with=(PILE_URL=https://pile.example.com)
assert_eq "Pile: images have small letters" "$(pile ci_registry_image)" pile.example.com/acme/tools/shop
with=(PILE_BRANCH=v1)
assert_eq "Pile: a tag is no branch" "$(pile ci_branch)" ""
with=(PILE_BRANCH=both)
assert_eq "Pile: a tag called like a branch is no branch" "$(pile ci_branch)" ""
with=(PILE_BRANCH=trunk PILE_REPO=gone)
assert_eq "Pile: no answer from git is no branch" "$(pile ci_branch 2>/dev/null)" ""
with=(PILE_ENVIRONMENT=review/shop/fix-cart)
assert_eq "Pile: preview from the environment" "$(pile ci_preview_slug)" fix-cart
with=(PILE_ENVIRONMENT=review/thread-fix-cart-0a1b2c3d)
assert_eq "Pile: a Thread's preview is named after its title" "$(pile ci_preview_slug)" fix-cart-0a1b2c3d
with=(PILE_ENVIRONMENT=review/a-long-branch-name-that-says-one)
one="$(pile ci_preview_slug)"
with=(PILE_ENVIRONMENT=review/a-long-branch-name-that-says-two)
two="$(pile ci_preview_slug)"
[ "$one" != "$two" ] && [ "${#one}" -le 24 ] || fail "long names share the preview $one"
echo "ok: Pile: long names keep previews apart"
with=(PILE_OUTPUT="$WORKDIR/output")
pile ci_report_url https://shop.example.com
assert_eq "Pile: address of the preview" "$(cat "$WORKDIR/output")" url=https://shop.example.com

# Signing in to push an image: the run's token, not the cluster's pull token.
login() {
  printf '#!/bin/sh\nshift\necho "$* $(cat)"\n' >"$WORKDIR/runtime"
  chmod +x "$WORKDIR/runtime"
  env "$@" HOME="$WORKDIR" TMPDIR="$WORKDIR" CONTAINER_RUNTIME="$WORKDIR/runtime" REGISTRY_PULL_USER=reader REGISTRY_PULL_PASSWORD=read-only \
    bash -c '. "$0"; login_container_registry' "$ROOT/ci/registry-login.sh" | tail -n 1
}
assert_eq "Pile: images are pushed as the run" "$(login "${pile_env[@]}" PILE_URL=https://pile.example.com)" \
  "-u pile --password-stdin pile.example.com run-token"
assert_eq "Pile: another registry never gets the run's token" \
  "$(login "${pile_env[@]}" PILE_URL=https://pile.example.com DOCKER_REGISTRY=ghcr.io/acme)" "-u reader --password-stdin ghcr.io read-only"
assert_eq "GitLab: images are pushed as before" "$(login CI_REGISTRY=reg.example.com CI_REGISTRY_PASSWORD=job)" \
  "-u reader --password-stdin reg.example.com read-only"

# The guard in deploy.sh: refused before anything is evaluated.
deploy() {
  env "${pile_env[@]}" "$@" PUSH_FLAKE="$ROOT" PATH="$WORKDIR/bin:$PATH" \
    bash "$ROOT/ci/deploy.sh" "$ROOT/test/fixtures/static-deploy.nix" >"$WORKDIR/out" 2>&1
}
mkdir "$WORKDIR/bin"
printf '#!/bin/sh\necho reached-nix >&2\nexit 1\n' >"$WORKDIR/bin/nix"
chmod +x "$WORKDIR/bin/nix"
for case in PILE_BRANCH=fix PILE_BRANCH=v1 PILE_ENVIRONMENT=preview/fix\ PILE_BRANCH=fix; do
  # shellcheck disable=SC2086
  if deploy $case; then fail "$case deployed to production"; fi
  grep -Fq "refusing to deploy" "$WORKDIR/out" || fail "$case: no refusal in: $(cat "$WORKDIR/out")"
done
echo "ok: Pile: only the default branch deploys to production"
for case in PILE_BRANCH=trunk "PILE_BRANCH=fix PILE_ENVIRONMENT=review/fix"; do
  # shellcheck disable=SC2086
  deploy $case || :
  grep -Fq reached-nix "$WORKDIR/out" || fail "$case was refused: $(cat "$WORKDIR/out")"
done
echo "ok: Pile: the default branch and previews deploy"

# run-pile.sh: secrets become files, deploy waits, stop stops.
tree="$WORKDIR/push"
mkdir -p "$tree/ci"
cp "$ROOT/ci/run-pile.sh" "$ROOT/ci/apply-manifests.sh" "$tree/ci/"
for script in run-deploy run-wait run-stop-preview; do
  # shellcheck disable=SC2016
  printf '#!/bin/sh\necho "%s $(cat "$DEPLOY_KUBECONFIG") $(cat "$SIGN_KEY") $CONTAINER_RUNTIME $PLAIN"\n' "$script" >"$tree/ci/$script.sh"
done
printf '#!/bin/sh\n[ "$1" != eval ] || echo /nix/store/nixpkgs\n' >"$WORKDIR/bin/nix"
run_pile() {
  env HOME="$WORKDIR/home" XDG_CONFIG_HOME= DEPLOY_KUBECONFIG="apiVersion: v1" SIGN_KEY=key PLAIN=plain PUSH_SECRET_FILES=SIGN_KEY PATH="$WORKDIR/bin:$PATH" \
    bash "$tree/ci/run-pile.sh" "$@"
}
assert_eq "run-pile.sh deploy" "$(run_pile deploy)" \
  $'run-deploy apiVersion: v1 key /pile/in/bin/pile-buildah plain\nrun-wait apiVersion: v1 key /pile/in/bin/pile-buildah plain'
# A deploy that is good but could not prune ends with 75: the wait still runs and
# the Check ends with that code. Any other failure stops before the wait.
printf '#!/bin/sh\necho run-deploy; exit 75\n' >"$tree/ci/run-deploy.sh"
rc=0
out="$(run_pile deploy)" || rc=$?
assert_eq "run-pile.sh deploy after a failed prune" "$out" $'run-deploy\nrun-wait apiVersion: v1 key /pile/in/bin/pile-buildah plain'
assert_eq "run-pile.sh ends with the code of the failed prune" "$rc" 75
printf '#!/bin/sh\necho run-deploy; exit 3\n' >"$tree/ci/run-deploy.sh"
rc=0
out="$(run_pile deploy)" || rc=$?
assert_eq "run-pile.sh stops at a deploy that failed" "$out" "run-deploy"
assert_eq "run-pile.sh ends with the code of the failed deploy" "$rc" 3
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "run-deploy $(cat "$DEPLOY_KUBECONFIG") $(cat "$SIGN_KEY") $CONTAINER_RUNTIME $PLAIN"\n' >"$tree/ci/run-deploy.sh"
assert_eq "short image names are Docker Hub's" "$(cat "$WORKDIR/home/.config/containers/registries.conf")" 'unqualified-search-registries = ["docker.io"]'
assert_eq "run-pile.sh stop" "$(run_pile stop)" "run-stop-preview apiVersion: v1 key /pile/in/bin/pile-buildah plain"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "sleep=$PUSH_PREVIEW_SLEEP"\n' >"$tree/ci/run-stop-preview.sh"
assert_eq "run-pile.sh sleep" "$(run_pile sleep)" "sleep=1"
assert_eq "run-pile.sh stop is no sleep" "$(run_pile stop)" "sleep="

# The key of a preview: the project's own, or the provisioner's.
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "$1 own=${PUSH_PREVIEW_KUBECONFIG:+yes} url=$PUSH_PROVISION_URL token=$PUSH_PROVISION_TOKEN"\n' >"$tree/ci/run-stop-preview.sh"
own_key() { env HOME="$WORKDIR/home" PATH="$WORKDIR/bin:$PATH" PUSH_PROVISION_URL=http://provisioner PUSH_PROVISION_TOKEN=t "$@" bash "$tree/ci/run-pile.sh" stop; }
assert_eq "a kubeconfig goes before the provisioner" "$(own_key DEPLOY_KUBECONFIG=key)" " own=yes url=http://provisioner token=t"
assert_eq "without a kubeconfig the provisioner is asked" "$(own_key DEPLOY_KUBECONFIG=)" " own= url=http://provisioner token=t"

# The shared Check hands on a kubeconfig that is there, and lives without one.
command_of() { sed -n 's/^\(DEPLOY_KUBECONFIG=.*\) bash .*/\1/p' "$ROOT/.pile/shared/preview.toml" | sort -u | sed "s/{{input.kubeconfig}}/$1/"; }
assert_eq "preview.toml: run, sleep and stop take the same" "$(command_of X | wc -l)" 1
assert_eq "preview.toml: a kubeconfig" "$(KEY=value bash -euc "$(command_of KEY); echo \"\$DEPLOY_KUBECONFIG\"")" value
assert_eq "preview.toml: none" "$(bash -euc "$(command_of ""); echo \"[\$DEPLOY_KUBECONFIG]\"")" "[]"

if run_pile destroy 2>/dev/null; then fail "run-pile.sh took an unknown word"; fi

echo "All ci-env tests passed."
