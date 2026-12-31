#!/usr/bin/env bash
# Preview app name + stop-preview destroy (S3 wipe only when preview).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=ci/preview.sh
. "$ROOT/ci/preview.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_eq() {
  local label="$1" got="$2" want="$3"
  if [ "$got" != "$want" ]; then
    fail "$label: got $(printf %q "$got") want $(printf %q "$want")"
  fi
  echo "ok: $label"
}

assert_eq "preview name" "$(push_preview_app_name "example-static" "feature-x")" "example-static-rev-feature-x"
assert_eq "preview name is dns-1123" "$(push_preview_app_name "Roast" "My/Branch")" "roast-rev-my-branch"

domain="techtailors.net"
limit="$(push_preview_name_limit "$domain")"
name="$(push_preview_app_name "example-static" "wito-investigate-ci-failures-stability" "$limit")"
[ "${#name}" -le "$limit" ] || fail "static preview name ${#name} exceeds the limit $limit"
[ "$(( ${#name} + 1 + ${#domain} ))" -le 63 ] || fail "static preview bucket ${name}.${domain} exceeds 63 bytes"
case "$name" in
  example-static-rev-*) ;;
  *) fail "static preview name lost its base-rev prefix: $name" ;;
esac
echo "ok: static preview name leaves room for the S3 bucket domain and keeps the prefix"

long_base="$(printf 'a%.0s' {1..50})"
long_err="$(mktemp)"
if push_preview_app_name "$long_base" "feature" "$limit" >/dev/null 2>"$long_err"; then
  fail "an app name too long for <base>-rev-<slug> should be rejected"
fi
grep -q 'cannot form a preview name' "$long_err" || fail "long app name error should explain the limit"
rm -f "$long_err"
echo "ok: preview names that cannot keep the base-rev prefix are rejected"

PUSH_PREVIEW='' push_is_preview && fail "unset PUSH_PREVIEW should not be preview"
PUSH_PREVIEW=0 push_is_preview && fail "PUSH_PREVIEW=0 should not be preview"
PUSH_PREVIEW=1 push_is_preview || fail "PUSH_PREVIEW=1 should be preview"
CI_ENVIRONMENT_NAME=review/foo PUSH_PREVIEW='' push_is_preview || fail "review/* environment should be preview"
echo "ok: preview detection"

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
mkdir -p "$WORKDIR/bin" "$WORKDIR/logs"
: >"$WORKDIR/logs/kubectl"
: >"$WORKDIR/logs/rclone"
: >"$WORKDIR/logs/curl"

cat >"$WORKDIR/bin/kubectl" <<KUBE
#!/usr/bin/env bash
echo "kubectl \$*" >>"$WORKDIR/logs/kubectl"
# app.objectStorage bucket: present only when the test says so.
if [ "\$1" = get ] && [[ "\$2" == s3bucket.*-objects ]]; then
  [ "\${MOCK_OBJECT_STORAGE:-}" = 1 ]
  exit
fi
if [ "\$1" = get ] && [ "\$2" = deployments ]; then
  echo deployment.apps/web
  exit 0
fi
if [ "\$1" = get ] && [ "\$2" = secret ]; then
  b64() { printf '%s' "\$1" | base64 -w0 2>/dev/null || printf '%s' "\$1" | base64; }
  # app.objectStorage Secrets carry S3_BUCKET only; static ones carry BUCKET.
  if [[ "\$3" == *-objects ]]; then
    printf '%s\n' "{\"data\":{\"AWS_ACCESS_KEY_ID\":\"\$(b64 AKIA)\",\"AWS_SECRET_ACCESS_KEY\":\"\$(b64 secret)\",\"AWS_ENDPOINT_URL\":\"\$(b64 http://10.43.0.10:3900)\",\"S3_BUCKET\":\"\$(b64 objects-bucket)\"}}"
    exit 0
  fi
  printf '%s\n' "{\"data\":{\"AWS_ACCESS_KEY_ID\":\"\$(b64 AKIA)\",\"AWS_SECRET_ACCESS_KEY\":\"\$(b64 secret)\",\"AWS_ENDPOINT_URL\":\"\$(b64 http://10.43.0.10:3900)\",\"BUCKET\":\"\$(b64 preview-bucket)\"}}"
  exit 0
fi
exit 0
KUBE

cat >"$WORKDIR/bin/rclone" <<RCLONE
#!/usr/bin/env bash
echo "rclone \$*" >>"$WORKDIR/logs/rclone"
exit 0
RCLONE

# curl stub for the provisioner API: credential returns a kubeconfig, remove
# succeeds, missing preview returns 404.
cat >"$WORKDIR/bin/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$WORKDIR/logs/curl"
out=""
url=""
write_code=0
while [ \$# -gt 0 ]; do
  case "\$1" in
    -o) out="\$2"; shift 2 ;;
    -w) write_code=1; shift 2 ;;
    -X) shift 2 ;;
    -H) shift 2 ;;
    --data) shift 2 ;;
    *) url="\$1"; shift ;;
  esac
done
if [[ "\$url" == *"/v1/preview/credential" ]]; then
  if [ "\${MOCK_PREVIEW_MISSING:-}" = 1 ]; then
    printf '{"error":"preview not found"}' >"\$out"
    [ "\$write_code" = 1 ] && printf '404'
    exit 0
  fi
  printf '%s' '{"kubeconfig":"apiVersion: v1\nkind: Config\n"}' >"\$out"
  [ "\$write_code" = 1 ] && printf '200'
  exit 0
fi
if [[ "\$url" == *"/v1/preview/remove" ]]; then
  printf '{"removed":true}' >"\$out"
  [ "\$write_code" = 1 ] && printf '200'
  exit 0
fi
printf '{"error":"unexpected"}' >"\$out"
[ "\$write_code" = 1 ] && printf '404'
exit 0
EOF
chmod +x "$WORKDIR/bin/kubectl" "$WORKDIR/bin/rclone" "$WORKDIR/bin/curl"
export PATH="$WORKDIR/bin:$PATH"
export PUSH_PROVISION_URL=http://provisioner.test
export PUSH_PROVISION_TOKEN_EXAMPLE_STATIC=token-123456789
export PUSH_PROVISION_TOKEN_EXAMPLE=token-123456789
export PUSH_PROVISION_TOKEN_EXAMPLE_DATA=token-123456789

if PUSH_PREVIEW=0 PUSH_APP_NAME=example-static PUSH_APP_TYPE=static \
  bash "$ROOT/ci/stop-preview.sh" 2>"$WORKDIR/err"; then
  fail "stop-preview must refuse non-preview"
fi
grep -qi 'preview' "$WORKDIR/err" || fail "refusal should mention preview"
echo "ok: stop-preview refuses production"

: >"$WORKDIR/logs/kubectl"
: >"$WORKDIR/logs/rclone"
: >"$WORKDIR/logs/curl"
PUSH_PREVIEW=1 PUSH_APP_NAME=example-static-rev-feature PUSH_APP_TYPE=static \
  bash "$ROOT/ci/stop-preview.sh" || fail "preview static stop should succeed"
grep -q 'purge' "$WORKDIR/logs/rclone" || grep -q 'delete' "$WORKDIR/logs/rclone" \
  || fail "preview static stop should rclone-purge bucket data"
grep -q 'delete s3bucket.s3.techtailors.net/example-static-rev-feature' "$WORKDIR/logs/kubectl" \
  || fail "preview static stop should delete its S3Bucket"
if grep -q 'delete namespace' "$WORKDIR/logs/kubectl"; then
  fail "stop-preview must not delete namespaces with the scoped credential"
fi
if grep -q ' -n garage' "$WORKDIR/logs/kubectl"; then
  fail "stop-preview must not touch the garage namespace"
fi
grep -q '/v1/preview/remove' "$WORKDIR/logs/curl" || fail "stop-preview should ask the provisioner to remove the preview"
grep -Eq '"preview":[[:space:]]*"example-static-rev-feature"' "$WORKDIR/logs/curl" || fail "remove request should name the preview"
echo "ok: preview static stop purges S3, deletes its S3Bucket and asks the provisioner to remove the namespace"

: >"$WORKDIR/logs/kubectl"
: >"$WORKDIR/logs/rclone"
: >"$WORKDIR/logs/curl"
PUSH_PREVIEW=1 PUSH_APP_NAME=example-rev-feature PUSH_APP_TYPE=dockerfile \
  bash "$ROOT/ci/stop-preview.sh" || fail "preview dockerfile stop should succeed"
if [ -s "$WORKDIR/logs/rclone" ]; then
  fail "preview dockerfile stop should not touch S3"
fi
if grep -q 'delete namespace' "$WORKDIR/logs/kubectl"; then
  fail "stop-preview must not delete namespaces with the scoped credential"
fi
grep -q '/v1/preview/remove' "$WORKDIR/logs/curl" || fail "stop-preview should ask the provisioner to remove the preview"
echo "ok: preview dockerfile stop skips S3 and asks the provisioner to remove"

: >"$WORKDIR/logs/kubectl"
: >"$WORKDIR/logs/rclone"
: >"$WORKDIR/logs/curl"
MOCK_OBJECT_STORAGE=1 PUSH_PREVIEW=1 PUSH_APP_NAME=example-data-rev-feature PUSH_APP_TYPE=dockerfile \
  bash "$ROOT/ci/stop-preview.sh" || fail "preview objectStorage stop should succeed"
grep -q 'get secret example-data-rev-feature-objects' "$WORKDIR/logs/kubectl" \
  || fail "preview objectStorage stop should read the objects Secret"
grep -q 'delete dst:objects-bucket' "$WORKDIR/logs/rclone" || fail "preview objectStorage stop should purge the S3_BUCKET bucket"
echo "ok: preview dockerfile stop purges the objectStorage bucket"

# A preview that never deployed (or a mismatched name) is a warning, not a failure.
: >"$WORKDIR/logs/kubectl"
: >"$WORKDIR/logs/curl"
MOCK_PREVIEW_MISSING=1 PUSH_PREVIEW=1 PUSH_APP_NAME=example-rev-absent PUSH_APP_TYPE=dockerfile \
  bash "$ROOT/ci/stop-preview.sh" 2>"$WORKDIR/err" || fail "missing preview should exit 0"
grep -qi 'does not exist' "$WORKDIR/err" || fail "missing preview should warn"
grep -q '/v1/preview/remove' "$WORKDIR/logs/curl" \
  || fail "a missing preview may have left copies of live data, which only the provisioner can remove"
echo "ok: stop-preview on a missing preview warns and has its leftovers removed"

# Sleep: the processes stop, and everything with data stays.
: >"$WORKDIR/logs/kubectl"
: >"$WORKDIR/logs/rclone"
: >"$WORKDIR/logs/curl"
MOCK_OBJECT_STORAGE=1 PUSH_PREVIEW_SLEEP=1 PUSH_PREVIEW=1 PUSH_APP_NAME=example-data-rev-feature PUSH_APP_TYPE=dockerfile \
  bash "$ROOT/ci/stop-preview.sh" || fail "sleep should succeed"
grep -Fq 'patch deployment.apps/web -n example-data-rev-feature --type=merge -p {"spec":{"replicas":0}}' "$WORKDIR/logs/kubectl" \
  || fail "sleep should stop every Deployment: $(cat "$WORKDIR/logs/kubectl")"
if grep -q delete "$WORKDIR/logs/kubectl" || [ -s "$WORKDIR/logs/rclone" ] || grep -q '/v1/preview/remove' "$WORKDIR/logs/curl"; then
  fail "sleep must delete nothing"
fi
echo "ok: a preview that sleeps keeps its data"

# The copy of live data: asked for once per deploy, and reported to Pile.
copy_data() {
  local status="$1" answer="$2"
  shift 2
  : >"$WORKDIR/output"
  (
    . "$ROOT/ci/lib/provision-client.sh"
    . "$ROOT/ci/lib/preview-data.sh"
    curl() {
      while [ $# -gt 0 ]; do
        case "$1" in -o) printf '%s' "$answer" >"$2" ;; --data) jq -c . <<<"$2" >"$WORKDIR/asked" ;; esac
        shift
      done
      printf '%s' "$status"
    }
    for v in "$@"; do export "${v?}"; done
    PILE_OUTPUT="$WORKDIR/output" push_copy_preview_data example example-rev-feature
  ) >"$WORKDIR/out" 2>&1
}
copy_data 200 '{"copied_at":"2026-12-30T10:00:00Z","kept":false,"postgres":{"bytes":3145728},"volumes":[{"claim":"web-data","bytes":1048576}]}' || fail "copying failed: $(cat "$WORKDIR/out")"
[ "$(cat "$WORKDIR/asked")" = '{"app":"example","preview":"example-rev-feature","fresh":false}' ] || fail "asked for: $(cat "$WORKDIR/asked")"
grep -Fq 'Copied: Postgres 3 MB, web-data 1 MB, as of 2026-12-30T10:00:00Z.' "$WORKDIR/out" || fail "said: $(cat "$WORKDIR/out")"
[ "$(cat "$WORKDIR/output")" = "data_copied_at=2026-12-30T10:00:00Z" ] || fail "told Pile: $(cat "$WORKDIR/output")"
for v in PUSH_FRESH_DATA=1 PILE_FRESH_DATA=true; do
  copy_data 200 '{"copied_at":"2026-12-30T10:00:00Z","kept":false,"postgres":null,"volumes":[]}' "$v" || fail "$v failed"
  jq -e '.fresh == true' "$WORKDIR/asked" >/dev/null || fail "$v should ask for a fresh copy"
done
copy_data 200 '{"copied_at":null,"kept":true}' || fail "keeping its own data failed"
[ "$(cat "$WORKDIR/output")" = "data_copied_at=never" ] || fail "own data told Pile: $(cat "$WORKDIR/output")"
copy_data 409 '{"error":"does not allow copies"}' || fail "an app that is not live yet with copies should still get a preview"
[ ! -s "$WORKDIR/output" ] || fail "no copy, but told Pile: $(cat "$WORKDIR/output")"
if copy_data 500 '{"error":"disk full"}'; then fail "a failed copy must stop the deploy"; fi
grep -q 'disk full' "$WORKDIR/out" || fail "a failed copy should say why"
if copy_data 200 '{}' PUSH_PREVIEW_KUBECONFIG=/dev/null; then fail "without the provisioner there is no copy"; fi
echo "ok: a deploy asks for the copy and says how old it is"

# GitLab stop jobs get no dotenv from the review job: derive the name.
: >"$WORKDIR/logs/kubectl"
: >"$WORKDIR/logs/curl"
(cd "$ROOT" && PUSH_PREVIEW=1 PUSH_APP_NAME='' PUSH_APP_TYPE='' CI_COMMIT_REF_SLUG=feature \
  DEPLOY_NIX=apps/example-data/deploy.nix bash "$ROOT/ci/stop-preview.sh") \
  || fail "stop without PUSH_APP_NAME should derive it from DEPLOY_NIX"
grep -Eq '"preview":[[:space:]]*"example-data-rev-feature"' "$WORKDIR/logs/curl" \
  || fail "derived preview name should match deploy.sh's"
echo "ok: stop-preview derives the preview name without the dotenv"

echo "All preview tests passed."
