#!/usr/bin/env bash
# Wait until the app's Kubernetes rollout (or S3Bucket) is ready.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

resolve_push_flake_path() {
  local clone_dir="${PUSH_CLONE_DIR:-.push}"
  local repo_root
  repo_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
  if [ -n "${PUSH_FLAKE:-}" ] && [ -f "${PUSH_FLAKE}/flake.nix" ]; then
    realpath "$PUSH_FLAKE"
    return 0
  fi
  if [ -f "${clone_dir}/flake.nix" ]; then
    realpath "$clone_dir"
    return 0
  fi
  if [ -f "${repo_root}/flake.nix" ] && [ -f "${repo_root}/modules/app.nix" ]; then
    realpath "$repo_root"
    return 0
  fi
  echo "ERROR: No SlopKit Push flake found (${clone_dir} checkout missing?)" >&2
  return 1
}

load_wait_app() {
  local deploy_nix="${1:?deploy.nix path required}"
  DEPLOY_NIX_ABS="$(realpath "$deploy_nix")"
  PUSH_FLAKE="$(resolve_push_flake_path)" || return 1

  local app_json
  app_json="$(nix eval --impure --json --expr "
    let
      deployLib = import \"${PUSH_FLAKE}/lib/normalize-deploy.nix\" {};
    in deployLib.listDeployApp (/. + \"${DEPLOY_NIX_ABS#/}\")
  ")" || {
    echo "ERROR: failed to evaluate $deploy_nix" >&2
    return 1
  }

  APP_NAME="$(jq -r '.name' <<<"$app_json")"
  APP_TYPE="$(jq -r '.type' <<<"$app_json")"
  COMPONENTS_JSON="$(jq -c '.components' <<<"$app_json")"

  if [ -z "$APP_NAME" ] || [ "$APP_NAME" = "null" ]; then
    echo "ERROR: app.name missing from $deploy_nix" >&2
    return 1
  fi
  if [ -z "$APP_TYPE" ] || [ "$APP_TYPE" = "null" ]; then
    echo "ERROR: app.type missing from $deploy_nix" >&2
    return 1
  fi

  # shellcheck source=preview.sh
  . "${SCRIPT_DIR}/preview.sh"
  if push_is_preview; then
    APP_NAME="$(push_preview_app_name "$APP_NAME" "${CI_COMMIT_REF_SLUG:-${CI_ENVIRONMENT_SLUG:-preview}}")"
  fi
}

rollout_timeout() {
  printf '%s' "${PUSH_ROLLOUT_TIMEOUT:-180s}"
}

ssh_common_opts() {
  local opts=(-p "${DEPLOY_SSH_PORT:-22}" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
  if [ -n "${SSH_KEY:-}" ]; then
    opts=(-i "$SSH_KEY" "${opts[@]}")
  fi
  printf '%s\n' "${opts[@]}"
}

prepare_wait_kubeconfig() {
  if [ -n "${KUBECONFIG:-}" ] && [ -r "${KUBECONFIG}" ]; then
    return 0
  fi
  local host="${1:-${VM_HOST:-${DEPLOY_HOST:-}}}"
  [ -n "$host" ] || return 0

  if [ -z "${DEPLOY_SSH_PORT:-}" ] && [[ "$host" == *"127.0.0.1"* ]]; then
    DEPLOY_SSH_PORT=2222
  fi

  local ssh_opts
  mapfile -t ssh_opts < <(ssh_common_opts)
  KUBECONFIG="$(mktemp)"
  ssh "${ssh_opts[@]}" "$host" "cat /etc/rancher/k3s/k3s.yaml" >"$KUBECONFIG"
  chmod 600 "$KUBECONFIG"
  sed -i "s#:6443#:${DEPLOY_K8S_PORT:-16443}#" "$KUBECONFIG"
  export KUBECONFIG
}

wait_for_rollout() {
  local deploy_nix="${1:-${DEPLOY_NIX:?DEPLOY_NIX is required}}"
  load_wait_app "$deploy_nix" || return 1

  local timeout
  timeout="$(rollout_timeout)"

  echo "=== Waiting for $APP_NAME ($APP_TYPE) ==="
  if [ "$APP_TYPE" = "static" ]; then
    kubectl wait --for=jsonpath='{.status.ready}'=true \
      "s3bucket.s3.techtailors.net/${APP_NAME}" -n "$APP_NAME" --timeout="$timeout"
    return 0
  fi

  if [ "$(jq 'length' <<<"$COMPONENTS_JSON")" -gt 0 ]; then
    while read -r name; do
      kubectl rollout status "deployment/${name}" -n "$APP_NAME" --timeout="$timeout"
    done < <(jq -r 'keys[]' <<<"$COMPONENTS_JSON")
    return 0
  fi

  kubectl rollout status "deployment/${APP_NAME}" -n "$APP_NAME" --timeout="$timeout"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  VM_HOST="${2:-${DEPLOY_HOST:-}}"
  prepare_wait_kubeconfig "$VM_HOST"
  wait_for_rollout "${1:-${DEPLOY_NIX:-}}"
fi
