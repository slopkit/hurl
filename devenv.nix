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
    gitlab-runner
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

  scripts.build-ci-image.exec = ''
    nix build .#deployer-ci-image --print-build-logs "$@"
  '';

  scripts.push-ci-image.exec = ''
    set -euo pipefail
    archive="$(readlink -f result)"
    . ci/push-registry-image.sh
    dest="''${CI_REGISTRY_IMAGE:-registry.example.com/deployer}/deployer-ci"
    tag="''${1:-local}"
    push_registry_image "$dest" "$tag" "$archive"
  '';
}
