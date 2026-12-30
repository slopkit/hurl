#!/usr/bin/env bash
# Unit tests: apply resources in parallel; skip Namespace objects and never
# create a Namespace (namespaces are provisioned by the privileged path).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=ci/apply-manifests.sh
. "$ROOT/ci/apply-manifests.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
mkdir -p "$WORKDIR/bin" "$WORKDIR/namespaces"

cat >"$WORKDIR/bin/kubectl" <<EOF
#!/usr/bin/env bash
echo "kubectl \$*" >>"$WORKDIR/logs"
cmd="\$1"
shift
if [ "\$cmd" = apply ]; then
  file=""
  while [ "\$#" -gt 0 ]; do
    if [ "\$1" = -f ]; then
      file="\$2"
      break
    fi
    shift
  done
  [ -n "\$file" ] || exit 1
  kind="\$(jq -r '.kind' "\$file")"
  ns="\$(jq -r '.metadata.namespace // empty' "\$file")"
  echo "apply \$kind" >>"$WORKDIR/applies"
  if [ -n "\$ns" ] && [ ! -f "$WORKDIR/namespaces/\$ns" ]; then
    echo "Error from server (NotFound): namespaces \"\$ns\" not found" >&2
    exit 1
  fi
  echo "ok \$kind" >>"$WORKDIR/applied"
  exit 0
fi
echo "unexpected kubectl \$cmd \$*" >&2
exit 1
EOF
chmod +x "$WORKDIR/bin/kubectl"
export PATH="$WORKDIR/bin:$PATH"
: >"$WORKDIR/logs"
: >"$WORKDIR/applies"
: >"$WORKDIR/applied"

LIST="$WORKDIR/manifests.json"
cat >"$LIST" <<'EOF'
{
  "kind": "List",
  "items": [
    {
      "apiVersion": "v1",
      "kind": "Namespace",
      "metadata": { "name": "example-static" }
    },
    {
      "apiVersion": "networking.k8s.io/v1",
      "kind": "Ingress",
      "metadata": { "name": "example-static", "namespace": "example-static" }
    },
    {
      "apiVersion": "s3.techtailors.net/v1",
      "kind": "S3Bucket",
      "metadata": { "name": "example-static", "namespace": "example-static" }
    }
  ]
}
EOF

touch "$WORKDIR/namespaces/example-static"

apply_k8s_manifests "$LIST" || fail "apply_k8s_manifests should succeed"

if grep -q 'apply Namespace' "$WORKDIR/applies"; then
  fail "Namespace objects should not be applied"
fi
if grep -qE 'kubectl (create|delete|get) namespace' "$WORKDIR/logs"; then
  fail "apply must never create, delete or list namespaces: $(cat "$WORKDIR/logs")"
fi
grep -q 'ok Ingress' "$WORKDIR/applied" || fail "Ingress should apply"
grep -q 'ok S3Bucket' "$WORKDIR/applied" || fail "S3Bucket should apply"
echo "ok: skip Namespace objects, apply namespaced resources, never touch namespaces"

MISSING="$WORKDIR/missing.json"
cat >"$MISSING" <<'EOF'
{
  "kind": "List",
  "items": [
    {
      "apiVersion": "s3.techtailors.net/v1",
      "kind": "S3Bucket",
      "metadata": { "name": "new-app", "namespace": "new-app" }
    }
  ]
}
EOF
if apply_k8s_manifests "$MISSING" 2>"$WORKDIR/err"; then
  fail "missing namespace should fail the apply"
fi
grep -q 'namespace new-app is not provisioned' "$WORKDIR/err" \
  || fail "missing namespace error should name provisioning: $(cat "$WORKDIR/err")"
if grep -q 'kubectl create' "$WORKDIR/logs"; then
  fail "missing namespace must not be created by the deploy credential"
fi
echo "ok: missing namespace fails with a provisioning message"

echo "All apply-manifests tests passed."
