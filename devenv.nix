{ pkgs, inputs, ... }:

let
  system = pkgs.stdenv.hostPlatform.system;
  podmanRegistries = pkgs.writeText "podman-registries.conf" ''
    unqualified-search-registries = ["docker.io"]
  '';
in
{
  packages = with pkgs; [
    kubectl
    inputs.kubenix.packages.${system}.default
    gitlab-ci-local
    podman
    openssh
    curl
    jq
    rclone
    zellij
    regctl
    nix
    python3
    python3Packages.pillow
  ];

  env.CONTAINERS_REGISTRIES_CONF = podmanRegistries;

  scripts.e2e.exec = ''
    exec ./test/e2e.sh "$@"
  '';

  scripts.check.exec = ''
    exec ./test/run-unit.sh "$@"
  '';

  scripts.build-push-image.exec = ''
    nix build .#push-image --print-build-logs "$@"
  '';

  scripts.build-server-vm-image.exec = ''
    if [ -n "''${PUSH_SSH_PUBLIC_KEY:-}" ]; then
      nix build --impure ./server-vm#server-vm-image --print-build-logs "$@"
    else
      export PUSH_SSH_PUBLIC_KEY="$(cat test/state/ssh/id_ed25519.pub 2>/dev/null || true)"
      if [ -n "$PUSH_SSH_PUBLIC_KEY" ]; then
        nix build --impure ./server-vm#server-vm-image --print-build-logs "$@"
      else
        nix build ./server-vm#server-vm-image --print-build-logs "$@"
      fi
    fi
  '';

  scripts.push-push-image.exec = ''
    set -euo pipefail
    archive="$(readlink -f result)"
    . ci/push-registry-image.sh
    dest="''${CI_REGISTRY_IMAGE:-registry.example.com/push}/push"
    tag="''${1:-local}"
    push_registry_image "$dest" "$tag" "$archive"
  '';
}
