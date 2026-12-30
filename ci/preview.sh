#!/usr/bin/env bash
# Preview (review app) helpers. Sourced by deploy.sh, wait-rollout.sh and stop-preview.sh.
# shellcheck source=lib/ci-env.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/ci-env.sh"

push_is_preview() {
  [ "${PUSH_PREVIEW:-}" = "1" ] || [ "${PUSH_PREVIEW:-}" = "true" ] ||
    [[ "$(ci_environment)" == review/* ]]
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

# S3 bucket names are capped at 63 bytes, and the static backend uses
# "<app>.<rootDomain>" as the bucket. Leave room for the dot and the domain so
# a long branch slug cannot produce a bucket the S3 operator will never create.
push_preview_name_limit() {
  local domain="${1:-}" limit=63
  if [ -n "$domain" ]; then
    limit=$((63 - 1 - ${#domain}))
  fi
  if [ "$limit" -lt 1 ]; then limit=1; fi
  printf '%s' "$limit"
}

# The preview name must keep the "<base>-rev-" prefix: the provisioner and
# stop-preview both rely on it to recognise a preview of its app. Truncate the
# branch slug instead of the prefix; fail when the base alone leaves no room.
push_preview_app_name() {
  local base slug prefix room limit="${3:-63}"
  base="$(push_preview_dns_label "${1:?}")"
  slug="$(push_preview_dns_label "${2:?}")"
  prefix="${base}-rev-"
  if [ "${#prefix}" -ge "$limit" ]; then
    echo "ERROR: app name '${base}' cannot form a preview name within ${limit} characters (needs '${prefix}' plus a slug)" >&2
    return 1
  fi
  room=$((limit - ${#prefix}))
  slug="$(printf '%s' "$slug" | cut -c1-"$room")"
  slug="${slug%-}"
  if [ -z "$slug" ]; then
    echo "ERROR: branch slug '${2:-}' leaves no room for a preview slug within ${limit} characters" >&2
    return 1
  fi
  printf '%s\n' "${prefix}${slug}"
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
  local dest url
  dest="${1:-$(ci_project_dir)/push-environment.env}"
  url="$(push_preview_environment_url "$APP_NAME" "$DEPLOY_ROOT_DOMAIN")"
  cat >"$dest" <<EOF
PUSH_PREVIEW=1
PUSH_APP_NAME=${APP_NAME}
PUSH_APP_TYPE=${APP_TYPE}
PUSH_ENVIRONMENT_URL=${url}
EOF
  ci_report_url "$url"
}
