# NixOS configuration for the GitLab CI deploy job container image.
{ config, pkgs, lib, modulesPath, ... }:

{
  imports = [
    (modulesPath + "/profiles/minimal.nix")
  ];

  boot.isContainer = true;
  system.stateVersion = "25.05";

  environment.systemPackages = with pkgs; [
    bash
    coreutils
    git
    nix
    openssh
    kubectl
    podman
    cacert
    iana-etc
  ];

  nix.settings = {
    experimental-features = [ "nix-command" "flakes" ];
    sandbox = false;
  };

  environment.variables = {
    SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
    CONTAINER_RUNTIME = "podman";
    CONTAINERS_REGISTRIES_CONF = "/etc/containers/registries.conf";
  };

  environment.etc."containers/registries.conf".text = ''
    unqualified-search-registries = ["docker.io"]
  '';

  environment.etc."containers/policy.json".source = ../containers/policy.json;
}
