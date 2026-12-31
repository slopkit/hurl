#!/usr/bin/env bash
# Entrypoint for a step in Pile, `run-pile.sh deploy`, `sleep` or `stop`:
# the GitLab jobs' scripts, with what a shell runner has there set up first.
# See crank/mod.ts and "Deploying from Pile" in docs/guide.md.
#
#   PUSH_SECRET_FILES  names of secrets that the app's build wants as files
set -euo pipefail

ci_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PUSH_FLAKE="$(dirname "$ci_dir")"
export PUSH_FLAKE PUSH_CLONE_DIR="$PUSH_FLAKE"
# shellcheck source=apply-manifests.sh
. "$ci_dir/apply-manifests.sh"
export CONTAINER_RUNTIME="${CONTAINER_RUNTIME:-/pile/in/bin/pile-buildah}"

# A step in Pile has no channel for `<nixpkgs>`, and `nixpkgs#…` would be whatever is
# newest today. Both are what Push itself is locked to.
nixpkgs="$(nix eval --impure --raw --expr "(builtins.getFlake \"$PUSH_FLAKE\").inputs.nixpkgs.outPath")"
export NIX_PATH="nixpkgs=$nixpkgs"
nix registry add nixpkgs "path:$nixpkgs"

# Dockerfiles say `FROM nginx`, which only means Docker Hub where this is set.
conf="${XDG_CONFIG_HOME:-$HOME/.config}/containers/registries.conf"
if [ ! -e "$conf" ]; then
  mkdir -p "$(dirname "$conf")"
  echo 'unqualified-search-registries = ["docker.io"]' >"$conf"
fi

# GitLab gives such a secret as a file, Pile as its value. /tmp is this step's
# own and goes with it.
for name in DEPLOY_KUBECONFIG ${PUSH_SECRET_FILES:-}; do
  value="$(printenv "$name" || true)"
  if [ -n "$value" ] && [ ! -f "$value" ]; then
    file="$(mktemp)"
    printf '%s\n' "$value" >"$file"
    export "$name=$file"
  fi
done

# deploy.sh takes the first for production and the second for a preview. Without
# a kubeconfig a preview's key comes from the provisioner at PUSH_PROVISION_URL.
export PUSH_DEPLOY_KUBECONFIG="${DEPLOY_KUBECONFIG:-}" PUSH_PREVIEW_KUBECONFIG="${DEPLOY_KUBECONFIG:-}"

case "${1:-}" in
  deploy)
    # A deploy that is good but could not delete what left deploy.nix ends with
    # PUSH_PRUNE_FAILED_EXIT. GitLab shows that job orange; a step can only be
    # red, so it goes on to the wait and fails after it.
    rc=0
    PUSH_IS_UP="$(mktemp -u)"
    export PUSH_IS_UP
    bash "$ci_dir/run-deploy.sh" || rc=$?
    if [ "$rc" -ne 0 ] && [ "$rc" -ne "$PUSH_PRUNE_FAILED_EXIT" ]; then
      exit "$rc"
    fi
    # In the same step, so the environment is up when the app is.
    [ -e "$PUSH_IS_UP" ] || bash "$ci_dir/run-wait.sh"
    exit "$rc"
    ;;
  sleep) PUSH_PREVIEW_SLEEP=1 exec bash "$ci_dir/run-stop-preview.sh" ;;
  stop) exec bash "$ci_dir/run-stop-preview.sh" ;;
  *)
    echo "Usage: run-pile.sh deploy|sleep|stop" >&2
    exit 2
    ;;
esac
