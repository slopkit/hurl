#!/usr/bin/env bash
# Client for the privileged Push provisioner service (server-vm/provisioner).
# Every privileged operation a deploy, wait, stop-preview or image import needs
# goes through this API, authenticated with the app's provisioning token.

push_provision_slug() {
  printf '%s' "${1:?app name required}" | tr '[:lower:]' '[:upper:]' | tr -c 'A-Z0-9' '_'
}

push_provision_url() {
  if [ -z "${PUSH_PROVISION_URL:-}" ]; then
    echo "ERROR: PUSH_PROVISION_URL is not set; it must point at the Push provisioner service" >&2
    return 1
  fi
  printf '%s' "${PUSH_PROVISION_URL%/}"
}

# Token for app $1: PUSH_PROVISION_TOKEN_<SLUG>, then PUSH_PROVISION_TOKEN.
push_provision_token() {
  local app="${1:?app name required}" slug var
  slug="$(push_provision_slug "$app")"
  var="PUSH_PROVISION_TOKEN_${slug}"
  if [ -n "${!var:-}" ]; then
    printf '%s' "${!var}"
    return 0
  fi
  if [ -n "${PUSH_PROVISION_TOKEN:-}" ]; then
    printf '%s' "${PUSH_PROVISION_TOKEN}"
    return 0
  fi
  echo "ERROR: no provisioning token for app '$app': set $var (or PUSH_PROVISION_TOKEN)" >&2
  echo "  Provisioning and tokens are described in docs/guide.md#deploy-credentials-and-provisioning" >&2
  return 1
}

# push_provision_json <app> <method> <path> <json-body>
# Like push_provision_api but prints the response body on stdout (errors on stderr).
push_provision_json() {
  local app="$1" method="$2" path="$3" body="${4:-}" url token code tmp
  url="$(push_provision_url)" || return 1
  token="$(push_provision_token "$app")" || return 1
  tmp="$(mktemp)"
  if ! code="$(curl -sS -o "$tmp" -w '%{http_code}' -X "$method" \
    -H "Authorization: Bearer ${token}" \
    -H 'Content-Type: application/json' \
    --data "$body" "${url}${path}")"; then
    rm -f "$tmp"
    echo "ERROR: provisioner request ${method} ${path} failed" >&2
    return 1
  fi
  if [ "$code" -lt 200 ] || [ "$code" -ge 300 ]; then
    echo "ERROR: provisioner ${method} ${path} returned HTTP ${code}: $(cat "$tmp")" >&2
    rm -f "$tmp"
    return 1
  fi
  cat "$tmp"
  rm -f "$tmp"
}

# push_provision_upload <app> <path> <file>
push_provision_upload() {
  local app="$1" path="$2" file="$3" url token tmp code
  url="$(push_provision_url)" || return 1
  token="$(push_provision_token "$app")" || return 1
  tmp="$(mktemp)"
  if ! code="$(curl -sS -o "$tmp" -w '%{http_code}' -X POST \
    -H "Authorization: Bearer ${token}" \
    -H 'Content-Type: application/octet-stream' \
    --data-binary "@${file}" "${url}${path}")"; then
    rm -f "$tmp"
    echo "ERROR: provisioner upload ${path} failed" >&2
    return 1
  fi
  if [ "$code" -lt 200 ] || [ "$code" -ge 300 ]; then
    echo "ERROR: provisioner upload ${path} returned HTTP ${code}: $(cat "$tmp")" >&2
    rm -f "$tmp"
    return 1
  fi
  cat "$tmp"
  rm -f "$tmp"
}

# Where no provisioner can be reached, as in most Checks of Pile, the project
# gives its previews an account that makes and removes their namespaces itself:
# PUSH_PREVIEW_KUBECONFIG, set by run-pile.sh only. Same results as below.
push_own_preview_kubeconfig() {
  local preview="$1" mode="$2" out="$3"
  if ! kubectl --kubeconfig "$PUSH_PREVIEW_KUBECONFIG" get namespace "$preview" >/dev/null 2>&1; then
    [ "$mode" = ensure ] || return 3
    kubectl --kubeconfig "$PUSH_PREVIEW_KUBECONFIG" create namespace "$preview" >&2 || return 1
  fi
  cat "$PUSH_PREVIEW_KUBECONFIG" >"$out"
  chmod 600 "$out"
}

# push_fetch_preview_kubeconfig <app> <preview> <ensure|credential> <outfile>
# Returns 0 with the kubeconfig written to outfile, 3 when the preview does not
# exist (credential mode only), 1 on any other failure.
push_fetch_preview_kubeconfig() {
  local app="${1:?app required}" preview="${2:?preview required}" mode="$3" out="$4"
  local url token body tmp code

  if [ -n "${PUSH_PREVIEW_KUBECONFIG:-}" ]; then
    push_own_preview_kubeconfig "$preview" "$mode" "$out"
    return
  fi

  url="$(push_provision_url)" || return 1
  token="$(push_provision_token "$app")" || return 1
  body="$(jq -n --arg app "$app" --arg preview "$preview" '{app: $app, preview: $preview}')"
  tmp="$(mktemp)"
  if ! code="$(curl -sS -o "$tmp" -w '%{http_code}' -X POST \
    -H "Authorization: Bearer ${token}" \
    -H 'Content-Type: application/json' \
    --data "$body" "${url}/v1/preview/${mode}")"; then
    rm -f "$tmp"
    echo "ERROR: provisioner request /v1/preview/${mode} failed" >&2
    return 1
  fi
  if [ "$code" = "404" ] && [ "$mode" = "credential" ]; then
    rm -f "$tmp"
    return 3
  fi
  if [ "$code" -lt 200 ] || [ "$code" -ge 300 ]; then
    echo "ERROR: provisioner /v1/preview/${mode} returned HTTP ${code}: $(cat "$tmp")" >&2
    rm -f "$tmp"
    return 1
  fi

  if ! jq -er '.kubeconfig' "$tmp" >"$out"; then
    echo "ERROR: provisioner /v1/preview/${mode} response has no kubeconfig" >&2
    rm -f "$tmp"
    return 1
  fi
  chmod 600 "$out"
  rm -f "$tmp"
}

# push_remove_preview <app> <preview>
push_remove_preview() {
  local app="${1:?app required}" preview="${2:?preview required}" body
  if [ -n "${PUSH_PREVIEW_KUBECONFIG:-}" ]; then
    kubectl --kubeconfig "$PUSH_PREVIEW_KUBECONFIG" delete namespace "$preview" --ignore-not-found=true --wait=false
    return
  fi
  body="$(jq -n --arg app "$app" --arg preview "$preview" '{app: $app, preview: $preview}')"
  push_provision_json "$app" POST /v1/preview/remove "$body" >/dev/null
}
