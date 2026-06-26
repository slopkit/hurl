# Push a nix dockerTools tar.gz to a GitLab container registry repository.
push_registry_image() {
  local image_repo="$1"
  local tag="$2"
  local archive="$3"
  local tmp
  tmp="$(mktemp -d)"
  zcat "$archive" > "$tmp/image.tar"
  regctl image import "${image_repo}:${tag}" "$tmp/image.tar" \
    --host "reg=${CI_REGISTRY},user=${CI_REGISTRY_USER},pass=${CI_REGISTRY_PASSWORD},tls=enabled"
  rm -rf "$tmp"
}
