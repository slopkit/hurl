#!/usr/bin/env bash
set -euo pipefail

# Usage: ./ci/deploy.sh <deploy-nix-path> [vm-host]
#
#   <deploy-nix-path>  Path to the deploy.nix file for the app
#   [vm-host]          SSH target for the k3s VM (user@host)
#
# Environment:
#   DOCKER_REGISTRY    Container registry (default: ghcr.io/web-agency)
#   GIT_COMMIT         Image tag (default: git HEAD or "latest")
#   SSH_KEY            Path to SSH private key (default: test/state/ssh/id_ed25519 when present)
  DEPLOY_SSH_PORT    SSH port (default: 2222 for 127.0.0.1)
#   KUBECONFIG         Optional local kubeconfig instead of SSH apply
#
# Example (monorepo):
#   ./ci/deploy.sh ./apps/my-app/deploy.nix deploy@127.0.0.1
#
# Example (multi-repo, run from app root):
#   ./ci/deploy.sh ./deploy.nix deploy@127.0.0.1

DEPLOY_NIX="${1:?"Usage: $0 <deploy-nix-path> [vm-host]"}"
VM_HOST="${2:-}"
APP_DIR="$(dirname "$DEPLOY_NIX")"
APP_NAME="$(grep -oP 'name\s*=\s*"\K[^"]+' "$DEPLOY_NIX" | head -1)"
REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"

DEFAULT_SSH_KEY="$REPO_ROOT/test/state/ssh/id_ed25519"
if [ -z "${SSH_KEY:-}" ] && [ -f "$DEFAULT_SSH_KEY" ]; then
  SSH_KEY="$DEFAULT_SSH_KEY"
fi

if [ -z "${DEPLOY_SSH_PORT:-}" ] && [[ "${VM_HOST:-}" == *"127.0.0.1"* ]]; then
  DEPLOY_SSH_PORT=2222
fi

if [ -z "$APP_NAME" ]; then
  echo "ERROR: Could not extract app name from $DEPLOY_NIX"
  exit 1
fi

echo "=== Deploying $APP_NAME ==="
echo "  deploy.nix: $DEPLOY_NIX"
echo "  app dir:    $APP_DIR"
echo "  repo root:  $REPO_ROOT"

cd "$REPO_ROOT"

IMAGE=""
if grep -q 'type\s*=\s*"dockerfile"' "$DEPLOY_NIX"; then
  REGISTRY="${DOCKER_REGISTRY:-ghcr.io/web-agency}"
  COMMIT="${GIT_COMMIT:-${CI_COMMIT_SHA:-$(git rev-parse HEAD 2>/dev/null || echo latest)}}"
  IMAGE="$REGISTRY/$APP_NAME:$COMMIT"
  IMAGE_LATEST="$REGISTRY/$APP_NAME:latest"

  echo ""
  echo "--- Building image: $IMAGE ---"

  DOCKERFILE="Dockerfile"
  if grep -q 'dockerfile\s*=' "$DEPLOY_NIX"; then
    DOCKERFILE=$(grep -oP 'dockerfile\s*=\s*"\K[^"]+' "$DEPLOY_NIX" || echo "Dockerfile")
  fi

  docker build -t "$IMAGE" -f "$APP_DIR/$DOCKERFILE" "$APP_DIR"
  docker tag "$IMAGE" "$IMAGE_LATEST"
  docker push "$IMAGE" || {
    echo "Push failed; importing image directly into the cluster VM..."
    if [ -n "$VM_HOST" ]; then
      SSH_OPTS=()
      if [ -n "${SSH_KEY:-}" ]; then
        SSH_OPTS=(-i "$SSH_KEY")
      fi
      docker save "$IMAGE" | ssh "${SSH_OPTS[@]}" -p "${DEPLOY_SSH_PORT:-22}" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        "$VM_HOST" "sudo k3s ctr images import -"
    else
      echo "ERROR: docker push failed and no VM host was provided for image import"
      exit 1
    fi
  }
  docker push "$IMAGE_LATEST" 2>/dev/null || true

  echo "Image ready: $IMAGE"
fi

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

if [ -n "$IMAGE" ]; then
  DEPLOY_NIX_ABS="$(realpath "$DEPLOY_NIX")"
  nix build --impure --expr "
    let
      flake = builtins.getFlake \"${REPO_ROOT}\";
    in flake.lib.x86_64-linux.mkDeployNixWithImage {
      deployNix = /. + \"${DEPLOY_NIX_ABS#/}\";
      image = \"${IMAGE}\";
    }
  " -o "$BUILD_DIR/result"
else
  nix build ".#$APP_NAME" -o "$BUILD_DIR/result"
fi

apply_manifests() {
  if [ -d "$BUILD_DIR/result" ] && [ -f "$BUILD_DIR/result/manifests.json" ]; then
    kubectl apply -f "$BUILD_DIR/result/manifests.json"
  elif [ -d "$BUILD_DIR/result" ]; then
    kubectl apply -f "$BUILD_DIR/result"
  else
    echo "ERROR: No build output found at $BUILD_DIR/result"
    exit 1
  fi
}

if [ -n "${KUBECONFIG:-}" ]; then
  echo ""
  echo "--- Applying manifests with local kubeconfig ---"
  apply_manifests
elif [ -n "$VM_HOST" ]; then
  echo ""
  echo "--- Applying manifests to $VM_HOST ---"

  SSH_OPTS=(-p "${DEPLOY_SSH_PORT:-22}" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
  KUBECTL="KUBECONFIG=${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml} kubectl"
  if [ -n "${SSH_KEY:-}" ]; then
    SSH_OPTS=(-i "$SSH_KEY" "${SSH_OPTS[@]}")
  fi

  if [ -f "$BUILD_DIR/result/manifests.json" ]; then
    scp "${SSH_OPTS[@]}" "$BUILD_DIR/result/manifests.json" "$VM_HOST:/tmp/$APP_NAME-manifests.json"
    ssh "${SSH_OPTS[@]}" "$VM_HOST" "$KUBECTL apply -f /tmp/$APP_NAME-manifests.json"
  else
    scp -r "${SSH_OPTS[@]}" "$BUILD_DIR/result/" "$VM_HOST:/tmp/$APP_NAME-manifests/"
    ssh "${SSH_OPTS[@]}" "$VM_HOST" "$KUBECTL apply -f /tmp/$APP_NAME-manifests/"
  fi

  echo ""
  echo "=== Deployment complete: $APP_NAME ==="
  echo "Monitor: ssh ${SSH_OPTS[*]} $VM_HOST 'kubectl get all -n $APP_NAME'"
else
  echo ""
  echo "=== Manifests generated (no deploy target specified) ==="
  echo "Apply manually: kubectl apply -f $BUILD_DIR/result/manifests.json"
  trap - EXIT
  echo "$BUILD_DIR/result"
fi
