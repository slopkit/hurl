#!/usr/bin/env bash
# Run fast unit tests (no cluster / VM required).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# On main the job has the real keys of the examples; the tests bring their own.
for v in "${!PUSH_DEPLOY_KUBECONFIG@}" "${!PUSH_PROVISION_@}"; do unset "$v"; done

tests=(
  test/list-variable-refs.sh
  test/deploy-nix-schema.sh
  test/eval-manifests.sh
  test/vm-files.sh
  test/preview.sh
  test/preview-mr.sh
  test/deploy-branch-guard.sh
  test/wait-rollout.sh
  test/deploy-credentials.sh
  test/credential-boundary.sh
  test/provision-app.sh
  test/provision-server.sh
  test/new-apps.sh
  test/preview-data.sh
  test/personal-backup.sh
  test/preview-files.sh
  test/pull-first.sh
  test/populate-static-s3.sh
  test/static-build.sh
  test/validate-deploy-env.sh
  test/apply-manifests.sh
  test/prune-manifests.sh
  test/deploy-prune.sh
  test/ci-env.sh
  test/crank-steps.sh
  test/push-clone.sh
  test/nix-ci-conf.sh
  test/build-push-image.sh
  test/registry-login.sh
)

failed=0
for t in "${tests[@]}"; do
  echo ""
  echo "=== $t ==="
  if bash "$t"; then
    echo "PASS: $t"
  else
    echo "FAIL: $t" >&2
    failed=1
  fi
done

if [ "$failed" -ne 0 ]; then
  echo "" >&2
  echo "Unit tests failed." >&2
  exit 1
fi

echo ""
echo "All unit tests passed."
