#!/usr/bin/env bash
# Unit tests for build_and_push_image: the deployed reference pins the pushed
# digest, so a rebuild under the same tag (same commit, new base or binary)
# reaches nodes that already cached the tag with imagePullPolicy IfNotPresent.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=ci/build-push-image.sh
. "$ROOT/ci/build-push-image.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_eq() {
  local label="$1" got="$2" want="$3"
  if [ "$got" != "$want" ]; then
    fail "$label: got $(printf %q "$got") want $(printf %q "$want")"
  fi
  echo "ok: $label"
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

REPO_ROOT="$WORKDIR"
CONTAINER_PLATFORM="linux/amd64"
PUSH_FLAKE="$WORKDIR/no-push"
resolve_push_flake_path() { return 1; }
printf 'FROM scratch\n' >"$WORKDIR/Dockerfile"
DIGEST="sha256:$(printf 'a%.0s' {1..64})"

# podman: `push --digestfile` writes the digest.
cat >"$WORKDIR/podman" <<EOF
#!/usr/bin/env bash
if [ "\$1" = push ] && [ "\$2" = --digestfile ]; then
  printf '%s' '$DIGEST' >"\$3"
fi
exit 0
EOF
chmod +x "$WORKDIR/podman"
CONTAINER_RUNTIME="$WORKDIR/podman"
build_and_push_image "reg.example/app/web:abc123" "$WORKDIR/Dockerfile" "$WORKDIR" >/dev/null
assert_eq "podman: IMAGE pins the pushed digest" "$IMAGE" "reg.example/app/web:abc123@$DIGEST"

# docker: no --digestfile; the digest comes from RepoDigests after the push.
cat >"$WORKDIR/docker" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  "push --digestfile") echo "unknown flag: --digestfile" >&2; exit 125 ;;
  "image inspect") printf 'other.example/app/web@sha256:%s\nreg.example/app/web@%s\n' "\$(printf 'b%.0s' {1..64})" '$DIGEST' ;;
esac
exit 0
EOF
chmod +x "$WORKDIR/docker"
CONTAINER_RUNTIME="$WORKDIR/docker"
build_and_push_image "reg.example/app/web:abc123" "$WORKDIR/Dockerfile" "$WORKDIR" >/dev/null
assert_eq "docker: IMAGE pins the repo's digest" "$IMAGE" "reg.example/app/web:abc123@$DIGEST"

# A failed push is imported into the cluster by tag; there is no registry digest.
cat >"$WORKDIR/failing" <<'EOF'
#!/usr/bin/env bash
[ "$1" = push ] && exit 1
exit 0
EOF
chmod +x "$WORKDIR/failing"
CONTAINER_RUNTIME="$WORKDIR/failing"
import_image_after_push_failure() { :; }
build_and_push_image "reg.example/app/web:abc123" "$WORKDIR/Dockerfile" "$WORKDIR" >/dev/null
assert_eq "failed push: IMAGE stays the tag" "$IMAGE" "reg.example/app/web:abc123"
