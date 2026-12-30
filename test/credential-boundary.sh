#!/usr/bin/env bash
# Static checks: no job script uses an admin kubeconfig, creates or deletes a
# Namespace, or writes outside the app namespaces.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# Job-side scripts only. The privileged helper under server-vm/provisioner/ and
# the test harness are allowed to use the admin kubeconfig.
job_scripts=(
  ci/deploy.sh
  ci/wait-rollout.sh
  ci/stop-preview.sh
  ci/apply-manifests.sh
  ci/ensure-registry-pull-secret.sh
  ci/check-issuer-zones.sh
  ci/build-push-image.sh
  ci/populate-static-pvc.sh
  ci/populate-static-s3.sh
  ci/setup-deploy-ci.sh
  ci/run-deploy.sh
  ci/run-wait.sh
  ci/run-stop-preview.sh
  ci/lib/deploy-credentials.sh
  ci/lib/provision-client.sh
  ci/lib/preview-data.sh
)

for script in "${job_scripts[@]}"; do
  if grep -vE '^[[:space:]]*#' "$script" | grep -Eq '/etc/rancher/k3s/k3s\.yaml|\.kube/config'; then
    fail "$script still references an admin kubeconfig"
  fi
done
echo "ok: no job script references a host or user admin kubeconfig"

for script in "${job_scripts[@]}"; do
  if grep -vE '^[[:space:]]*#' "$script" | grep -Eq 'kubectl create namespace|kubectl delete namespace|kubectl get namespaces'; then
    fail "$script creates, deletes or lists Namespaces"
  fi
done
echo "ok: no job script creates, deletes or lists Namespaces"

if grep -vE '^[[:space:]]*#' ci/populate-static-s3.sh ci/deploy.sh ci/stop-preview.sh \
    | grep -Eq '\-n garage|/garage'; then
  fail "deploy scripts still write in the shared garage namespace"
fi
echo "ok: deploy and stop scripts only write in the app namespaces"

# The deploy Role in the helper must not grant cluster-scoped or RBAC rights.
if grep -vE '^[[:space:]]*#' server-vm/provisioner/provision-app.sh \
    | grep -Eq 'resources:.*"(namespaces|roles|rolebindings|clusterroles|clusterrolebindings|clusterissuers)"'; then
  fail "provisioner Role grants cluster-scoped or RBAC resources"
fi
echo "ok: provisioner deploy Role grants no cluster-scoped or RBAC rights"

# Deploy target resolution no longer inspects the runner host.
if grep -vE '^[[:space:]]*#' ci/setup-deploy-ci.sh | grep -Eq 'setup_host_kubeconfig|setup_in_cluster_kubeconfig|k3s\.yaml'; then
  fail "setup-deploy-ci.sh still falls back to a host or in-cluster kubeconfig"
fi
echo "ok: setup-deploy-ci.sh has no admin kubeconfig fallback"

echo "All credential-boundary tests passed."
