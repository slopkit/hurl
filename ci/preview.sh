#!/usr/bin/env bash
# GitLab preview / review-app helpers. Sourced by deploy.sh and stop-preview.sh.

push_is_preview() {
  [ "${PUSH_PREVIEW:-}" = "1" ] || [ "${PUSH_PREVIEW:-}" = "true" ] ||
    [[ "${CI_ENVIRONMENT_NAME:-}" == review/* ]]
}

push_preview_dns_label() {
  local s="${1:?}"
  s="$(printf '%s' "$s" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-')"
  while [[ "$s" == *--* ]]; do
    s="${s//--/-}"
  done
  s="${s#-}"
  s="${s%-}"
  printf '%s' "$s"
}

push_preview_app_name() {
  local base slug name
  base="$(push_preview_dns_label "${1:?}")"
  slug="$(push_preview_dns_label "${2:?}")"
  name="${base}-rev-${slug}"
  name="$(printf '%s' "$name" | cut -c1-63)"
  name="${name%-}"
  printf '%s\n' "$name"
}

push_preview_environment_url() {
  local name="${1:?}" domain="${2:?}"
  if [[ "$domain" == *nip.io* ]]; then
    printf 'http://%s.%s:%s/\n' "$name" "$domain" "${VM_HTTP_PORT:-18080}"
  else
    printf 'https://%s.%s/\n' "$name" "$domain"
  fi
}

write_preview_dotenv() {
  push_is_preview || return 0
  local dest="${1:-${CI_PROJECT_DIR:-.}/push-environment.env}"
  cat >"$dest" <<EOF
PUSH_PREVIEW=1
PUSH_APP_NAME=${APP_NAME}
PUSH_APP_TYPE=${APP_TYPE}
PUSH_ENVIRONMENT_URL=$(push_preview_environment_url "$APP_NAME" "$DEPLOY_ROOT_DOMAIN")
EOF
}
