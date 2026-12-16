#!/usr/bin/env bash
# Build a container image and push it (or import into k3s on failure).
# Requires: CONTAINER_RUNTIME, CONTAINER_PLATFORM, REPO_ROOT
# Optional: VM_HOST, SSH_KEY, DEPLOY_SSH_PORT, KUBECONFIG, PUSH_FLAKE / PUSH_CLONE_DIR
# Sets IMAGE to the last built image reference.
# Expects resolve_push_flake_path (push-clone.sh) and ssh_common_opts (lib/ssh.sh).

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

import_image_to_vm() {
  local ssh_opts
  mapfile -t ssh_opts < <(ssh_common_opts)

  import_via() {
    local target="$1" remote_cmd="$2"
    "$CONTAINER_RUNTIME" save "$IMAGE" | ssh "${ssh_opts[@]}" "$target" "$remote_cmd"
  }

  # The server VM's NOPASSWD rule names k3s by its store path; sudo does not
  # match it through the /run/current-system/sw/bin symlink, so resolve first.
  import_via "$VM_HOST" 'sudo -n "$(readlink -f "$(command -v k3s)")" ctr images import -'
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
  if [ -n "${VM_HOST:-}" ]; then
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
