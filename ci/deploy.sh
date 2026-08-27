#!/usr/bin/env bash
set -euo pipefail

# Usage: ./ci/deploy.sh <deploy-nix-path> [vm-host]
#
#   <deploy-nix-path>  Path to the deploy.nix file for the app
#   [vm-host]          SSH target for the k3s VM (user@host)
#
# Environment:
#   DOCKER_REGISTRY    Container registry (default: $CI_REGISTRY_IMAGE, else ghcr.io/push)
#   GIT_COMMIT         Image tag (default: git HEAD or "latest")
#   SSH_KEY            Path to SSH private key (default: test/state/ssh/id_ed25519 when present)
#   DEPLOY_SSH_PORT    SSH port (default: 2222 for 127.0.0.1)
#   KUBECONFIG         Optional local kubeconfig instead of SSH apply
#   CONTAINER_RUNTIME  Container CLI (default: podman)
#   CONTAINER_PLATFORM OCI platform for builds/pulls (default: linux/amd64)
#   PUSH_ROOT_DOMAIN  Ingress root domain (default: 127.0.0.1.nip.io for deploy@127.0.0.1)
#
# Example (monorepo):
#   ./ci/deploy.sh ./apps/my-app/deploy.nix deploy@127.0.0.1
#
# Example (multi-repo, run from app root):
#   ./ci/deploy.sh ./deploy.nix deploy@127.0.0.1

DEPLOY_NIX="${1:?"Usage: $0 <deploy-nix-path> [vm-host]"}"
VM_HOST="${2:-}"
APP_DIR="$(dirname "$DEPLOY_NIX")"
REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"

DEFAULT_SSH_KEY="$REPO_ROOT/test/state/ssh/id_ed25519"
if [ -z "${SSH_KEY:-}" ] && [ -f "$DEFAULT_SSH_KEY" ]; then
  SSH_KEY="$DEFAULT_SSH_KEY"
fi

if [ -z "${DEPLOY_SSH_PORT:-}" ] && [[ "${VM_HOST:-}" == *"127.0.0.1"* ]]; then
  DEPLOY_SSH_PORT=2222
fi

echo "=== Deploying $DEPLOY_NIX ==="
echo "  app dir:    $APP_DIR"
echo "  repo root:  $REPO_ROOT"

cd "$REPO_ROOT"

CONTAINER_RUNTIME="${CONTAINER_RUNTIME:-podman}"
CONTAINER_PLATFORM="${CONTAINER_PLATFORM:-linux/amd64}"
STATIC_NGINX_IMAGE="docker.io/library/nginx:1.27.4-alpine"

ssh_common_opts() {
  local opts=(-p "${DEPLOY_SSH_PORT:-22}" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
  if [ -n "${SSH_KEY:-}" ]; then
    opts=(-i "$SSH_KEY" "${opts[@]}")
  fi
  printf '%s\n' "${opts[@]}"
}

import_image_to_vm() {
  local ssh_opts
  mapfile -t ssh_opts < <(ssh_common_opts)

  import_via() {
    local target="$1" remote_cmd="$2"
    "$CONTAINER_RUNTIME" save "$IMAGE" | ssh "${ssh_opts[@]}" "$target" "$remote_cmd"
  }

  import_via "$VM_HOST" "sudo -n k3s ctr images import -"
}

can_import_image_locally() {
  command -v kubectl >/dev/null 2>&1 || return 1
  if [ -n "${KUBECONFIG:-}" ] && [ -r "${KUBECONFIG}" ]; then
    return 0
  fi
  if [ -r /etc/rancher/k3s/k3s.yaml ]; then
    return 0
  fi
  return 1
}

import_image_locally() {
  echo "--- Importing image directly into local k3s ---"
  local k3s_ctr=(k3s ctr)
  if ! command -v k3s >/dev/null 2>&1; then
    if command -v sudo >/dev/null 2>&1; then
      k3s_ctr=(sudo -n k3s ctr)
    else
      return 1
    fi
  fi
  if "$CONTAINER_RUNTIME" save "$IMAGE" | "${k3s_ctr[@]}" images import -; then
    echo "Imported: $IMAGE"
    return 0
  fi
  if command -v sudo >/dev/null 2>&1; then
    if "$CONTAINER_RUNTIME" save "$IMAGE" | sudo -n k3s ctr images import -; then
      echo "Imported: $IMAGE"
      return 0
    fi
  fi
  return 1
}

import_image_after_push_failure() {
  echo "Push failed; importing image directly into the cluster..."
  if [ -n "$VM_HOST" ]; then
    import_image_to_vm
    return 0
  fi
  if can_import_image_locally; then
    import_image_locally
    return 0
  fi
  echo "ERROR: image push failed and no VM host was provided for image import"
  exit 1
}

resolve_root_domain() {
  if [ -n "${PUSH_ROOT_DOMAIN:-}" ]; then
    printf '%s' "$PUSH_ROOT_DOMAIN"
  elif [[ "${VM_HOST:-}" == *"127.0.0.1"* ]]; then
    printf '%s' "127.0.0.1.nip.io"
  else
    printf '%s' "apps.example.com"
  fi
}

deploy_nix_type_is() {
  [ "${APP_TYPE:?}" = "$1" ]
}

ensure_static_image_on_vm() {
  if [ -z "$VM_HOST" ] || ! deploy_nix_type_is "static-nginx"; then
    return 0
  fi

  local ssh_opts
  mapfile -t ssh_opts < <(ssh_common_opts)

  echo ""
  echo "--- Ensuring $STATIC_NGINX_IMAGE ($CONTAINER_PLATFORM) on cluster ---"
  ssh "${ssh_opts[@]}" "$VM_HOST" "
    sudo -n k3s ctr images rm docker.io/library/nginx:alpine 2>/dev/null || true
    sudo -n k3s ctr images rm $STATIC_NGINX_IMAGE 2>/dev/null || true
    sudo -n k3s ctr images pull --platform $CONTAINER_PLATFORM $STATIC_NGINX_IMAGE
  "
}

refresh_vm_welcome() {
  [ -n "$VM_HOST" ] || return 0
  local ssh_opts
  mapfile -t ssh_opts < <(ssh_common_opts)
  ssh "${ssh_opts[@]}" "$VM_HOST" "sudo -n systemctl start push-apps-welcome.service" 2>/dev/null || true
}

print_vm_welcome() {
  [ -n "$VM_HOST" ] || return 0
  local ssh_opts
  mapfile -t ssh_opts < <(ssh_common_opts)
  echo ""
  echo "--- Deployed app links (VM console banner) ---"
  ssh "${ssh_opts[@]}" "$VM_HOST" "cat /run/issue 2>/dev/null || cat /etc/issue" 2>/dev/null || true
}

prepare_nginx_static_config() {
  local dockerfile_path="$1"
  local push_dir
  push_dir="$(resolve_push_flake_path 2>/dev/null || echo "${PUSH_FLAKE:-${PUSH_CLONE_DIR:-.push}}")"

  if ! grep -qiE 'FROM[[:space:]]+nginx' "$dockerfile_path" 2>/dev/null; then
    return 0
  fi

  local nginx_conf="$push_dir/ci/nginx-static.conf"
  if [ ! -f "$nginx_conf" ]; then
    echo "WARNING: nginx-based Dockerfile but $nginx_conf not found; using stock nginx config" >&2
    return 0
  fi

  cp "$nginx_conf" "$REPO_ROOT/.push-nginx-default.conf"
  echo "  nginx config: $nginx_conf"
}

echo ""
echo "--- Generating manifests ---"

BUILD_DIR=$(mktemp -d)
cleanup() {
  rm -rf "$BUILD_DIR"
}
trap cleanup EXIT

if [ ! -f flake.nix ]; then
  echo "ERROR: No flake.nix found in $REPO_ROOT"
  exit 1
fi

DEPLOY_ROOT_DOMAIN="$(resolve_root_domain)"
echo "  root domain: $DEPLOY_ROOT_DOMAIN"

resolve_manifests() {
  if [ -f "$BUILD_DIR/result/manifests.json" ]; then
    printf '%s' "$BUILD_DIR/result/manifests.json"
  elif [ -f "$BUILD_DIR/result" ]; then
    printf '%s' "$BUILD_DIR/result"
  elif [ -d "$BUILD_DIR/result" ]; then
    printf '%s' "$BUILD_DIR/result"
  else
    echo "ERROR: No build output found at $BUILD_DIR/result" >&2
    return 1
  fi
}

apply_manifests() {
  local manifest push_dir
  manifest="$(resolve_manifests)" || exit 1
  push_dir="$(resolve_push_flake_path 2>/dev/null || echo "${PUSH_FLAKE:-${PUSH_CLONE_DIR:-.push}}")"
  # shellcheck source=apply-manifests.sh
  . "${push_dir}/ci/apply-manifests.sh"
  apply_k8s_manifests "$manifest"
}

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
  is_static_s3_deploy && return 0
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

# App flakes depend on SlopKit Push as a flake input. In CI we clone the matching
# component version to .push and load that flake directly for manifest generation.
resolve_push_flake_path() {
  local clone_dir="${PUSH_CLONE_DIR:-.push}"
  if [ -f "${clone_dir}/flake.nix" ]; then
    realpath "$clone_dir"
    return 0
  fi
  if [ -f "${REPO_ROOT}/flake.nix" ] && [ -f "${REPO_ROOT}/modules/app.nix" ]; then
    realpath "$REPO_ROOT"
    return 0
  fi
  echo "ERROR: No SlopKit Push flake found (${clone_dir} checkout missing?)" >&2
  return 1
}

validate_deploy_env() {
  DEPLOY_NIX_ABS="$(realpath "$DEPLOY_NIX")"
  PUSH_FLAKE="$(resolve_push_flake_path)" || exit 1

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
  DOCKERFILE="$(jq -r '.dockerfile' <<<"$app_json")"
  STATIC_PATHS_JSON="$(jq -c '.staticPaths' <<<"$app_json")"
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

  local count
  count="$(jq 'length' <<<"$env_json")"
  if [ "$count" -gt 0 ]; then
    echo "--- Environment: ${count} variable(s) ---"
  fi

  export DEPLOY_NIX_ABS PUSH_FLAKE APP_NAME APP_TYPE COMPONENTS_JSON DOCKERFILE STATIC_PATHS_JSON
}

maybe_login_container_registry() {
  if [ "$APP_TYPE" = "static" ]; then
    echo "Skipping registry login (static S3 deploy)"
    return 0
  fi
  local login_script="${PUSH_FLAKE}/ci/registry-login.sh"
  if [ -f "$login_script" ]; then
    # shellcheck source=registry-login.sh
    . "$login_script"
    login_container_registry
  elif [ -n "${CI_REGISTRY:-}" ] && [ -n "${CI_REGISTRY_PASSWORD:-}" ]; then
    echo "$CI_REGISTRY_PASSWORD" | "$CONTAINER_RUNTIME" login \
      -u "${CI_REGISTRY_USER:-gitlab-ci-token}" --password-stdin "$CI_REGISTRY"
  fi
}

validate_deploy_env
# shellcheck source=preview.sh
. "${PUSH_FLAKE}/ci/preview.sh"
if push_is_preview; then
  export PUSH_PREVIEW=1
  APP_NAME="$(push_preview_app_name "$APP_NAME" "${CI_COMMIT_REF_SLUG:-${CI_ENVIRONMENT_SLUG:-preview}}")"
  if [ -n "${PUSH_PREVIEW_ROOT_DOMAIN:-}" ]; then
    DEPLOY_ROOT_DOMAIN="$PUSH_PREVIEW_ROOT_DOMAIN"
  fi
  echo "  preview app: $APP_NAME"
  echo "  preview url: $(push_preview_environment_url "$APP_NAME" "$DEPLOY_ROOT_DOMAIN")"
  export APP_NAME
fi
echo "=== Deploying $APP_NAME ($APP_TYPE) ==="
maybe_login_container_registry

CONTENT_REVISION="${CI_COMMIT_SHORT_SHA:-$(git rev-parse --short HEAD 2>/dev/null || echo dev)}"
export CONTENT_REVISION

build_and_push_image() {
  local image="$1"
  local dockerfile="$2"
  local context="$3"
  local image_latest="${image%:*}:latest"

  echo ""
  echo "--- Building image: $image ---"
  prepare_nginx_static_config "$dockerfile"

  local build_ok=1
  "$CONTAINER_RUNTIME" build \
    --platform "$CONTAINER_PLATFORM" \
    --build-arg "TARGETOS=${CONTAINER_PLATFORM%%/*}" \
    --build-arg "TARGETARCH=${CONTAINER_PLATFORM#*/}" \
    -t "$image" -f "$dockerfile" "$context" || build_ok=0
  rm -f "$REPO_ROOT/.push-nginx-default.conf"
  if [ "$build_ok" -ne 1 ]; then
    exit 1
  fi
  "$CONTAINER_RUNTIME" tag "$image" "$image_latest"
  IMAGE="$image"
  "$CONTAINER_RUNTIME" push "$image" || import_image_after_push_failure
  "$CONTAINER_RUNTIME" push "$image_latest" 2>/dev/null || true
  echo "Image ready: $image"
}

IMAGE=""
IMAGES_NIX=""
PREVIEW_NIX=""
if push_is_preview; then
  PREVIEW_NIX="preview = true; previewName = \"${APP_NAME}\";"
fi
if [ "$APP_TYPE" = "dockerfile" ]; then
  REGISTRY="${DOCKER_REGISTRY:-${CI_REGISTRY_IMAGE:-ghcr.io/push}}"
  COMMIT="${GIT_COMMIT:-${CI_COMMIT_SHA:-$(git rev-parse HEAD 2>/dev/null || echo latest)}}"

  if [ "$(jq 'length' <<<"$COMPONENTS_JSON")" -gt 0 ]; then
    while read -r name; do
      dockerfile="$(jq -r --arg n "$name" '.[$n].dockerfile // empty' <<<"$COMPONENTS_JSON")"
      [ -n "$dockerfile" ] || continue
      component_image="$REGISTRY/$APP_NAME/$name:$COMMIT"
      build_and_push_image "$component_image" "$APP_DIR/$dockerfile" "$APP_DIR"
      IMAGES_NIX+=" ${name} = \"${component_image}\";"
    done < <(jq -r 'keys[]' <<<"$COMPONENTS_JSON")
  else
    IMAGE="$REGISTRY/$APP_NAME:$COMMIT"
    build_and_push_image "$IMAGE" "$APP_DIR/$DOCKERFILE" "$APP_DIR"
  fi
fi

is_static_s3_deploy() {
  deploy_nix_type_is "static"
}

is_static_nginx_deploy() {
  deploy_nix_type_is "static-nginx"
}

finish_static_nginx_deploy() {
  is_static_nginx_deploy || return 0
  local push_dir
  push_dir="$(resolve_push_flake_path 2>/dev/null || echo "${PUSH_FLAKE:-${PUSH_CLONE_DIR:-.push}}")"
  # shellcheck source=populate-static-pvc.sh
  . "${push_dir}/ci/populate-static-pvc.sh"
  populate_static_content_pvc "$APP_NAME" "$APP_NAME" "$APP_DIR" "$CONTENT_REVISION" "$PUSH_FLAKE" "$DEPLOY_NIX_ABS"
  kubectl rollout restart "deployment/${APP_NAME}" -n "$APP_NAME" >/dev/null 2>&1 || true
}

finish_static_s3_deploy() {
  is_static_s3_deploy || return 0
  local push_dir
  push_dir="$(resolve_push_flake_path 2>/dev/null || echo "${PUSH_FLAKE:-${PUSH_CLONE_DIR:-.push}}")"
  # shellcheck source=populate-static-s3.sh
  . "${push_dir}/ci/populate-static-s3.sh"
  populate_static_s3 "$APP_NAME" "$APP_NAME" "$APP_DIR" "$STATIC_PATHS_JSON"
}

finish_static_deploy() {
  finish_static_s3_deploy
  finish_static_nginx_deploy
}

if [ -n "$IMAGE" ] || [ -n "$IMAGES_NIX" ]; then
  PULL_SECRET_NIX=""
  if [ -n "${CI_REGISTRY:-}" ] || { [ -n "${REGISTRY_PULL_USER:-}" ] && [ -n "${REGISTRY_PULL_PASSWORD:-}" ]; }; then
    PULL_SECRET_NIX="imagePullSecret = \"gitlab-registry\";"
  fi
  nix build --impure --expr "
    let
      pushFlake = builtins.getFlake \"${PUSH_FLAKE}\";
    in pushFlake.lib.x86_64-linux.mkDeployNixWithImage {
      deployNix = /. + \"${DEPLOY_NIX_ABS#/}\";
      image = \"${IMAGE}\";
      images = { ${IMAGES_NIX} };
      rootDomain = \"${DEPLOY_ROOT_DOMAIN}\";
      ${PULL_SECRET_NIX}
      ${PREVIEW_NIX}
    }
  " -o "$BUILD_DIR/result"
else
  nix build --impure --expr "
    let
      pushFlake = builtins.getFlake \"${PUSH_FLAKE}\";
    in pushFlake.lib.x86_64-linux.mkDeployNixWithRootDomain {
      deployNix = /. + \"${DEPLOY_NIX_ABS#/}\";
      rootDomain = \"${DEPLOY_ROOT_DOMAIN}\";
      contentRevision = \"${CONTENT_REVISION}\";
      ${PREVIEW_NIX}
    }
  " -o "$BUILD_DIR/result"
fi

if [ -n "${KUBECONFIG:-}" ]; then
  echo ""
  echo "--- Applying manifests with local kubeconfig ---"
  ensure_registry_pull_secret
  apply_manifests
  finish_static_deploy
  write_preview_dotenv
  echo ""
  echo "=== Deployment complete: $APP_NAME ==="
elif [ -n "$VM_HOST" ]; then
  ensure_static_image_on_vm

  echo ""
  echo "--- Applying manifests to $VM_HOST ---"

  SSH_COMMON=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
  if [ -n "${SSH_KEY:-}" ]; then
    SSH_COMMON=(-i "$SSH_KEY" "${SSH_COMMON[@]}")
  fi
  SSH_OPTS=(-p "${DEPLOY_SSH_PORT:-22}" "${SSH_COMMON[@]}")

  KUBECONFIG="$(mktemp)"
  ssh "${SSH_OPTS[@]}" "$VM_HOST" "cat /etc/rancher/k3s/k3s.yaml" >"$KUBECONFIG"
  chmod 600 "$KUBECONFIG"
  sed -i "s#:6443#:${DEPLOY_K8S_PORT:-16443}#" "$KUBECONFIG"
  export KUBECONFIG

  apply_manifests
  if is_static_s3_deploy || is_static_nginx_deploy; then
    finish_static_deploy
  fi

  write_preview_dotenv
  refresh_vm_welcome
  print_vm_welcome

  echo ""
  echo "=== Deployment complete: $APP_NAME ==="
  echo "Monitor: ssh ${SSH_OPTS[*]} $VM_HOST 'kubectl get all -n $APP_NAME'"
else
  echo ""
  echo "=== Manifests generated (no deploy target specified) ==="
  manifest="$(resolve_manifests)" || exit 1
  echo "Apply manually: kubectl apply -f $manifest"
  trap - EXIT
  echo "$BUILD_DIR/result"
fi
