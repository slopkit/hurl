#!/usr/bin/env bash
# Unit tests for the privileged provisioner helper: validation, namespace/RBAC
# creation, credential issuance and preview removal.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="$ROOT/server-vm/provisioner/provision-app.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
mkdir -p "$WORKDIR/bin" "$WORKDIR/state/ns" "$WORKDIR/state/label" "$WORKDIR/state/managed" "$WORKDIR/logs"
: >"$WORKDIR/logs/kubectl"
: >"$WORKDIR/logs/k3s"
: >"$WORKDIR/logs/apply"

cat >"$WORKDIR/admin.kubeconfig" <<'EOF'
apiVersion: v1
kind: Config
EOF

cat >"$WORKDIR/bin/kubectl" <<EOF
#!/usr/bin/env bash
echo "kubectl \$*" >>"$WORKDIR/logs/kubectl"
cmd="\$1"
shift
case "\$cmd" in
  apply)
    content="\$(cat)"
    printf '%s\n---\n' "\$content" >>"$WORKDIR/logs/apply"
    kind="\$(awk '/^kind:/{print \$2; exit}' <<<"\$content")"
    if [ "\$kind" = "Namespace" ]; then
      name="\$(awk '/^  name:/{print \$2; exit}' <<<"\$content")"
      [ -n "\$name" ] || exit 1
      touch "$WORKDIR/state/ns/\$name"
      label="\$(awk '/push.slopkit.dev\\/preview-of:/{print \$2; exit}' <<<"\$content")"
      printf '%s' "\$label" >"$WORKDIR/state/label/\$name"
      managed="\$(awk '/push.slopkit.dev\\/managed:/{gsub(/"/, "", \$2); print \$2; exit}' <<<"\$content")"
      printf '%s' "\$managed" >"$WORKDIR/state/managed/\$name"
    fi
    exit 0
    ;;
  get)
    if [ "\$1" = namespace ]; then
      ns="\$2"
      if [ -e "$WORKDIR/state/down" ] && [[ "\$*" == *dev/personal* ]]; then
        echo "The connection to the server was refused" >&2
        exit 1
      fi
      if [ ! -f "$WORKDIR/state/ns/\$ns" ]; then
        [[ "\$*" == *--ignore-not-found* ]] && exit 0
        exit 1
      fi
      case "\$*" in
        *preview-of*) cat "$WORKDIR/state/label/\$ns" 2>/dev/null || true ;;
        *managed*) cat "$WORKDIR/state/managed/\$ns" 2>/dev/null || true ;;
      esac
      exit 0
    fi
    if [ "\$1" = secret ]; then
      # kubectl get secret NAME -n NS -o jsonpath='{.data.token|}'
      case "\$*" in
        *data.token*) cat "$WORKDIR/state/token" 2>/dev/null || printf '%s' "c3RhdGljLXRva2Vu" ;;
        *ca*) printf '%s' "Q0E=" ;;
      esac
      exit 0
    fi
    exit 1
    ;;
  config)
    case "\$*" in
      *certificate-authority-data*) printf '%s' "QURNSU5DQQ==" ;;
      *server*) printf '%s' "https://127.0.0.1:6443" ;;
    esac
    ;;
  create)
    if [ "\$1" = token ]; then
      printf '%s' "ephemeral-token"
      exit 0
    fi
    exit 1
    ;;
  delete)
    echo "kubectl \$cmd \$*" >>"$WORKDIR/logs/kubectl"
    exit 0
    ;;
  *)
    exit 1
    ;;
esac
EOF

cat >"$WORKDIR/bin/k3s" <<EOF
#!/usr/bin/env bash
echo "k3s \$*" >>"$WORKDIR/logs/k3s"
exit 0
EOF
chmod +x "$WORKDIR/bin/kubectl" "$WORKDIR/bin/k3s"
export PATH="$WORKDIR/bin:$PATH"
export PUSH_ADMIN_KUBECONFIG="$WORKDIR/admin.kubeconfig"
export PUSH_K3S_BIN="$WORKDIR/bin/k3s"
export PUSH_API_SERVER="https://127.0.0.1:16443"

run_helper() {
  bash "$HELPER" "$@"
}

# Validation happens before any kubectl call.
: >"$WORKDIR/logs/kubectl"
if run_helper ensure-app kube-system 2>"$WORKDIR/err"; then
  fail "kube-system must be rejected"
fi
grep -q 'reserved' "$WORKDIR/err" || fail "kube-system rejection should say reserved"
[ ! -s "$WORKDIR/logs/kubectl" ] || fail "rejected app must not call kubectl"
echo "ok: reserved app names are rejected before any cluster call"

if run_helper ensure-app 'Bad/Name' 2>/dev/null; then
  fail "invalid app name must be rejected"
fi
if run_helper ensure-preview example other-app-rev-feature 2>"$WORKDIR/err"; then
  fail "preview must belong to the app"
fi
grep -q 'not a preview of app' "$WORKDIR/err" || fail "mismatched preview should name the app"
if run_helper ensure-preview example example-rev 2>/dev/null; then
  fail "preview without a slug must be rejected"
fi
echo "ok: app and preview names are validated"

# Whose app it is cannot be read, and everything else would work.
touch "$WORKDIR/state/down" "$WORKDIR/state/ns/example"
: >"$WORKDIR/logs/apply"
for what in "provision-app example" "ensure-app --adopt example" "ensure-preview example example-rev-feature"; do
  # shellcheck disable=SC2086
  if run_helper $what >"$WORKDIR/out" 2>"$WORKDIR/err"; then
    fail "$what must stop when the namespaces cannot be read"
  fi
  grep -q 'cannot read the namespaces' "$WORKDIR/err" || fail "$what should say why: $(cat "$WORKDIR/err")"
  [ ! -s "$WORKDIR/logs/apply" ] && [ ! -s "$WORKDIR/out" ] || fail "$what must make nothing and give no key"
done
rm "$WORKDIR/state/down" "$WORKDIR/state/ns/example"
echo "ok: an app that may be somebody's own gets no ordinary key while the cluster does not answer"

# provision-app ensures namespace/RBAC and prints a production kubeconfig.
kubeconfig="$(run_helper provision-app example 2>"$WORKDIR/err")" || fail "provision-app failed: $(cat "$WORKDIR/err")"
grep -q 'server: https://127.0.0.1:16443' <<<"$kubeconfig" || fail "kubeconfig should use PUSH_API_SERVER"
grep -q 'token: static-token' <<<"$kubeconfig" || fail "kubeconfig should carry the SA token"
grep -q 'namespace: example' <<<"$kubeconfig" || fail "kubeconfig context should be namespaced"

APPLY="$(cat "$WORKDIR/logs/apply")"
grep -q 'kind: Namespace' <<<"$APPLY" || fail "namespace should be applied"
grep -q 'push.slopkit.dev/managed: "true"' <<<"$APPLY" || fail "namespace should be labelled managed"
grep -q 'kind: ServiceAccount' <<<"$APPLY" || fail "service account should be applied"
grep -q 'kind: Role' <<<"$APPLY" || fail "Role should be applied"
grep -q 'kind: RoleBinding' <<<"$APPLY" || fail "RoleBinding should be applied"
grep -q 'resourceNames: \["garage"\]' <<<"$APPLY" || fail "garage reader should be name-scoped"
if grep -q 'resources: \["namespaces"\]' <<<"$APPLY"; then
  fail "deploy Role must not grant namespaces"
fi
if grep -qE 'resources:.*\b(roles|rolebindings|clusterroles|clusterrolebindings)\b' <<<"$APPLY"; then
  fail "deploy Role must not grant RBAC rights: $(grep -E 'resources:' <<<"$APPLY")"
fi
if grep -q 'kind: ClusterRole' <<<"$APPLY"; then
  fail "provisioner must not create ClusterRoles"
fi
grep -q 'kind: Role' <<<"$APPLY" && grep -q 'namespace: garage' <<<"$APPLY" \
  || fail "garage reader Role should live in garage"
echo "ok: provision-app applies app namespace, scoped Role and RoleBinding, and prints a kubeconfig"

# The app's key can write into the Secret that its token is read from.
printf 'a.b-c_d\n      exec: {command: theirs}' | base64 -w0 >"$WORKDIR/state/token"
if run_helper provision-app example >"$WORKDIR/out" 2>"$WORKDIR/err"; then
  fail "a token that is more than a token must be refused"
fi
grep -q 'something else than a token' "$WORKDIR/err" || fail "the refusal should say why: $(cat "$WORKDIR/err")"
[ ! -s "$WORKDIR/out" ] || fail "no kubeconfig with what an app wrote: $(cat "$WORKDIR/out")"
rm "$WORKDIR/state/token"
echo "ok: an app adds nothing to its kubeconfig"

# An existing namespace that Push did not create is only taken over with --adopt.
touch "$WORKDIR/state/ns/existing"
if run_helper ensure-app existing 2>"$WORKDIR/err"; then
  fail "existing unmanaged namespace must be refused without --adopt"
fi
grep -q -- '--adopt' "$WORKDIR/err" || fail "refusal should mention --adopt"
if grep -q 'name: existing-deploy' "$WORKDIR/logs/apply"; then
  fail "refused ensure-app must not bind RBAC into the namespace"
fi
run_helper ensure-app --adopt existing 2>/dev/null || fail "ensure-app --adopt should succeed"
echo "ok: existing unmanaged namespaces need --adopt"

# Preview provisioning needs the app namespace first and labels the preview.
rm -f "$WORKDIR/state/ns/example"
if run_helper ensure-preview example example-rev-feature 2>"$WORKDIR/err"; then
  fail "preview of an unprovisioned app must fail"
fi
grep -q 'app namespace' "$WORKDIR/err" || fail "error should name the missing app namespace"
run_helper provision-app example >/dev/null 2>&1
: >"$WORKDIR/logs/apply"
run_helper ensure-preview example example-rev-feature 2>"$WORKDIR/err" || fail "ensure-preview failed: $(cat "$WORKDIR/err")"
[ "$(cat "$WORKDIR/state/label/example-rev-feature")" = "example" ] || fail "preview namespace should be labelled preview-of example"
grep -q 'name: example-rev-feature-s3-endpoint-reader' "$WORKDIR/logs/apply" \
  || fail "preview should get its own garage reader RoleBinding"
grep -q 'name: example-rev-feature-deploy' "$WORKDIR/logs/apply" \
  || fail "preview should get its own deploy ServiceAccount/Role"
grep -q 'pod-security.kubernetes.io/enforce: baseline' "$WORKDIR/logs/apply" \
  || fail "a preview namespace must refuse pods with host rights"
: >"$WORKDIR/logs/apply"
PUSH_PRIVILEGED_APPS="other example" run_helper ensure-preview example example-rev-feature 2>"$WORKDIR/err" || fail "ensure-preview failed: $(cat "$WORKDIR/err")"
grep -q 'pod-security.kubernetes.io/enforce: privileged' "$WORKDIR/logs/apply" \
  || fail "a listed app should get the privileged level"
: >"$WORKDIR/logs/apply"
PUSH_PRIVILEGED_APPS="example-two my-example" run_helper ensure-app example 2>"$WORKDIR/err" || fail "ensure-app failed: $(cat "$WORKDIR/err")"
grep -q 'pod-security.kubernetes.io/enforce: baseline' "$WORKDIR/logs/apply" \
  || fail "only the exact name of an app may lift its level"
echo "ok: ensure-preview creates a labelled preview namespace and scoped RBAC"

# A preview credential is only issued for an existing preview of that app.
if run_helper preview-credential example example-rev-missing >/dev/null 2>&1; then
  fail "credential for a missing preview should exit 3"
else
  rc=$?
  [ "$rc" -eq 3 ] || fail "missing preview credential should exit 3, got $rc"
fi
mkdir -p "$WORKDIR/state/ns"
touch "$WORKDIR/state/ns/example-rev-foreign"
printf '%s' "other" >"$WORKDIR/state/label/example-rev-foreign"
if run_helper preview-credential example example-rev-foreign >/dev/null 2>&1; then
  fail "credential for a foreign preview must fail"
fi
preview_kc="$(run_helper preview-credential example example-rev-feature)"
grep -q 'token: ephemeral-token' <<<"$preview_kc" || fail "preview credential should use an ephemeral token"
grep -q 'namespace: example-rev-feature' <<<"$preview_kc" || fail "preview kubeconfig should be namespaced to the preview"
echo "ok: preview credentials are issued only for an existing preview of the app"

# remove-preview refuses a namespace that is not this app's preview.
: >"$WORKDIR/logs/kubectl"
if run_helper remove-preview example example-rev-foreign >/dev/null 2>&1; then
  fail "remove-preview must refuse a foreign namespace"
fi
if grep -q 'delete namespace' "$WORKDIR/logs/kubectl"; then
  fail "refused remove-preview must not delete anything"
fi
# Stands in for preview-data.py: the runner of check:unit has no python3.
cat >"$WORKDIR/bin/python3" <<EOF
#!/usr/bin/env bash
[ "\$1" = "$WORKDIR/preview-data.py" ] || exit 9
shift
echo "\$*" >>"$WORKDIR/logs/data"
echo '{}'
EOF
chmod +x "$WORKDIR/bin/python3"
export PUSH_PREVIEW_DATA="$WORKDIR/preview-data.py"
if run_helper copy-data example other-rev-feature >/dev/null 2>&1; then
  fail "copy-data must refuse a preview of another app"
fi
[ ! -e "$WORKDIR/logs/data" ] || fail "a refused copy-data must not reach the data"
run_helper copy-data example example-rev-feature --fresh >/dev/null || fail "copy-data failed"
run_helper remove-preview example example-rev-feature || fail "remove-preview failed"
[ "$(cat "$WORKDIR/logs/data")" = $'copy example example-rev-feature --fresh\nrelease example example-rev-feature' ] \
  || fail "remove-preview should release the preview's copies, got: $(cat "$WORKDIR/logs/data")"
echo "ok: copies of live data are made for the app's previews and go with them"
grep -q 'delete rolebinding example-rev-feature-s3-endpoint-reader -n garage' "$WORKDIR/logs/kubectl" \
  || fail "remove-preview should delete the garage RoleBinding"
grep -q 'delete namespace example-rev-feature' "$WORKDIR/logs/kubectl" \
  || fail "remove-preview should delete the preview namespace"
if grep -q 'delete namespace example ' "$WORKDIR/logs/kubectl"; then
  fail "remove-preview must not delete the production namespace"
fi
if run_helper remove-preview example example-rev-feature >/dev/null 2>&1; then
  echo "ok: remove-preview on a missing preview is a no-op"
else
  fail "remove-preview on a missing preview should succeed"
fi
: >"$WORKDIR/logs/kubectl"
run_helper remove-preview example example-rev-gone >/dev/null 2>&1
grep -q 'delete rolebinding example-rev-gone-s3-endpoint-reader -n garage' "$WORKDIR/logs/kubectl" \
  || fail "remove-preview on a missing preview should still clean up its garage RoleBinding"
if grep -q 'delete namespace' "$WORKDIR/logs/kubectl"; then
  fail "remove-preview on a missing preview must not delete a namespace"
fi
echo "ok: remove-preview deletes only the labelled preview namespace and its RBAC"

# Privileged image operations run k3s ctr with validated arguments.
run_helper image-pull docker.io/library/nginx:latest linux/amd64 >/dev/null
grep -q 'ctr images pull --platform linux/amd64 docker.io/library/nginx:latest' "$WORKDIR/logs/k3s" \
  || fail "image-pull should call k3s ctr pull"
if run_helper image-pull evil.example/app:1 linux/amd64 >/dev/null 2>&1; then
  fail "image-pull must refuse images outside the allowlist"
fi
echo "ok: image pull is restricted to allowlisted images"

echo "All provision-app tests passed."
