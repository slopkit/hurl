#!/usr/bin/env bash
set -euo pipefail

# Usage: ./ci/deploy.sh <deploy-nix-path> [vm-host]
#
#   <deploy-nix-path>  Path to the deploy.nix file for the app
#   [vm-host]          Target host marker (e.g. deploy@127.0.0.1 for the local VM)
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
#   PUSH_DEPLOY_KUBECONFIG(_<APP>)  Scoped app kubeconfig (CI File variable)
#   PUSH_PROVISION_URL  Privileged provisioner service URL
#   PUSH_PROVISION_TOKEN(_<APP>)  Per-app provisioning token
#   CONTAINER_RUNTIME  Container CLI (default: podman)
#   CONTAINER_PLATFORM OCI platform for builds/pulls (default: linux/amd64)
#   PUSH_FRESH_DATA=1  Replace a preview's data with a new copy of the live data
#                      (app.previewData = "copy")
#   PUSH_ROOT_DOMAIN  Ingress root domain (default: 127.0.0.1.nip.io for deploy@127.0.0.1)
#   PUSH_PULL_TIMEOUT  Seconds to download an image before the old pod stops (default: 900)
#   PUSH_PRUNE         off: do not delete what left deploy.nix; dry-run: only say what would go
#
# Exit code PUSH_PRUNE_FAILED_EXIT (75): the deploy is good, but deleting what
# left deploy.nix failed. The component's jobs allow that code to fail.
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
# shellcheck source=preview.sh
. "$_DEPLOY_SCRIPT_DIR/preview.sh"
# shellcheck source=registry-login.sh
. "$_DEPLOY_SCRIPT_DIR/registry-login.sh"
# shellcheck source=lib/provision-client.sh
. "$_DEPLOY_SCRIPT_DIR/lib/provision-client.sh"
# shellcheck source=lib/deploy-credentials.sh
. "$_DEPLOY_SCRIPT_DIR/lib/deploy-credentials.sh"
# shellcheck source=lib/preview-data.sh
. "$_DEPLOY_SCRIPT_DIR/lib/preview-data.sh"
# shellcheck source=lib/preview-files.sh
. "$_DEPLOY_SCRIPT_DIR/lib/preview-files.sh"
# shellcheck source=lib/pull-first.sh
. "$_DEPLOY_SCRIPT_DIR/lib/pull-first.sh"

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

provisioning_app() {
  # Tokens are issued per app; previews authenticate with the app's token.
  printf '%s' "${BASE_APP_NAME:-$APP_NAME}"
}

ensure_static_nginx_image() {
  if ! deploy_nix_type_is "static-nginx"; then
    return 0
  fi

  local app
  app="$(provisioning_app)"
  echo ""
  echo "--- Ensuring $STATIC_NGINX_IMAGE ($CONTAINER_PLATFORM) on cluster ---"
  push_provision_json "$app" POST /v1/images/pull \
    "$(jq -n --arg app "$app" --arg image "$STATIC_NGINX_IMAGE" --arg platform "$CONTAINER_PLATFORM" \
      '{app: $app, image: $image, platform: $platform}')" >/dev/null
}

# Delete what left deploy.nix, once this deploy's rollout is ready (the wait job
# checks it again later). apply-manifests.sh says what may go and why, and what
# the exit code is when that fails.
prune_removed() {
  # shellcheck source=wait-rollout.sh
  . "$_DEPLOY_SCRIPT_DIR/wait-rollout.sh"
  prune_after_rollout "$(resolve_manifests 2>/dev/null || true)" "$APP_NAME"
}

refresh_vm_welcome() {
  [ -n "$VM_HOST" ] || return 0
  local app issue
  app="$(provisioning_app)"
  issue="$(push_provision_json "$app" POST /v1/welcome/refresh \
    "$(jq -n --arg app "$app" '{app: $app}')" | jq -r '.issue // empty' 2>/dev/null || true)"
  [ -n "$issue" ] || return 0
  echo ""
  echo "--- Deployed app links (VM console banner) ---"
  printf '%s\n' "$issue"
}

echo ""
echo "--- Generating manifests ---"

BUILD_DIR=$(mktemp -d)
cleanup() {
  rm -rf "$BUILD_DIR"
  remove_own_registry_config
  if [ -n "${PUSH_TEMP_KUBECONFIG:-}" ]; then
    rm -f "$PUSH_TEMP_KUBECONFIG"
  fi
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
  # The issuer zone warning reads a cluster-scoped ClusterIssuer. With an
  # app-scoped credential that read is denied, so only run it when this
  # credential can actually read issuers.
  if kubectl auth can-i get clusterissuers.cert-manager.io >/dev/null 2>&1; then
    warn_missing_issuer_zones "$manifest"
  fi
  # Before anything is applied: this is the last step that leaves the version
  # before untouched.
  pull_images_first "$manifest" || exit 1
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
  login_container_registry
}

validate_deploy_env
BASE_APP_NAME="$APP_NAME"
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
export BASE_APP_NAME

# Resolve the scoped credential before anything else can touch the cluster.
# There is no fallback to a host, user, in-cluster or SSH admin kubeconfig.
if push_is_preview; then
  PUSH_TEMP_KUBECONFIG="$(push_resolve_deploy_kubeconfig "$APP_NAME" preview "$BASE_APP_NAME")" || exit 1
  KUBECONFIG="$PUSH_TEMP_KUBECONFIG"
else
  KUBECONFIG="$(push_resolve_deploy_kubeconfig "$APP_NAME" production "$BASE_APP_NAME")" || exit 1
fi
export KUBECONFIG

echo "=== Deploying $APP_NAME ($APP_TYPE) ==="
echo "  credential: scoped kubeconfig for namespace $APP_NAME"

# The pod is there as deploy.nix wants it, and only its files are new. Not when
# somebody asks for new data, for which the app has to stop.
files_setup="$(push_files_setup)"
if ! ci_fresh_data && push_files_ready "$files_setup"; then
  if [ "${PREVIEW_DATA:-empty}" = "copy" ]; then
    push_copy_preview_data "$BASE_APP_NAME" "$APP_NAME" || exit 1
  fi
  push_files_send || exit 1
  write_preview_dotenv
  # Nothing is left for run-wait.sh, which would read deploy.nix once more.
  if [ -n "${PUSH_IS_UP:-}" ]; then : >"$PUSH_IS_UP"; fi
  echo ""
  echo "=== Deployment complete: $APP_NAME (only its files) ==="
  exit 0
fi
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
      if push_files_components | grep -qxF -- "$name"; then continue; fi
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

ensure_static_nginx_image

# After the build, so an app that is replaced by a fresh copy is away for a short
# time only.
if push_is_preview && [ "${PREVIEW_DATA:-empty}" = "copy" ]; then
  push_copy_preview_data "$BASE_APP_NAME" "$APP_NAME" || exit 1
fi

echo ""
echo "--- Applying manifests with the app-scoped credential ---"
ensure_registry_pull_secret
apply_manifests
finish_static_deploy
if [ -n "$(push_files_components)" ]; then
  push_files_send || exit 1
  push_files_done "$files_setup" || exit 1
fi
write_preview_dotenv
refresh_vm_welcome
# The deploy has succeeded by now. A prune that failed does not make it red: the
# job ends orange (PUSH_PRUNE_FAILED_EXIT, which the component allows to fail)
# once everything else is done.
prune_rc=0
prune_removed || prune_rc=$?

echo ""
echo "=== Deployment complete: $APP_NAME ==="
echo "Monitor: kubectl get all -n $APP_NAME"
if [ "$prune_rc" -ne 0 ]; then
  echo "=== The prune of what left deploy.nix failed (see PRUNE FAILED above); exit ${PUSH_PRUNE_FAILED_EXIT} ===" >&2
  exit "$PUSH_PRUNE_FAILED_EXIT"
fi
