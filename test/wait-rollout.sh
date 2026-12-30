#!/usr/bin/env bash
# Unit tests: wait-rollout waits on the resources listDeployApp describes.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=ci/wait-rollout.sh
. "$ROOT/ci/wait-rollout.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
mkdir -p "$WORKDIR/bin"

cat >"$WORKDIR/bin/kubectl" <<EOF
#!/usr/bin/env bash
echo "kubectl \$*" >>"$WORKDIR/logs"
if [ "\$1" = "rollout" ] && [ "\$2" = "status" ]; then
  exit 0
fi
if [ "\$1" = "wait" ]; then
  exit 0
fi
echo "unexpected kubectl \$*" >&2
exit 1
EOF
chmod +x "$WORKDIR/bin/kubectl"
export PATH="$WORKDIR/bin:$PATH"

run_wait() {
  : >"$WORKDIR/logs"
  wait_for_rollout "$@"
}

assert_log() {
  local label="$1"
  local pattern="$2"
  grep -Fq -- "$pattern" "$WORKDIR/logs" || fail "$label: missing '$pattern' in: $(tr '\n' ';' <"$WORKDIR/logs")"
  echo "ok: $label"
}

export PUSH_FLAKE="$ROOT"
# CI runs this suite with a job token; the renewal has its own tests below.
unset CI_REGISTRY_PASSWORD REGISTRY_PULL_USER REGISTRY_PULL_PASSWORD

run_wait "$ROOT/apps/example/deploy.nix"
assert_log "dockerfile app waits on its deployment" \
  "kubectl rollout status deployment/example -n example --timeout=180s"

run_wait "$ROOT/apps/example-web/deploy.nix"
assert_log "component frontend" \
  "kubectl rollout status deployment/frontend -n example-web --timeout=180s"
assert_log "component backend" \
  "kubectl rollout status deployment/backend -n example-web --timeout=180s"
if grep -Fq "deployment/example-web" "$WORKDIR/logs"; then
  fail "component app should not wait on deployment/example-web"
fi

run_wait "$ROOT/apps/example-static/deploy.nix"
assert_log "static S3 waits on S3Bucket ready" \
  "kubectl wait --for=jsonpath={.status.ready}=true s3bucket.s3.techtailors.net/example-static -n example-static --timeout=180s"
if grep -Fq "rollout status" "$WORKDIR/logs"; then
  fail "static S3 should not wait on a Deployment"
fi

run_wait "$ROOT/test/fixtures/static-nginx-deploy.nix"
assert_log "static-nginx waits on its deployment" \
  "kubectl rollout status deployment/static-nginx -n static-nginx --timeout=180s"

PUSH_PREVIEW=1 CI_COMMIT_REF_SLUG=feature-x run_wait "$ROOT/apps/example/deploy.nix"
assert_log "preview rewrites the single-process deployment" \
  "kubectl rollout status deployment/example-rev-feature-x -n example-rev-feature-x --timeout=180s"

PUSH_PREVIEW=1 CI_COMMIT_REF_SLUG=feature-x run_wait "$ROOT/apps/example-web/deploy.nix"
assert_log "preview keeps component deployment names" \
  "kubectl rollout status deployment/frontend -n example-web-rev-feature-x --timeout=180s"
assert_log "preview backend stays named backend" \
  "kubectl rollout status deployment/backend -n example-web-rev-feature-x --timeout=180s"

PUSH_ROLLOUT_TIMEOUT=60s run_wait "$ROOT/apps/example/deploy.nix"
assert_log "timeout is configurable" \
  "kubectl rollout status deployment/example -n example --timeout=60s"

# A pull secret written from the deploy job's token expires with that job. The
# wait renews it from its own token and restarts pods stuck pulling, but leaves
# a deploy-token secret alone.
cat >"$WORKDIR/bin/kubectl" <<EOF
#!/usr/bin/env bash
echo "kubectl \$*" >>"$WORKDIR/logs"
if [ "\$*" = "get pods -n example -o json" ]; then
  cat "$WORKDIR/pods.json"
fi
exit 0
EOF
chmod +x "$WORKDIR/bin/kubectl"
cat >"$WORKDIR/pods.json" <<'JSON'
{"items":[
 {"metadata":{"name":"example-1"},"status":{"containerStatuses":[{"state":{"waiting":{"reason":"ImagePullBackOff"}}}]}},
 {"metadata":{"name":"example-2"},"status":{"containerStatuses":[{"state":{"running":{}}}]}},
 {"metadata":{"name":"example-3"},"status":{"initContainerStatuses":[{"state":{"waiting":{"reason":"ErrImagePull"}}}]}}
]}
JSON
CI_REGISTRY=registry.example.test CI_REGISTRY_PASSWORD=job-token run_wait "$ROOT/apps/example/deploy.nix"
assert_log "job-token secret is rewritten" \
  "kubectl create secret docker-registry gitlab-registry --docker-server=registry.example.test"
assert_log "pods stuck pulling are restarted" \
  "kubectl delete pod -n example --wait=false example-1 example-3"
assert_log "the wait still runs" \
  "kubectl rollout status deployment/example -n example --timeout=180s"

CI_REGISTRY=registry.example.test CI_REGISTRY_PASSWORD=job-token REGISTRY_PULL_USER=deploy REGISTRY_PULL_PASSWORD=x \
  run_wait "$ROOT/apps/example/deploy.nix"
if grep -Eq "secret|delete pod" "$WORKDIR/logs"; then
  fail "a deploy-token pull secret should not be touched"
fi
echo "ok: a deploy-token pull secret is left alone"

# kubectl reports a stale progress deadline for a Deployment whose last rollout
# never became ready, even when the Deployment is Available now. The wait must
# pass when the controller observed the current generation and it is Available.
cat >"$WORKDIR/bin/kubectl" <<EOF
#!/usr/bin/env bash
echo "kubectl \$*" >>"$WORKDIR/logs"
case "\$*" in
  "rollout status deployment/example -n example --timeout=180s")
    echo 'error: deployment "example" exceeded its progress deadline' >&2
    exit 1
    ;;
  *jsonpath={.metadata.generation}*) echo 7 ;;
  *jsonpath={.status.observedGeneration}*) echo 7 ;;
  *jsonpath={.status.conditions*Available*}) echo True ;;
  *) echo "unexpected kubectl \$*" >&2; exit 1 ;;
esac
EOF
chmod +x "$WORKDIR/bin/kubectl"
if ! run_wait "$ROOT/apps/example/deploy.nix"; then
  fail "a stale progress deadline on an Available deployment should pass"
fi
echo "ok: stale progress deadline with an Available deployment passes"

# The CI entry point resolves a scoped credential and never reads an admin
# kubeconfig from the user's home or ambient KUBECONFIG.
mkdir -p "$WORKDIR/home/.kube"
printf 'clusters: [{cluster: {server: https://admin.example}}]\n' >"$WORKDIR/home/.kube/config"
printf 'apiVersion: v1\nkind: Config\n' >"$WORKDIR/scoped.kubeconfig"
cat >"$WORKDIR/bin/kubectl" <<EOF
#!/usr/bin/env bash
echo "kubectl \$*" >>"$WORKDIR/logs"
exit 0
EOF
chmod +x "$WORKDIR/bin/kubectl"
: >"$WORKDIR/logs"
if env -u PUSH_DEPLOY_KUBECONFIG -u PUSH_DEPLOY_KUBECONFIG_EXAMPLE \
  NIX_CONFIG='experimental-features = nix-command flakes' \
  HOME="$WORKDIR/home" KUBECONFIG="$WORKDIR/home/.kube/config" PUSH_FLAKE="$ROOT" \
  bash "$ROOT/ci/wait-rollout.sh" "$ROOT/apps/example/deploy.nix" >/dev/null 2>"$WORKDIR/err"; then
  fail "wait entry point must fail without a scoped credential"
fi
grep -q 'PUSH_DEPLOY_KUBECONFIG_EXAMPLE' "$WORKDIR/err" \
  || fail "wait failure should name the missing credential: $(cat "$WORKDIR/err")"
if [ -s "$WORKDIR/logs" ]; then
  fail "wait must not call kubectl without a scoped credential"
fi
: >"$WORKDIR/logs"
env -u KUBECONFIG PUSH_DEPLOY_KUBECONFIG="$WORKDIR/scoped.kubeconfig" \
  NIX_CONFIG='experimental-features = nix-command flakes' \
  HOME="$WORKDIR/home" PUSH_FLAKE="$ROOT" \
  bash "$ROOT/ci/wait-rollout.sh" "$ROOT/apps/example/deploy.nix" >/dev/null \
  || fail "wait entry point should use the scoped credential"
grep -q 'rollout status deployment/example -n example' "$WORKDIR/logs" \
  || fail "wait entry point should run kubectl with the scoped credential"
echo "ok: wait entry point requires and uses the scoped credential"

cat >"$WORKDIR/bin/kubectl" <<EOF
#!/usr/bin/env bash
echo "kubectl \$*" >>"$WORKDIR/logs"
exit 1
EOF
chmod +x "$WORKDIR/bin/kubectl"
if run_wait "$ROOT/apps/example/deploy.nix"; then
  fail "wait_for_rollout should fail when kubectl fails"
fi
echo "ok: kubectl failure fails the wait"

# deploy.sh tests the wait before it prunes, which runs it with errexit off. A
# component that is not ready must still fail it when a later one is ready.
cat >"$WORKDIR/bin/kubectl" <<EOF
#!/usr/bin/env bash
echo "kubectl \$*" >>"$WORKDIR/logs"
case "\$*" in
  "rollout status deployment/backend -n example-web --timeout=180s") exit 1 ;;
  "rollout status deployment/frontend -n example-web --timeout=180s") exit 0 ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$WORKDIR/bin/kubectl"
if run_wait "$ROOT/apps/example-web/deploy.nix" 2>/dev/null; then
  fail "wait_for_rollout should fail when one component is not ready, whatever the others do"
fi
echo "ok: one component that is not ready fails the wait"

echo "All wait-rollout tests passed."
