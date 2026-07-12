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
    zellij
    regctl
    nix
  ];

  env.CONTAINERS_REGISTRIES_CONF = podmanRegistries;

  scripts.e2e.exec = ''
    exec ./test/e2e.sh "$@"
  '';

  scripts.build-deployer-image.exec = ''
    nix build .#deployer-image --print-build-logs "$@"
  '';

  scripts.build-server-vm-image.exec = ''
    if [ -n "''${DEPLOYER_SSH_PUBLIC_KEY:-}" ]; then
      nix build --impure ./server-vm#server-vm-image --print-build-logs "$@"
    else
      export DEPLOYER_SSH_PUBLIC_KEY="$(cat test/state/ssh/id_ed25519.pub 2>/dev/null || true)"
      if [ -n "$DEPLOYER_SSH_PUBLIC_KEY" ]; then
        nix build --impure ./server-vm#server-vm-image --print-build-logs "$@"
      else
        nix build ./server-vm#server-vm-image --print-build-logs "$@"
      fi
    fi
  '';

  scripts.push-deployer-image.exec = ''
    set -euo pipefail
    archive="$(readlink -f result)"
    . ci/push-registry-image.sh
    dest="''${CI_REGISTRY_IMAGE:-registry.example.com/deployer}/deployer"
    tag="''${1:-local}"
    push_registry_image "$dest" "$tag" "$archive"
  '';
}
