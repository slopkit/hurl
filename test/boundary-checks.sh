#!/usr/bin/env bash
# E2e checks: the app-scoped credential is denied outside its namespaces and
# the deploy SSH user cannot read the admin kubeconfig. API checks prove API
# permissions only; a privileged pod remains outside this boundary.
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test/lib/common.sh
source "$TEST_DIR/lib/common.sh"

CRED="${STATE_DIR}/kubeconfig-example"
[ -r "$CRED" ] || die "missing scoped credential $CRED (run e2e for apps/example first)"

scoped_kubectl() {
  KUBECONFIG="$CRED" kubectl "$@"
}

log "Checking app-scoped credential denials for example"
for check in \
  "create namespaces" \
  "create roles -n example" \
  "create rolebindings -n example" \
  "create clusterroles" \
  "create clusterrolebindings" \
  "get clusterissuers.cert-manager.io" \
  "create deployments -n kube-system" \
  "create ingresses -n garage" \
  "create middlewares.traefik.io -n garage" \
  "create secrets -n kube-system" \
  "delete namespaces example" \
; do
  # shellcheck disable=SC2046
  if scoped_kubectl auth can-i $check >/dev/null 2>&1; then
    die "scoped credential unexpectedly allowed: kubectl auth can-i $check"
  fi
done
expect_denied() {
  local label="$1" err
  shift
  if err="$("$@" 2>&1)"; then
    die "$label was unexpectedly accepted: $err"
  fi
  grep -qi 'forbidden\|cannot' <<<"$err" || die "$label failed for an unexpected reason: $err"
  echo "  denied: $label"
}

expect_denied "create ConfigMap in kube-system" \
  scoped_kubectl -n kube-system create configmap push-boundary-check --from-literal=x=y
expect_denied "create Namespace" \
  scoped_kubectl create namespace push-boundary-check
expect_denied "create RoleBinding granting cluster-admin in own namespace" \
  scoped_kubectl -n example apply -f - <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: push-boundary-check
  namespace: example
subjects:
  - kind: ServiceAccount
    name: example-deploy
    namespace: example
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: cluster-admin
EOF
expect_denied "create Ingress in garage" \
  scoped_kubectl -n garage apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: push-boundary-check
  namespace: garage
spec:
  rules:
    - host: boundary.invalid
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: garage
                port:
                  number: 3902
EOF

log "Checking the deploy SSH user cannot read the admin kubeconfig"
if ssh_cmd deploy@127.0.0.1 "cat ${KUBECONFIG_PATH}" >/dev/null 2>&1; then
  die "deploy SSH user can read ${KUBECONFIG_PATH}"
fi
echo "  denied: deploy user direct read of ${KUBECONFIG_PATH}"
if ssh_cmd deploy@127.0.0.1 "sudo -n su -c 'cat ${KUBECONFIG_PATH}'" >/dev/null 2>&1; then
  die "deploy SSH user can read ${KUBECONFIG_PATH} through sudo"
fi
echo "  denied: deploy user sudo read of ${KUBECONFIG_PATH}"

echo "Boundary checks passed (API permissions only; privileged pods are out of scope)"
