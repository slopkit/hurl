#!/usr/bin/env bash
# Tear down a preview environment. Refuses to run unless this is a preview.
# For static previews, purge S3 objects before asking the provisioner to remove
# the preview namespace and its RBAC.
#
#   PUSH_PREVIEW_SLEEP=1  Only stop its processes. Its database, volumes and
#                         buckets stay, and the next deploy starts it again.
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=preview.sh
. "$SCRIPT_DIR/preview.sh"
# shellcheck source=lib/provision-client.sh
. "$SCRIPT_DIR/lib/provision-client.sh"
# shellcheck source=lib/deploy-credentials.sh
. "$SCRIPT_DIR/lib/deploy-credentials.sh"

if ! push_is_preview; then
  echo "ERROR: refusing to destroy a non-preview environment (set PUSH_PREVIEW=1)" >&2
  exit 1
fi

APP_NAME="${PUSH_APP_NAME:-${APP_NAME:-}}"
APP_TYPE="${PUSH_APP_TYPE:-${APP_TYPE:-}}"
BASE_APP_NAME="${PUSH_APP_BASE_NAME:-}"

# A stop job does not receive the review job's dotenv, so PUSH_APP_NAME is
# usually unset there. Derive the preview name from deploy.nix the way
# deploy.sh does.
if [ -n "${DEPLOY_NIX:-}" ] && { [ -z "$APP_NAME" ] || [ -z "$APP_TYPE" ]; }; then
  # shellcheck source=lib/push-clone.sh
  . "$SCRIPT_DIR/lib/push-clone.sh"
  PUSH_FLAKE="$(resolve_push_flake_path "$ROOT")"
  deploy_nix_abs="$(realpath "$DEPLOY_NIX")"
  app_json="$(nix eval --impure --json --expr "
    let deployLib = import \"${PUSH_FLAKE}/lib/normalize-deploy.nix\" {};
    in deployLib.listDeployApp (/. + \"${deploy_nix_abs#/}\")
  ")"
  base_name="$(jq -r '.name' <<<"$app_json")"
  BASE_APP_NAME="${BASE_APP_NAME:-$base_name}"
  APP_TYPE="${APP_TYPE:-$(jq -r '.type' <<<"$app_json")}"
  if [ -z "$APP_NAME" ]; then
    preview_limit=63
    if [ "$APP_TYPE" = "static" ]; then
      preview_limit="$(push_preview_name_limit "${PUSH_PREVIEW_ROOT_DOMAIN:-${PUSH_ROOT_DOMAIN:-}}")"
    fi
    APP_NAME="$(push_preview_app_name "$base_name" "$(ci_preview_slug)" "$preview_limit")"
    echo "Preview app (from $DEPLOY_NIX): $APP_NAME"
  fi
fi

if [ -z "$APP_NAME" ]; then
  echo "ERROR: PUSH_APP_NAME is required" >&2
  exit 1
fi
if [[ "$APP_NAME" != *-rev-* ]]; then
  echo "ERROR: refusing to destroy '$APP_NAME' (not a preview app name)" >&2
  exit 1
fi
if [ -z "$BASE_APP_NAME" ]; then
  BASE_APP_NAME="${APP_NAME%%-rev-*}"
fi

KUBECONFIG_TMP="$(mktemp "${TMPDIR:-/tmp}/push-kubeconfig.XXXXXX")"
chmod 600 "$KUBECONFIG_TMP"
cleanup() {
  rm -f "$KUBECONFIG_TMP"
}
trap cleanup EXIT

rc=0
push_fetch_preview_kubeconfig "$BASE_APP_NAME" "$APP_NAME" credential "$KUBECONFIG_TMP" || rc=$?
if [ "$rc" -eq 3 ]; then
  echo "WARNING: preview namespace $APP_NAME does not exist; nothing to stop under that name." >&2
  echo "  If the preview is deployed, check that CI_COMMIT_REF_SLUG and DEPLOY_NIX match the deploy job." >&2
  if [ "${PUSH_PREVIEW_SLEEP:-}" != 1 ] && [ -z "${PUSH_PREVIEW_KUBECONFIG:-}" ]; then
    # A removal that failed after the namespace leaves copies of live data.
    push_remove_preview "$BASE_APP_NAME" "$APP_NAME"
  fi
  exit 0
fi
if [ "$rc" -ne 0 ]; then
  exit 1
fi
export KUBECONFIG="$KUBECONFIG_TMP"
echo "Using scoped credential for preview namespace $APP_NAME"

if [ "${PUSH_PREVIEW_SLEEP:-}" = 1 ]; then
  # Not `kubectl scale`: the credential may patch a Deployment, but has no right
  # on its `scale`. The next `kubectl apply` puts the replicas back.
  while read -r deployment; do
    [ -n "$deployment" ] || continue
    kubectl patch "$deployment" -n "$APP_NAME" --type=merge -p '{"spec":{"replicas":0}}'
  done < <(kubectl get deployments -n "$APP_NAME" -o name)
  echo "--- Preview $APP_NAME sleeps; its data stays ---"
  exit 0
fi

if [ "$APP_TYPE" = "static" ]; then
  # shellcheck source=populate-static-s3.sh
  . "$SCRIPT_DIR/populate-static-s3.sh"
  echo "--- Purging preview S3 bucket data ---"
  static_s3_purge_bucket "$APP_NAME" "${APP_NAME}-s3"
fi
if kubectl get "s3bucket.s3.techtailors.net/${APP_NAME}-objects" -n "$APP_NAME" >/dev/null 2>&1; then
  # app.objectStorage: Garage keeps a non-empty bucket when the S3Bucket goes.
  # shellcheck source=populate-static-s3.sh
  . "$SCRIPT_DIR/populate-static-s3.sh"
  echo "--- Purging preview object storage bucket ---"
  static_s3_purge_bucket "$APP_NAME" "${APP_NAME}-objects"
fi

if [ "$APP_TYPE" = "static" ]; then
  kubectl delete "s3bucket.s3.techtailors.net/${APP_NAME}" -n "$APP_NAME" --ignore-not-found=true
fi

echo "--- Removing preview namespace and RBAC for $APP_NAME ---"
push_remove_preview "$BASE_APP_NAME" "$APP_NAME"
echo "--- Preview $APP_NAME removed ---"
