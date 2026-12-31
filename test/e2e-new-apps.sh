#!/usr/bin/env bash
# New apps for a server that signs its requests, in the VM that ./test/e2e.sh
# leaves running: a real cluster, where the unit test (new-apps.sh) has a
# stand-in. Makes the app `fresh`, deploys it with what came back, and removes it.
#
#   DEPLOY_NIX=apps/example/deploy.nix ./test/e2e.sh && ./test/e2e-new-apps.sh
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test/lib/common.sh
source "$TEST_DIR/lib/common.sh"
export_deploy_env
cd "$REPO_ROOT"

work="$(mktemp -d)"
trap 'rm -rf "$work" push-environment.env' EXIT
gone() { remote_kubectl kubectl delete namespace fresh fresh-rev-a --ignore-not-found </dev/null; }
gone

wait_for_provisioner
log "Asking for the app"
bash test/new-apps.sh new_apps_e2e "$work"
chmod 600 "$work"/*

kube() { kubectl --kubeconfig "$work/kubeconfig" "$@"; }
[ "$(kube auth can-i create deployments -n fresh)" = yes ] || die "the key cannot deploy"
for where in "secrets -n example" "secrets -n garage" "secrets -n default" "namespaces"; do
  # shellcheck disable=SC2086
  [ "$(kube auth can-i list $where 2>/dev/null)" = no ] || die "the key reads $where"
done
log "OK: the key opens its own namespace only"

cp -r apps/example "$work/app"
sed -i 's/name = "example"/name = "fresh"/' "$work/app/deploy.nix"
deploy() {
  env -u APP_NAME -u CI_COMMIT_BRANCH -u CI_DEFAULT_BRANCH \
    DEPLOY_NIX="$work/app/deploy.nix" PUSH_ROOT_DOMAIN=127.0.0.1.nip.io DOCKER_REGISTRY=push.local/apps/fresh \
    CONTAINER_RUNTIME=podman PUSH_FLAKE="$REPO_ROOT" PUSH_CLONE_DIR="$REPO_ROOT" GIT_COMMIT=e2e \
    PUSH_PROVISION_URL="$PROVISION_URL" PUSH_PROVISION_TOKEN="$(cat "$work/token")" "$@"
}
answers() {
  local page="" i
  for i in $(seq 1 60); do
    page="$(curl -fsS "http://$1.127.0.0.1.nip.io:${VM_HTTP_PORT:-18080}/" 2>/dev/null || true)"
    [[ "$page" != *"Hello from example"* ]] || return 0
    sleep 2
  done
  die "$1 does not answer: '$page' (try $i)"
}
# The registry does not exist, so the provisioner imports the image.
deploy PUSH_ALLOW_NON_DEFAULT_BRANCH=1 PUSH_DEPLOY_KUBECONFIG="$work/kubeconfig" \
  bash -c 'bash ci/run-deploy.sh && bash ci/run-wait.sh'
answers fresh
log "OK: the app is live with its new key"

deploy PUSH_PREVIEW=1 CI_COMMIT_REF_SLUG=a bash -c 'bash ci/run-deploy.sh && bash ci/run-wait.sh'
answers fresh-rev-a
deploy PUSH_PREVIEW=1 CI_COMMIT_REF_SLUG=a bash ci/run-stop-preview.sh
log "OK: its token makes and removes a preview"
gone
log "New apps test passed"
