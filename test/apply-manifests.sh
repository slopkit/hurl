#!/usr/bin/env bash
# Unit tests: apply resources in parallel; create a namespace only after apply fails.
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
if [ "\$cmd" = create ] && [ "\${1:-}" = namespace ]; then
  mkdir -p "$WORKDIR/namespaces"
  touch "$WORKDIR/namespaces/\$2"
  echo "created \$2" >>"$WORKDIR/created"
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
: >"$WORKDIR/created"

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
      "metadata": { "name": "example-static", "namespace": "garage" }
    },
    {
      "apiVersion": "s3.techtailors.net/v1",
      "kind": "S3Bucket",
      "metadata": { "name": "example-static", "namespace": "example-static" }
    }
  ]
}
EOF

touch "$WORKDIR/namespaces/garage"

apply_k8s_manifests "$LIST" || fail "apply_k8s_manifests should succeed"

if grep -q 'apply Namespace' "$WORKDIR/applies"; then
  fail "Namespace objects should not be applied"
fi
if grep -q 'created garage' "$WORKDIR/created"; then
  fail "existing garage namespace should not be created"
fi
grep -q 'created example-static' "$WORKDIR/created" || fail "missing app namespace should be created after apply fails"
grep -q 'ok Ingress' "$WORKDIR/applied" || fail "Ingress should apply"
grep -q 'ok S3Bucket' "$WORKDIR/applied" || fail "S3Bucket should apply after namespace create"

echo "ok: skip Namespace objects, create ns only after apply NotFound, re-apply"
echo "All apply-manifests tests passed."
