#!/usr/bin/env bash
# Unit tests: ci/deploy.sh applies, waits, then deletes what left deploy.nix, in
# that order, and a prune that fails ends the job with its own exit code after
# everything else. Fake nix and kubectl; the manifest is the real one of a
# static app.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
CLUSTER="$WORKDIR/cluster"
mkdir -p "$WORKDIR/bin" "$CLUSTER"

# The manifest of test/fixtures/static-deploy.nix, built before nix is faked.
MANIFEST="$(nix build --impure --no-link --print-out-paths --expr "
  let push = builtins.getFlake \"${ROOT}\";
  in push.lib.x86_64-linux.mkDeployNixWithRootDomain {
    deployNix = /. + \"${ROOT#/}/test/fixtures/static-deploy.nix\";
    rootDomain = \"example.com\";
  }")"
jq -e '.items[] | select(.kind == "S3Bucket")' "$MANIFEST" >/dev/null || fail "the fixture should make an S3Bucket"

cat >"$WORKDIR/bin/nix" <<EOF
#!/usr/bin/env bash
if [ "\$1" = eval ]; then
  printf '%s\n' '{"name":"static","type":"static","components":{},"dockerfile":"Dockerfile","staticPaths":[],"staticRoot":"","buildCommand":"","buildPackages":["bun"],"env":{},"corsEnable":false,"staticUpload":false}'
  exit 0
fi
if [ "\$1" = build ]; then
  out=""
  prev=""
  for arg in "\$@"; do
    if [ "\$prev" = -o ]; then out="\$arg"; fi
    prev="\$arg"
  done
  [ -n "\$out" ] || exit 1
  ln -s "$MANIFEST" "\$out"
fi
exit 0
EOF
ln -s "$ROOT/test/lib/fake-kubectl.sh" "$WORKDIR/bin/kubectl"
for tool in podman ssh curl; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$WORKDIR/bin/$tool"
done
chmod +x "$WORKDIR/bin/"*
printf 'apiVersion: v1\nkind: Config\n' >"$WORKDIR/scoped.kubeconfig"
export FAKE_CLUSTER="$CLUSTER" FAKE_KUBECTL_LOG="$WORKDIR/kubectl.log"

LABEL="push.slopkit.dev/app-name"

# A Secret that an earlier deploy made, labelled and applied, and not in the manifest.
reset() {
  rm -rf "$CLUSTER"
  mkdir -p "$CLUSTER/static"
  : >"$FAKE_KUBECTL_LOG"
  jq -n --arg l "$LABEL" '{apiVersion: "v1", kind: "Secret", metadata: {name: "old-env", namespace: "static",
    labels: {($l): "static"}, annotations: {"kubectl.kubernetes.io/last-applied-configuration": "{}"}}}' \
    >"$CLUSTER/static/Secret~old-env.json"
}

# deploy [VAR=value ...]: the exit status is in STATUS, the output in out and err.
deploy() {
  local rc=0
  env -u PUSH_PRUNE -u CI_COMMIT_BRANCH -u CI_DEFAULT_BRANCH -u PUSH_PREVIEW -u KUBECONFIG \
    -u CI_REGISTRY -u CI_REGISTRY_PASSWORD -u CI_REGISTRY_USER -u VM_HOST -u DEPLOY_HOST -u PUSH_CLONE_DIR \
    -u PUSH_PROVISION_URL -u PUSH_PROVISION_TOKEN -u PUSH_DEPLOY_KUBECONFIG_STATIC \
    PATH="$WORKDIR/bin:$PATH" PUSH_FLAKE="$ROOT" CI_PROJECT_DIR="$WORKDIR" \
    CI_COMMIT_BRANCH=main CI_DEFAULT_BRANCH=main PUSH_DEPLOY_KUBECONFIG="$WORKDIR/scoped.kubeconfig" \
    "$@" bash "$ROOT/ci/deploy.sh" test/fixtures/static-deploy.nix >"$WORKDIR/out" 2>"$WORKDIR/err" || rc=$?
  STATUS="$rc"
}

# The line of the first kubectl call that starts with $1.
first_call() { grep -n -m1 "^kubectl $1" "$FAKE_KUBECTL_LOG" | cut -d: -f1 || true; }

SELECTOR="kubectl get deployments.apps,services,configmaps,secrets,ingresses.networking.k8s.io,middlewares.traefik.io -n static -l $LABEL=static -o json"

reset
deploy
[ "$STATUS" -eq 0 ] || fail "a deploy should succeed: $(cat "$WORKDIR/err")"
[ ! -f "$CLUSTER/static/Secret~old-env.json" ] || fail "a Secret that left deploy.nix should be deleted"
grep -Fq "pruned Secret/old-env" "$WORKDIR/out" || fail "the log should name the deleted Secret: $(cat "$WORKDIR/out")"
apply="$(first_call apply)"
wait="$(first_call wait)"
list="$(first_call 'get deployments.apps')"
delete="$(first_call delete)"
[ -n "$apply" ] && [ -n "$wait" ] && [ -n "$list" ] && [ -n "$delete" ] \
  || fail "the deploy should apply, wait, list and delete: $(cat "$FAKE_KUBECTL_LOG")"
[ "$apply" -lt "$wait" ] && [ "$wait" -lt "$list" ] && [ "$list" -lt "$delete" ] \
  || fail "the order should be apply, wait, list, delete: $(cat "$FAKE_KUBECTL_LOG")"
grep -Fxq "$SELECTOR" "$FAKE_KUBECTL_LOG" || fail "the list should name the kinds and the label: $(cat "$FAKE_KUBECTL_LOG")"
if [ "$(grep -c '^kubectl delete' "$FAKE_KUBECTL_LOG")" -ne 1 ]; then
  fail "only the Secret should be deleted: $(cat "$FAKE_KUBECTL_LOG")"
fi
echo "ok: a deploy applies, waits for the rollout, lists by label and only then deletes"

# A deploy that fails to apply gets nowhere near a delete.
reset
touch "$CLUSTER/_fail_apply"
deploy
[ "$STATUS" -ne 0 ] || fail "a deploy that cannot apply should fail"
[ "$STATUS" -ne 75 ] || fail "a failed apply must not look like a failed prune"
[ -f "$CLUSTER/static/Secret~old-env.json" ] || fail "nothing is deleted when the apply failed"
if grep -qE '^kubectl (wait|get|delete)' "$FAKE_KUBECTL_LOG"; then
  fail "a failed apply must not wait, list or delete: $(cat "$FAKE_KUBECTL_LOG")"
fi
echo "ok: a deploy whose apply failed does not wait, list or delete"

# A rollout that is not ready: the deploy is as green as before, nothing is deleted.
reset
echo 1 >"$CLUSTER/_wait_rc"
deploy
[ "$STATUS" -eq 0 ] || fail "a rollout that is not ready must not fail the deploy job: $(cat "$WORKDIR/err")"
[ -f "$CLUSTER/static/Secret~old-env.json" ] || fail "nothing is deleted before the rollout is ready"
grep -Fq "NOT PRUNING" "$WORKDIR/err" || fail "the log should say that nothing is pruned: $(cat "$WORKDIR/err")"
if grep -qE '^kubectl (get deployments.apps|delete)' "$FAKE_KUBECTL_LOG"; then
  fail "nothing may be listed or deleted before the rollout is ready"
fi
echo "ok: a rollout that is not ready prunes nothing and leaves the job green"

# A prune that fails: everything else is done, then the job ends with its own code.
reset
touch "$CLUSTER/_fail_get"
deploy
[ "$STATUS" -eq 75 ] || fail "a failed prune should end the job with 75, got $STATUS: $(cat "$WORKDIR/err")"
grep -Fq "PRUNE FAILED" "$WORKDIR/err" || fail "a failed prune should be loud: $(cat "$WORKDIR/err")"
grep -Fq "=== Deployment complete: static ===" "$WORKDIR/out" || fail "the deploy should be complete before the job ends orange"
[ -f "$CLUSTER/static/Secret~old-env.json" ] || fail "nothing is deleted when the list failed"
echo "ok: a failed prune ends the job with exit code 75 after the deploy is complete"

# The switch: a typo deletes nothing and is loud; off and dry-run say so.
reset
deploy PUSH_PRUNE=dryrun
[ "$STATUS" -eq 75 ] || fail "an unknown PUSH_PRUNE should end the job with 75, got $STATUS"
[ -f "$CLUSTER/static/Secret~old-env.json" ] || fail "an unknown PUSH_PRUNE must not delete"
if grep -qE '^kubectl (get deployments.apps|delete)' "$FAKE_KUBECTL_LOG"; then fail "an unknown PUSH_PRUNE must not list or delete"; fi
reset
deploy PUSH_PRUNE=OFF
[ "$STATUS" -eq 0 ] || fail "PUSH_PRUNE=OFF should leave the job green: $(cat "$WORKDIR/err")"
[ -f "$CLUSTER/static/Secret~old-env.json" ] || fail "PUSH_PRUNE=OFF must not delete"
if grep -qE '^kubectl (wait|get deployments.apps|delete)' "$FAKE_KUBECTL_LOG"; then fail "PUSH_PRUNE=OFF must not wait, list or delete"; fi
echo "ok: PUSH_PRUNE: a typo deletes nothing and is loud, off removes nothing"

echo "All deploy prune tests passed."
