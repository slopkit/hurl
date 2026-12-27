#!/usr/bin/env bash
# Tear down a GitLab preview environment. Refuses to run unless this is a preview.
# For static previews, purge S3 objects before deleting the S3Bucket.
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=preview.sh
. "$SCRIPT_DIR/preview.sh"

if ! push_is_preview; then
  echo "ERROR: refusing to destroy a non-preview environment (set PUSH_PREVIEW=1)" >&2
  exit 1
fi

APP_NAME="${PUSH_APP_NAME:-${APP_NAME:-}}"
APP_TYPE="${PUSH_APP_TYPE:-${APP_TYPE:-}}"

# A stop job does not receive the review job's dotenv, so PUSH_APP_NAME is
# usually unset there. Derive the preview name from deploy.nix the way
# deploy.sh does.
if [ -z "$APP_NAME" ] && [ -n "${DEPLOY_NIX:-}" ]; then
  # shellcheck source=lib/push-clone.sh
  . "$SCRIPT_DIR/lib/push-clone.sh"
  PUSH_FLAKE="$(resolve_push_flake_path "$ROOT")"
  deploy_nix_abs="$(realpath "$DEPLOY_NIX")"
  app_json="$(nix eval --impure --json --expr "
    let deployLib = import \"${PUSH_FLAKE}/lib/normalize-deploy.nix\" {};
    in deployLib.listDeployApp (/. + \"${deploy_nix_abs#/}\")
  ")"
  base_name="$(jq -r '.name' <<<"$app_json")"
  APP_TYPE="${APP_TYPE:-$(jq -r '.type' <<<"$app_json")}"
  preview_limit=63
  if [ "$APP_TYPE" = "static" ]; then
    preview_limit="$(push_preview_name_limit "${PUSH_PREVIEW_ROOT_DOMAIN:-${PUSH_ROOT_DOMAIN:-}}")"
  fi
  APP_NAME="$(push_preview_app_name "$base_name" "${CI_COMMIT_REF_SLUG:-${CI_ENVIRONMENT_SLUG:-preview}}" "$preview_limit")"
  echo "Preview app (from $DEPLOY_NIX): $APP_NAME"
fi

if [ -z "$APP_NAME" ]; then
  echo "ERROR: PUSH_APP_NAME is required" >&2
  exit 1
fi
if [[ "$APP_NAME" != *-rev-* ]]; then
  echo "ERROR: refusing to destroy '$APP_NAME' (not a preview app name)" >&2
  exit 1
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

if ! kubectl get namespace "$APP_NAME" >/dev/null 2>&1; then
  # Either the preview never deployed, or this job derived a different name
  # than the deploy did (the bug that left static previews running).
  echo "WARNING: namespace $APP_NAME does not exist; nothing to stop under that name" >&2
  kubectl get namespaces -o name | sed -n "s|^namespace/\(${APP_NAME%%-rev-*}-rev-.*\)|  existing preview: \1|p" >&2 || true
fi

echo "--- Deleting preview resources for $APP_NAME ---"
if [ "$APP_TYPE" = "static" ]; then
  kubectl delete "s3bucket.s3.techtailors.net/${APP_NAME}" -n "$APP_NAME" --ignore-not-found=true
  kubectl delete ingress "$APP_NAME" -n garage --ignore-not-found=true
  kubectl delete ingress "${APP_NAME}-aliases" -n garage --ignore-not-found=true
  for middleware in redirect-primary cors compress; do
    kubectl delete "middleware.traefik.io/${APP_NAME}-${middleware}" -n garage --ignore-not-found=true
  done
fi
kubectl delete namespace "$APP_NAME" --ignore-not-found=true --wait=false
echo "--- Preview $APP_NAME removed ---"
