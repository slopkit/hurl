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
echo "ok: static preview name leaves room for the S3 bucket domain"

PUSH_PREVIEW= push_is_preview && fail "unset PUSH_PREVIEW should not be preview"
PUSH_PREVIEW=0 push_is_preview && fail "PUSH_PREVIEW=0 should not be preview"
PUSH_PREVIEW=1 push_is_preview || fail "PUSH_PREVIEW=1 should be preview"
CI_ENVIRONMENT_NAME=review/foo PUSH_PREVIEW= push_is_preview || fail "review/* environment should be preview"
echo "ok: preview detection"

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
mkdir -p "$WORKDIR/bin" "$WORKDIR/logs"
: >"$WORKDIR/logs/kubectl"
: >"$WORKDIR/logs/rclone"

cat >"$WORKDIR/bin/kubectl" <<KUBE
#!/usr/bin/env bash
echo "kubectl \$*" >>"$WORKDIR/logs/kubectl"
# app.objectStorage bucket: present only when the test says so.
if [ "\$1" = get ] && [[ "\$2" == s3bucket.*-objects ]]; then
  [ "\${MOCK_OBJECT_STORAGE:-}" = 1 ]
  exit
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
# The cluster's inside answers.
printf '#!/bin/sh\nexit 0\n' >"$WORKDIR/bin/curl"
chmod +x "$WORKDIR/bin/kubectl" "$WORKDIR/bin/rclone" "$WORKDIR/bin/curl"
export PATH="$WORKDIR/bin:$PATH"

if PUSH_PREVIEW=0 PUSH_APP_NAME=example-static PUSH_APP_TYPE=static \
  bash "$ROOT/ci/stop-preview.sh" 2>"$WORKDIR/err"; then
  fail "stop-preview must refuse non-preview"
fi
grep -qi 'preview' "$WORKDIR/err" || fail "refusal should mention preview"
echo "ok: stop-preview refuses production"

: >"$WORKDIR/logs/kubectl"
: >"$WORKDIR/logs/rclone"
PUSH_PREVIEW=1 PUSH_APP_NAME=example-static-rev-feature PUSH_APP_TYPE=static \
  bash "$ROOT/ci/stop-preview.sh" || fail "preview static stop should succeed"
grep -q 'purge' "$WORKDIR/logs/rclone" || grep -q 'delete' "$WORKDIR/logs/rclone" \
  || fail "preview static stop should rclone-purge bucket data"
grep -q 'delete' "$WORKDIR/logs/kubectl" || fail "preview stop should delete cluster objects"
echo "ok: preview static stop purges S3 then deletes resources"

: >"$WORKDIR/logs/kubectl"
: >"$WORKDIR/logs/rclone"
PUSH_PREVIEW=1 PUSH_APP_NAME=example-rev-feature PUSH_APP_TYPE=dockerfile \
  bash "$ROOT/ci/stop-preview.sh" || fail "preview dockerfile stop should succeed"
if [ -s "$WORKDIR/logs/rclone" ]; then
  fail "preview dockerfile stop should not touch S3"
fi
grep -q 'delete' "$WORKDIR/logs/kubectl" || fail "preview dockerfile stop should delete namespace"
echo "ok: preview dockerfile stop skips S3"

: >"$WORKDIR/logs/kubectl"
: >"$WORKDIR/logs/rclone"
MOCK_OBJECT_STORAGE=1 PUSH_PREVIEW=1 PUSH_APP_NAME=example-data-rev-feature PUSH_APP_TYPE=dockerfile \
  bash "$ROOT/ci/stop-preview.sh" || fail "preview objectStorage stop should succeed"
grep -q 'get secret example-data-rev-feature-objects' "$WORKDIR/logs/kubectl" \
  || fail "preview objectStorage stop should read the objects Secret"
grep -q 'delete dst:objects-bucket' "$WORKDIR/logs/rclone" || fail "preview objectStorage stop should purge the S3_BUCKET bucket"
echo "ok: preview dockerfile stop purges the objectStorage bucket"

# GitLab stop jobs get no dotenv from the review job: derive the name.
: >"$WORKDIR/logs/kubectl"
(cd "$ROOT" && PUSH_PREVIEW=1 PUSH_APP_NAME= PUSH_APP_TYPE= CI_COMMIT_REF_SLUG=feature \
  DEPLOY_NIX=apps/example-data/deploy.nix bash "$ROOT/ci/stop-preview.sh") \
  || fail "stop without PUSH_APP_NAME should derive it from DEPLOY_NIX"
grep -q 'delete namespace example-data-rev-feature' "$WORKDIR/logs/kubectl" \
  || fail "derived preview name should match deploy.sh's"
echo "ok: stop-preview derives the preview name without the dotenv"

echo "All preview tests passed."
