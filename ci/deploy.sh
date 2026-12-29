#!/usr/bin/env bash
set -euo pipefail

# Usage: ./ci/deploy.sh <deploy-nix-path> [vm-host]
#
#   <deploy-nix-path>  Path to the deploy.nix file for the app
#   [vm-host]          SSH target for the k3s VM (user@host)
#
# Non-preview deploys run on the default branch only (lib/ci-env.sh knows it from
# GitLab or Pile). For a local run outside a default-branch pipeline, set
# PUSH_ALLOW_NON_DEFAULT_BRANCH=1.
#
# Environment:
#   PUSH_ALLOW_NON_DEFAULT_BRANCH=1
#                      Allow a non-preview deploy from a non-default branch (local runs)
#   PUSH_PREVIEW=1     Run as a preview even off the default branch
#   DOCKER_REGISTRY    Container registry (default: the server's own, else ghcr.io/push)
#   GIT_COMMIT         Image tag (default: git HEAD or "latest")
#   SSH_KEY            Path to SSH private key (default: test/state/ssh/id_ed25519 when present)
#   DEPLOY_SSH_PORT    SSH port (default: 2222 for 127.0.0.1)
#   KUBECONFIG         Optional local kubeconfig instead of SSH apply
#   CONTAINER_RUNTIME  Container CLI (default: podman)
#   CONTAINER_PLATFORM OCI platform for builds/pulls (default: linux/amd64)
#   PUSH_ROOT_DOMAIN  Ingress root domain (default: 127.0.0.1.nip.io for deploy@127.0.0.1)
#
# Example (monorepo):
#   PUSH_ALLOW_NON_DEFAULT_BRANCH=1 ./ci/deploy.sh ./apps/my-app/deploy.nix deploy@127.0.0.1
#
# Example (multi-repo, run from app root):
#   PUSH_ALLOW_NON_DEFAULT_BRANCH=1 ./ci/deploy.sh ./deploy.nix deploy@127.0.0.1

DEPLOY_NIX="${1:?"Usage: $0 <deploy-nix-path> [vm-host]"}"
VM_HOST="${2:-}"
APP_DIR="$(dirname "$DEPLOY_NIX")"
REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
_DEPLOY_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/push-clone.sh
. "$_DEPLOY_SCRIPT_DIR/lib/push-clone.sh"
# shellcheck source=lib/ssh.sh
. "$_DEPLOY_SCRIPT_DIR/lib/ssh.sh"
# shellcheck source=preview.sh
. "$_DEPLOY_SCRIPT_DIR/preview.sh"

# Job YAML rules are a convenience a consumer can override; enforce the branch
# here, before app evaluation, registry login, build, upload, or any cluster call.
require_default_branch() {
  if push_is_preview || [ "${PUSH_ALLOW_NON_DEFAULT_BRANCH:-}" = "1" ]; then
    return 0
  fi

  local branch default_branch
  branch="$(ci_branch)"
  default_branch="$(ci_default_branch)"
  if [ -n "$branch" ] && [ "$branch" = "$default_branch" ]; then
    return 0
  fi

  if ci_is_pile; then
    echo "ERROR: refusing to deploy: ${PILE_BRANCH:-<unset>} is not the default branch ${default_branch:-<unset>} of ${PILE_REPO:-<unset>}. A preview needs an environment named review/{branch}." >&2
    exit 1
  fi
  {
    echo "ERROR: refusing to deploy: branch ${branch:-<unset>} (CI_COMMIT_BRANCH) is not the default branch ${default_branch:-<unset>} (CI_DEFAULT_BRANCH)."
    if [ -z "$branch" ]; then
      echo "CI_COMMIT_BRANCH is unset or empty."
    fi
    if [ -z "$default_branch" ]; then
      echo "CI_DEFAULT_BRANCH is unset or empty."
    fi
    echo "Production deploys only run on the default branch; previews (PUSH_PREVIEW=1 or a review/* environment) are allowed."
    echo "Local runs may set PUSH_ALLOW_NON_DEFAULT_BRANCH=1."
  } >&2
  exit 1
}

require_default_branch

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
STATIC_NGINX_IMAGE="docker.io/library/nginx:latest"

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

echo ""
echo "--- Generating manifests ---"

BUILD_DIR=$(mktemp -d)
cleanup() {
  rm -rf "$BUILD_DIR"
}
trap cleanup EXIT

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
  warn_missing_issuer_zones "$manifest"
  apply_k8s_manifests "$manifest"
}

# shellcheck source=validate-deploy-env.sh
. "$_DEPLOY_SCRIPT_DIR/validate-deploy-env.sh"
# shellcheck source=ensure-registry-pull-secret.sh
. "$_DEPLOY_SCRIPT_DIR/ensure-registry-pull-secret.sh"
# shellcheck source=build-push-image.sh
. "$_DEPLOY_SCRIPT_DIR/build-push-image.sh"
# shellcheck source=check-issuer-zones.sh
. "$_DEPLOY_SCRIPT_DIR/check-issuer-zones.sh"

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
  elif [ -n "$(ci_registry)" ] && [ -n "$(ci_registry_password)" ]; then
    ci_registry_password | "$CONTAINER_RUNTIME" login \
      -u "$(ci_registry_user)" --password-stdin "$(ci_registry)"
  fi
}

validate_deploy_env
if push_is_preview; then
  export PUSH_PREVIEW=1
  if [ -n "${PUSH_PREVIEW_ROOT_DOMAIN:-}" ]; then
    DEPLOY_ROOT_DOMAIN="$PUSH_PREVIEW_ROOT_DOMAIN"
  fi
  preview_limit=63
  if [ "$APP_TYPE" = "static" ]; then
    preview_limit="$(push_preview_name_limit "$DEPLOY_ROOT_DOMAIN")"
  fi
  APP_NAME="$(push_preview_app_name "$APP_NAME" "$(ci_preview_slug)" "$preview_limit")"
  echo "  preview app: $APP_NAME"
  echo "  preview url: $(push_preview_environment_url "$APP_NAME" "$DEPLOY_ROOT_DOMAIN")"
  export APP_NAME
fi
echo "=== Deploying $APP_NAME ($APP_TYPE) ==="
maybe_login_container_registry

CONTENT_REVISION="$(ci_commit_short)"
CONTENT_REVISION="${CONTENT_REVISION:-$(git rev-parse --short HEAD 2>/dev/null || echo dev)}"
export CONTENT_REVISION

# Where the Postgres instance Push provisions actually lives, so a deploy.nix
# never spells out cluster DNS. It is the headless service on purpose: it
# resolves to the pod's own address, so it keeps working when a pod cannot reach
# the ClusterIP. Referenced as `variables.PUSH_POSTGRES_HOST`; the value is read
# from this environment during `nix build` (normalize-deploy.nix uses getEnv).
export PUSH_POSTGRES_HOST="${PUSH_POSTGRES_HOST:-postgresql-hl.postgresql.svc.cluster.local}"

IMAGE=""
IMAGES_NIX=""
PREVIEW_NIX=""
if push_is_preview; then
  PREVIEW_NIX="preview = true; previewName = \"${APP_NAME}\";"
fi
if [ "$APP_TYPE" = "dockerfile" ]; then
  REGISTRY="${DOCKER_REGISTRY:-$(ci_registry_image)}"
  REGISTRY="${REGISTRY:-ghcr.io/push}"
  COMMIT="${GIT_COMMIT:-$(ci_commit)}"
  COMMIT="${COMMIT:-$(git rev-parse HEAD 2>/dev/null || echo latest)}"

  if [ "$(jq 'length' <<<"$COMPONENTS_JSON")" -gt 0 ]; then
    while read -r name; do
      dockerfile="$(jq -r --arg n "$name" '.[$n].dockerfile // empty' <<<"$COMPONENTS_JSON")"
      [ -n "$dockerfile" ] || continue
      component_image="$REGISTRY/$APP_NAME/$name:$COMMIT"
      build_and_push_image "$component_image" "$APP_DIR/$dockerfile" "$APP_DIR"
      # build_and_push_image leaves the digest-pinned reference in IMAGE.
      IMAGES_NIX+=" ${name} = \"${IMAGE}\";"
    done < <(jq -r 'keys[]' <<<"$COMPONENTS_JSON")
  else
    IMAGE="$REGISTRY/$APP_NAME:$COMMIT"
    build_and_push_image "$IMAGE" "$APP_DIR/$DOCKERFILE" "$APP_DIR"
  fi
fi

if [ "$APP_TYPE" = "static" ]; then
  # shellcheck source=static-build.sh
  . "$_DEPLOY_SCRIPT_DIR/static-build.sh"
  static_build_run
  static_build_upload_set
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
  if [ "${STATIC_UPLOAD:-true}" = "false" ]; then
    # app.staticUpload = false: another writer fills the bucket. The wait job
    # still checks that the S3Bucket is ready.
    echo "--- app.staticUpload = false: no upload ---"
    return 0
  fi
  populate_static_s3 "$APP_NAME" "$APP_NAME" "${STATIC_UPLOAD_DIR:-$APP_DIR}" "$STATIC_PATHS_JSON"
}

finish_static_deploy() {
  finish_static_s3_deploy
  finish_static_nginx_deploy
}

if [ -n "$IMAGE" ] || [ -n "$IMAGES_NIX" ]; then
  PULL_SECRET_NIX=""
  if [ -n "$(ci_registry)" ] || { [ -n "${REGISTRY_PULL_USER:-}" ] && [ -n "${REGISTRY_PULL_PASSWORD:-}" ]; }; then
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

  mapfile -t SSH_OPTS < <(ssh_common_opts)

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
