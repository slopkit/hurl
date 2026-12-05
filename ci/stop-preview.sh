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

echo "--- Deleting preview resources for $APP_NAME ---"
if [ "$APP_TYPE" = "static" ]; then
  kubectl delete "s3bucket.s3.techtailors.net/${APP_NAME}" -n "$APP_NAME" --ignore-not-found=true
  kubectl delete ingress "$APP_NAME" -n garage --ignore-not-found=true
  kubectl delete ingress "${APP_NAME}-aliases" -n garage --ignore-not-found=true
  kubectl delete "middleware.traefik.io/${APP_NAME}-redirect-primary" -n garage --ignore-not-found=true
fi
kubectl delete namespace "$APP_NAME" --ignore-not-found=true --wait=false
echo "--- Preview $APP_NAME removed ---"
