# Push a nix dockerTools tar.gz to a GitLab container registry repository.
push_registry_image() {
  local image_repo="$1"
  local tag="$2"
  local archive="$3"
  local tmp size
  [ -f "$archive" ] || {
    echo "ERROR: archive not found: $archive" >&2
    return 1
  }
  size="$(wc -c <"$archive" | tr -d ' ')"
  echo "==> pushing ${image_repo}:${tag} (${size} bytes from ${archive})"
  tmp="$(mktemp -d)"
  echo "==> extracting OCI tarball..."
  zcat "$archive" > "$tmp/image.tar"
  echo "==> uploading to registry..."
  regctl image import "${image_repo}:${tag}" "$tmp/image.tar" \
    --host "reg=${CI_REGISTRY},user=${CI_REGISTRY_USER},pass=${CI_REGISTRY_PASSWORD},tls=enabled"
  rm -rf "$tmp"
  echo "==> pushed ${image_repo}:${tag}"
}
