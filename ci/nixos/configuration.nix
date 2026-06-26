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
    openssh
    kubectl
    podman
    cacert
    nix
    iana-etc
  ];

  environment.variables = {
    SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
    CONTAINER_RUNTIME = "podman";
    CONTAINERS_REGISTRIES_CONF = "/etc/containers/registries.conf";
    NIX_CONFIG = "experimental-features = nix-command flakes";
  };

  environment.etc."containers/registries.conf".text = ''
    unqualified-search-registries = ["docker.io"]
  '';

  environment.etc."containers/policy.json".text = builtins.toJSON {
    default = [{ type = "insecureAcceptAnything"; }];
  };

  nix.settings.experimental-features = [ "nix-command" "flakes" ];
}
