#!/usr/bin/env bash
# Build a container image and push it (or import through the privileged
# provisioner on failure).
# Requires: CONTAINER_RUNTIME, CONTAINER_PLATFORM, REPO_ROOT
# Optional: APP_NAME, PUSH_FLAKE / PUSH_CLONE_DIR
# Sets IMAGE to the last built image reference.
# Expects resolve_push_flake_path (push-clone.sh) and push_provision_upload
# (lib/provision-client.sh).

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

import_image_via_provisioner() {
  local app="${BASE_APP_NAME:-${APP_NAME:?APP_NAME is required for privileged image import}}" tmp rc=0
  tmp="$(mktemp)"
  echo "--- Saving $IMAGE for privileged import ---"
  if ! "$CONTAINER_RUNTIME" save "$IMAGE" >"$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  push_provision_upload "$app" /v1/images/import "$tmp" || rc=$?
  rm -f "$tmp"
  return "$rc"
}

import_image_after_push_failure() {
  echo "Push failed; importing image through the Push provisioner..."
  if ! import_image_via_provisioner; then
    echo "ERROR: image push failed and privileged import failed" >&2
    echo "  Set PUSH_PROVISION_URL and PUSH_PROVISION_TOKEN_<APP>; see docs/guide.md#deploy-credentials-and-provisioning" >&2
    exit 1
  fi
  echo "Imported: $IMAGE"
}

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
  local digest=""
  if push_image_with_digest "$image"; then
    digest="$PUSHED_DIGEST"
  else
    import_image_after_push_failure
  fi
  "$CONTAINER_RUNTIME" push "$image_latest" 2>/dev/null || true
  # Deploy by digest. The tag is the commit, so a rebuild of the same commit
  # (a new upstream binary, a new base image) overwrites it in the registry,
  # and a node that cached the tag keeps running the old image under
  # imagePullPolicy IfNotPresent. `repo:tag@sha256:...` names the content.
  if [ -n "$digest" ]; then
    IMAGE="$image@$digest"
  fi
  echo "Image ready: $IMAGE"
}

# Push `$1` and set PUSHED_DIGEST to the registry's manifest digest, or to ""
# when the runtime cannot report it. Fails only when the push itself fails.
push_image_with_digest() {
  local image="$1" digest_file
  PUSHED_DIGEST=""
  digest_file="$(mktemp)"
  # podman writes the digest with --digestfile; docker rejects the flag.
  if "$CONTAINER_RUNTIME" push --digestfile "$digest_file" "$image" 2>/dev/null; then
    PUSHED_DIGEST="$(tr -d '[:space:]' <"$digest_file")"
  elif "$CONTAINER_RUNTIME" push "$image"; then
    local repo="${image%:*}"
    PUSHED_DIGEST="$("$CONTAINER_RUNTIME" image inspect \
      --format '{{range .RepoDigests}}{{println .}}{{end}}' "$image" 2>/dev/null \
      | sed -n "s|^${repo}@\(sha256:[0-9a-f]\{64\}\)$|\1|p" | head -n 1)"
  else
    rm -f "$digest_file"
    return 1
  fi
  rm -f "$digest_file"
  case "$PUSHED_DIGEST" in
    sha256:*) ;;
    *) PUSHED_DIGEST="" ;;
  esac
  return 0
}
