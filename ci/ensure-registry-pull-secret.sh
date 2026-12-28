#!/usr/bin/env bash
# Ensure a docker-registry pull secret exists in the app namespace.
# Expects APP_NAME. Skips static S3 deploys (APP_TYPE=static).
# Optional: REGISTRY_PULL_USER/PASSWORD, REGISTRY_PULL_SERVER; else the run's own
# registry sign-in (lib/ci-env.sh).
# shellcheck source=lib/ci-env.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/ci-env.sh"

registry_host() {
  local url="${1:-$(ci_registry)}"
  printf '%s' "${url%%/*}"
}

resolve_registry_pull_credentials() {
  if [ -n "${REGISTRY_PULL_USER:-}" ] && [ -n "${REGISTRY_PULL_PASSWORD:-}" ]; then
    REGISTRY_PULL_SERVER="${REGISTRY_PULL_SERVER:-$(registry_host)}"
    return 0
  fi
  if [ -n "$(ci_registry)" ] && [ -n "$(ci_registry_password)" ]; then
    echo "WARNING: REGISTRY_PULL_USER/REGISTRY_PULL_PASSWORD not set; using the token of this run." >&2
    echo "It ends with the run, and a pod that pulls later is refused: set both to a token that may read the images, such as a GitLab deploy token." >&2
    REGISTRY_PULL_USER="$(ci_registry_user)"
    REGISTRY_PULL_PASSWORD="$(ci_registry_password)"
    REGISTRY_PULL_SERVER="$(registry_host)"
    return 0
  fi
  return 1
}

ensure_registry_pull_secret() {
  if [ "${APP_TYPE:-}" = "static" ]; then
    return 0
  fi
  resolve_registry_pull_credentials || return 0
  command -v kubectl >/dev/null 2>&1 || return 0

  echo ""
  echo "--- Ensuring registry pull secret in namespace $APP_NAME ---"
  kubectl create namespace "$APP_NAME" --dry-run=client -o yaml | kubectl apply -f -
  kubectl create secret docker-registry gitlab-registry \
    --docker-server="$REGISTRY_PULL_SERVER" \
    --docker-username="$REGISTRY_PULL_USER" \
    --docker-password="$REGISTRY_PULL_PASSWORD" \
    -n "$APP_NAME" --dry-run=client -o yaml | kubectl apply -f -
  kubectl patch serviceaccount default -n "$APP_NAME" \
    -p '{"imagePullSecrets":[{"name":"gitlab-registry"}]}' 2>/dev/null \
    || kubectl patch serviceaccount default -n "$APP_NAME" \
    --type=json \
    -p='[{"op":"add","path":"/imagePullSecrets/-","value":{"name":"gitlab-registry"}}]' 2>/dev/null \
    || true
}
