#!/usr/bin/env bash
# Ensure a docker-registry pull secret exists in the app namespace.
# Expects APP_NAME. Skips static S3 deploys (APP_TYPE=static).
# Optional: REGISTRY_PULL_USER/PASSWORD, CI_REGISTRY*, REGISTRY_PULL_SERVER.

registry_host() {
  local url="${1:-${CI_REGISTRY:-}}"
  printf '%s' "${url%%/*}"
}

resolve_registry_pull_credentials() {
  if [ -n "${REGISTRY_PULL_USER:-}" ] && [ -n "${REGISTRY_PULL_PASSWORD:-}" ]; then
    REGISTRY_PULL_SERVER="${REGISTRY_PULL_SERVER:-$(registry_host "${CI_REGISTRY:-}")}"
    return 0
  fi
  if [ -n "${CI_REGISTRY:-}" ] && [ -n "${CI_REGISTRY_PASSWORD:-}" ]; then
    echo "WARNING: REGISTRY_PULL_USER/REGISTRY_PULL_PASSWORD not set; using CI job token." >&2
    echo "Job tokens expire when the pipeline finishes — set a deploy token on the slopkit group." >&2
    REGISTRY_PULL_USER="${CI_REGISTRY_USER:-gitlab-ci-token}"
    REGISTRY_PULL_PASSWORD="$CI_REGISTRY_PASSWORD"
    REGISTRY_PULL_SERVER="$(registry_host "$CI_REGISTRY")"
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
