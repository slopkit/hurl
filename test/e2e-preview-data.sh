#!/usr/bin/env bash
# Previews with a copy of live data, in the VM that ./test/e2e.sh leaves
# running: real k3s, real volumes and the real db-operator, which the unit test
# (preview-data.sh) only stands in for.
#
#   DEPLOY_NIX=apps/example-data/deploy.nix ./test/e2e.sh && ./test/e2e-preview-data.sh
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export DEPLOY_NIX=apps/example-data/deploy.nix
# shellcheck source=test/lib/common.sh
source "$TEST_DIR/lib/common.sh"
export_deploy_env
cd "$REPO_ROOT"
# shellcheck source=ci/preview.sh
. "$REPO_ROOT/ci/preview.sh"

APP=example-data
SLUG=copy
PREVIEW="$(push_preview_app_name "$APP" "$SLUG" 63)"
OUTPUTS="$(mktemp)"
# The buckets answer only inside the VM's cluster, and a stop empties one.
S3_PORT=13900
ssh_cmd -N -L "$S3_PORT:10.43.200.10:3900" root@127.0.0.1 </dev/null &
TUNNEL=$!
trap 'kill "$TUNNEL" 2>/dev/null || true; rm -f "$OUTPUTS" push-environment.env' EXIT

wait_for_provisioner
provision_e2e_app "$APP"
# It comes up last on a new VM, and a Database is refused until then.
for _ in $(seq 1 60); do
  remote_kubectl "kubectl wait --for=condition=Available deployment --all -n db-operator --timeout=10s" </dev/null >/dev/null 2>&1 && break
  sleep 5
done

env_for() {
  env -u APP_NAME -u CI_COMMIT_BRANCH -u CI_DEFAULT_BRANCH \
    PUSH_ROOT_DOMAIN=127.0.0.1.nip.io DOCKER_REGISTRY=push.local/apps CONTAINER_RUNTIME=podman \
    PUSH_FLAKE="$REPO_ROOT" PUSH_CLONE_DIR="$REPO_ROOT" PUSH_PROVISION_URL="$PROVISION_URL" \
    PUSH_S3_ENDPOINT="http://127.0.0.1:$S3_PORT" GIT_COMMIT=e2e PUSH_PROVISION_TOKEN_EXAMPLE_DATA="e2e-token-$APP" "$@"
}

live() {
  env_for PUSH_ALLOW_NON_DEFAULT_BRANCH=1 PUSH_DEPLOY_KUBECONFIG="$STATE_DIR/kubeconfig-$APP" \
    bash -c 'bash ci/run-deploy.sh && bash ci/run-wait.sh'
}
preview() {
  : >"$OUTPUTS"
  env_for PUSH_PREVIEW=1 CI_COMMIT_REF_SLUG="$SLUG" PILE_OUTPUT="$OUTPUTS" "$@" \
    bash -c 'bash ci/run-deploy.sh && bash ci/run-wait.sh'
}
stop() { env_for PUSH_PREVIEW=1 CI_COMMIT_REF_SLUG="$SLUG" "$@" bash ci/run-stop-preview.sh; }
copied_at() { sed -n 's/^data_copied_at=//p' "$OUTPUTS"; }

# One visit: "<postgres> <volume>", how often each has counted one.
visit() {
  local page i
  for i in $(seq 1 60); do
    page="$(curl -fsS "http://$1.127.0.0.1.nip.io:${VM_HTTP_PORT:-18080}/" 2>/dev/null || true)"
    if [[ "$page" =~ postgres:\ ok\ \(visits=([0-9]+)\).*volume:\ ok\ \(visits=([0-9]+)\) ]]; then
      echo "${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
      return 0
    fi
    sleep 2
  done
  die "$1 does not answer as expected: '$page' (try $i)"
}
follows() { # <what> <before> <after>
  local a b c d
  read -r a b <<<"$2"
  read -r c d <<<"$3"
  [ "$c" = $((a + 1)) ] && [ "$d" = $((b + 1)) ] || die "$1: expected the visit after '$2', got '$3'"
  log "OK: $1 ($2 -> $3)"
}
postgres() { remote_kubectl "kubectl exec -n databases postgresql-0 -- psql -U postgres -XAtc \"$1\"" </dev/null; }

stop >/dev/null 2>&1 || true # what a run that failed left
log "Live, with a few visits"
live
for _ in 1 2 3 4; do was="$(visit "$APP")"; done

log "The preview begins where live is"
preview
[[ "$(copied_at)" == 20*T*Z ]] || die "the deploy did not say when it copied: '$(copied_at)'"
first="$(copied_at)"
at="$(visit "$PREVIEW")"
follows "a new preview has the live data" "$was" "$at"
follows "live does not have the preview's visit" "$was" "$(visit "$APP")"

log "A new version keeps the preview's data"
preview
[ "$(copied_at)" = "$first" ] || die "a second deploy copied again"
now="$(visit "$PREVIEW")"
follows "a second deploy keeps the data" "$at" "$now"

log "Sleep and wake"
stop PUSH_PREVIEW_SLEEP=1
running="$(remote_kubectl "kubectl get deployments -n $PREVIEW -o jsonpath='{.items[*].spec.replicas}'" </dev/null)"
[ "$running" = 0 ] || die "a preview that sleeps still runs: '$running'"
preview
at="$now"
now="$(visit "$PREVIEW")"
follows "waking keeps the data" "$at" "$now"

log "A fresh copy"
for _ in 1 2 3 4 5 6; do was="$(visit "$APP")"; done
preview PUSH_FRESH_DATA=1
[ "$(copied_at)" != "$first" ] || die "the fresh copy has the old time"
follows "a fresh copy has the live data of now" "$was" "$(visit "$PREVIEW")"
follows "live went on" "$was" "$(visit "$APP")"

log "The end leaves nothing"
stop
left="$(remote_kubectl "kubectl get pv -o name -l push.slopkit.dev/preview=$PREVIEW" </dev/null)"
[ -z "$left" ] || die "volumes stayed: $left"
left="$(remote_kubectl "kubectl get pv -o jsonpath='{.items[*].spec.claimRef.namespace}'" </dev/null | tr ' ' '\n' | grep -Fx "$PREVIEW" || true)"
[ -z "$left" ] || die "a volume of the preview stayed"
left="$(ssh_cmd root@127.0.0.1 "find / -xdev -maxdepth 7 -name 'push-copy_*' 2>/dev/null" </dev/null || true)"
[ -z "$left" ] || die "directories stayed: $left"
left="$(postgres "select datname from pg_database where datname like '%rev%' or datname like 'push-copy%' union all select rolname from pg_roles where rolname like '%rev%' or rolname like 'push-copy%'")"
[ -z "$left" ] || die "Postgres still has: $left"
visit "$APP" >/dev/null
log "Preview data e2e passed"
