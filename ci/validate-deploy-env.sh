#!/usr/bin/env bash
# Validate deploy.nix and export APP_* for the rest of deploy.
# Requires: DEPLOY_NIX, REPO_ROOT, and resolve_push_flake_path (from push-clone.sh).

validate_deploy_env() {
  DEPLOY_NIX_ABS="$(realpath "$DEPLOY_NIX")"
  PUSH_FLAKE="$(resolve_push_flake_path "$REPO_ROOT")" || exit 1

  local app_json empty=() env_json
  app_json="$(nix eval --impure --json --expr "
    let
      deployLib = import \"${PUSH_FLAKE}/lib/normalize-deploy.nix\" {};
    in deployLib.listDeployApp (/. + \"${DEPLOY_NIX_ABS#/}\")
  ")" || {
    echo "ERROR: failed to evaluate $DEPLOY_NIX" >&2
    exit 1
  }

  APP_NAME="$(jq -r '.name' <<<"$app_json")"
  APP_TYPE="$(jq -r '.type' <<<"$app_json")"
  COMPONENTS_JSON="$(jq -c '.components' <<<"$app_json")"
  FILES_SETUP="$(jq -r '.filesSetup // empty' <<<"$app_json")"
  DOCKERFILE="$(jq -r '.dockerfile' <<<"$app_json")"
  STATIC_PATHS_JSON="$(jq -c '.staticPaths' <<<"$app_json")"
  STATIC_ROOT="$(jq -r '.staticRoot' <<<"$app_json")"
  STATIC_UPLOAD="$(jq -r '.staticUpload' <<<"$app_json")"
  PREVIEW_DATA="$(jq -r '.previewData' <<<"$app_json")"
  local cors_enable
  cors_enable="$(jq -r '.corsEnable' <<<"$app_json")"
  BUILD_COMMAND="$(jq -r '.buildCommand' <<<"$app_json")"
  BUILD_PACKAGES_JSON="$(jq -c '.buildPackages' <<<"$app_json")"
  env_json="$(jq -c '.env' <<<"$app_json")"

  if [ -z "$APP_NAME" ] || [ "$APP_NAME" = "null" ]; then
    echo "ERROR: app.name missing from $DEPLOY_NIX" >&2
    exit 1
  fi
  if [ -z "$APP_TYPE" ] || [ "$APP_TYPE" = "null" ]; then
    echo "ERROR: app.type missing from $DEPLOY_NIX" >&2
    exit 1
  fi

  while read -r key; do
    local value
    value="$(jq -r --arg k "$key" '.[$k]' <<<"$env_json")"
    if [ -z "$value" ]; then
      empty+=("$key")
    fi
  done < <(jq -r 'keys[]' <<<"$env_json")

  if [ "${#empty[@]}" -gt 0 ]; then
    echo "ERROR: empty app.env values (set GitLab CI/CD variables for variables.* refs):" >&2
    printf '  - %s\n' "${empty[@]}" >&2
    exit 1
  fi

  if [ -n "$STATIC_ROOT" ]; then
    if [ "$APP_TYPE" != "static" ]; then
      echo "ERROR: app.staticRoot needs type = \"static\" (got $APP_TYPE)" >&2
      exit 1
    fi
    if [ "$(jq 'length' <<<"$STATIC_PATHS_JSON")" -gt 0 ]; then
      echo "ERROR: set app.staticRoot or app.staticPaths, not both" >&2
      exit 1
    fi
  fi
  if [ -n "$BUILD_COMMAND" ] && [ "$APP_TYPE" != "static" ]; then
    echo "ERROR: app.build.command needs type = \"static\" (got $APP_TYPE)" >&2
    exit 1
  fi
  if [ "$cors_enable" = "true" ] && [ "$APP_TYPE" != "static" ]; then
    echo "ERROR: app.cors.enable needs type = \"static\" (got $APP_TYPE)" >&2
    exit 1
  fi
  if [ "$STATIC_UPLOAD" = "false" ]; then
    if [ "$APP_TYPE" != "static" ]; then
      echo "ERROR: app.staticUpload needs type = \"static\" (got $APP_TYPE)" >&2
      exit 1
    fi
    if [ -n "$STATIC_ROOT" ] || [ -n "$BUILD_COMMAND" ] || [ "$(jq 'length' <<<"$STATIC_PATHS_JSON")" -gt 0 ]; then
      echo "ERROR: app.staticUpload = false uploads nothing; unset app.staticPaths, app.staticRoot and app.build.command" >&2
      exit 1
    fi
  fi

  local count
  count="$(jq 'length' <<<"$env_json")"
  if [ "$count" -gt 0 ]; then
    echo "--- Environment: ${count} variable(s) ---"
  fi

  export DEPLOY_NIX_ABS PUSH_FLAKE APP_NAME APP_TYPE COMPONENTS_JSON FILES_SETUP DOCKERFILE STATIC_PATHS_JSON \
    STATIC_ROOT STATIC_UPLOAD BUILD_COMMAND BUILD_PACKAGES_JSON
}
