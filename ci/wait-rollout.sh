#!/usr/bin/env bash
# Wait until the app's Kubernetes rollout (or S3Bucket) is ready.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/push-clone.sh
. "$SCRIPT_DIR/lib/push-clone.sh"
# shellcheck source=lib/provision-client.sh
. "$SCRIPT_DIR/lib/provision-client.sh"
# shellcheck source=lib/deploy-credentials.sh
. "$SCRIPT_DIR/lib/deploy-credentials.sh"
# shellcheck source=ensure-registry-pull-secret.sh
. "$SCRIPT_DIR/ensure-registry-pull-secret.sh"

load_wait_app() {
  local deploy_nix="${1:?deploy.nix path required}"
  DEPLOY_NIX_ABS="$(realpath "$deploy_nix")"
  PUSH_FLAKE="$(resolve_push_flake_path "$(git rev-parse --show-toplevel 2>/dev/null || pwd)")" || return 1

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
  BASE_APP_NAME="$APP_NAME"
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
    if [ -n "${PUSH_APP_NAME:-}" ]; then
      # The deploy job's dotenv carries the exact preview name it applied.
      APP_NAME="$PUSH_APP_NAME"
    else
      preview_limit=63
      if [ "$APP_TYPE" = "static" ]; then
        preview_limit="$(push_preview_name_limit "${PUSH_PREVIEW_ROOT_DOMAIN:-${PUSH_ROOT_DOMAIN:-}}")"
      fi
      APP_NAME="$(push_preview_app_name "$APP_NAME" "$(ci_preview_slug)" "$preview_limit")" || return 1
    fi
  fi
}

rollout_timeout() {
  printf '%s' "${PUSH_ROLLOUT_TIMEOUT:-180s}"
}

# kubectl reports "exceeded its progress deadline" immediately for a Deployment
# whose last rollout never became ready, even when the Deployment is Available
# now and nothing changed. That stale verdict is not a failed deploy: it is what
# reddened a daily maintenance schedule three times in a row. Pass only when the
# controller has observed the current generation and the Deployment is
# Available; otherwise show the real state and fail.
deployment_currently_available() {
  local name="$1" ns="$2" gen observed available
  gen="$(kubectl get deployment "$name" -n "$ns" -o jsonpath='{.metadata.generation}' 2>/dev/null || true)"
  observed="$(kubectl get deployment "$name" -n "$ns" -o jsonpath='{.status.observedGeneration}' 2>/dev/null || true)"
  available="$(kubectl get deployment "$name" -n "$ns" -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || true)"
  [ -n "$gen" ] && [ "$gen" = "$observed" ] && [ "$available" = "True" ]
}

wait_deployment() {
  local name="$1" ns="$2" timeout="$3" output
  if output="$(kubectl rollout status "deployment/${name}" -n "$ns" --timeout="$timeout" 2>&1)"; then
    printf '%s\n' "$output"
    return 0
  fi
  printf '%s\n' "$output" >&2
  if deployment_currently_available "$name" "$ns"; then
    echo "=== ${name} is Available at its current generation; the rollout verdict is from an earlier attempt ==="
    return 0
  fi
  echo "=== ${name} is not ready; deployment and pod state follow ===" >&2
  kubectl get deployment "$name" -n "$ns" -o wide >&2 || true
  kubectl describe deployment "$name" -n "$ns" | tail -n 40 >&2 || true
  kubectl get pods -n "$ns" -o wide >&2 || true
  return 1
}

# Without REGISTRY_PULL_USER the deploy job writes the pull secret from its own
# CI job token, and GitLab revokes that token when the deploy job ends. A pod
# that pulls later gets 401 and stays in ImagePullBackOff until the wait times
# out. Rewrite the secret from this job's token, which stays valid while the
# wait runs, and restart pods stuck pulling. Best effort: the wait reports
# whatever is still wrong.
renew_job_token_pull_secret() {
  local ns="$1" stuck
  [ -z "${REGISTRY_PULL_USER:-}" ] || return 0
  [ -n "$(ci_registry_password)" ] || return 0
  APP_NAME="$ns" ensure_registry_pull_secret >/dev/null 2>&1 || return 0
  stuck="$(kubectl get pods -n "$ns" -o json 2>/dev/null | jq -r '
    .items[]
    | select(any((.status.containerStatuses // [])[], (.status.initContainerStatuses // [])[];
        .state.waiting.reason == "ErrImagePull" or .state.waiting.reason == "ImagePullBackOff"))
    | .metadata.name' 2>/dev/null || true)"
  [ -n "$stuck" ] || return 0
  echo "Renewed the job-token pull secret; restarting pods stuck pulling: $(tr '\n' ' ' <<<"$stuck")"
  # shellcheck disable=SC2086
  kubectl delete pod -n "$ns" --wait=false $stuck >/dev/null 2>&1 || true
}

resolve_wait_credential() {
  local temp=""
  if push_is_preview; then
    temp="$(mktemp "${TMPDIR:-/tmp}/push-kubeconfig.XXXXXX")"
    if ! push_resolve_deploy_kubeconfig "$APP_NAME" preview "$BASE_APP_NAME" "$temp" >/dev/null; then
      rm -f "$temp"
      return 1
    fi
    PUSH_TEMP_KUBECONFIG="$temp"
  else
    if ! KUBECONFIG="$(push_resolve_deploy_kubeconfig "$APP_NAME" production "$BASE_APP_NAME")"; then
      return 1
    fi
    export KUBECONFIG
  fi
  if [ -n "${PUSH_TEMP_KUBECONFIG:-}" ]; then
    KUBECONFIG="$PUSH_TEMP_KUBECONFIG"
    export KUBECONFIG
  fi
  echo "  credential: scoped kubeconfig for namespace $APP_NAME"
}

wait_for_rollout() {
  local deploy_nix="${1:-${DEPLOY_NIX:?DEPLOY_NIX is required}}"
  load_wait_app "$deploy_nix" || return 1
  wait_rollout_loaded
}

wait_rollout_loaded() {
  local timeout
  timeout="$(rollout_timeout)"

  echo "=== Waiting for $APP_NAME ($APP_TYPE) ==="
  if [ "$APP_TYPE" = "static" ]; then
    if ! kubectl wait --for=jsonpath='{.status.ready}'=true \
      "s3bucket.s3.techtailors.net/${APP_NAME}" -n "$APP_NAME" --timeout="$timeout"; then
      echo "=== S3Bucket ${APP_NAME} did not become ready; bucket and namespace state follow ===" >&2
      kubectl get "s3bucket.s3.techtailors.net/${APP_NAME}" -n "$APP_NAME" -o wide >&2 || true
      kubectl describe "s3bucket.s3.techtailors.net/${APP_NAME}" -n "$APP_NAME" >&2 || true
      kubectl get events -n "$APP_NAME" --sort-by=.lastTimestamp 2>/dev/null | tail -n 30 >&2 || true
      return 1
    fi
    return 0
  fi

  renew_job_token_pull_secret "$APP_NAME"

  if [ "$(jq 'length' <<<"$COMPONENTS_JSON")" -gt 0 ]; then
    while read -r name; do
      # Explicit: a caller that tests this function (deploy.sh does, before it
      # prunes) runs it with errexit off, and the loop would go on.
      wait_deployment "$name" "$APP_NAME" "$timeout" || return 1
    done < <(jq -r 'keys[]' <<<"$COMPONENTS_JSON")
    return 0
  fi

  wait_deployment "$APP_NAME" "$APP_NAME" "$timeout"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  load_wait_app "${1:-${DEPLOY_NIX:?DEPLOY_NIX is required}}" || exit 1
  resolve_wait_credential || exit 1
  trap 'if [ -n "${PUSH_TEMP_KUBECONFIG:-}" ]; then rm -f "$PUSH_TEMP_KUBECONFIG"; fi' EXIT
  wait_rollout_loaded
fi
