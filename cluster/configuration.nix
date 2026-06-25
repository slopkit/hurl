{ config, pkgs, lib, ... }:

let
  domain = "apps.example.com";   # Change to your domain
  email  = "admin@example.com";  # Change for Let's Encrypt
  token  = "CHANGE_ME_CLUSTER_TOKEN";

  coreManifests = ./core-manifests;
in {
  imports = [
    ./deployed-apps-welcome.nix
  ];

  # Minimal NixOS config for a k3s server node
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  networking = {
    hostName = "webagency";
    firewall.allowedTCPPorts = [ 80 443 6443 ];
  };

  # k3s server
  services.k3s = {
    enable = true;
    role = "server";
    token = token;
    extraFlags = "--write-kubeconfig-mode 644 --disable=traefik";

    # Traefik is disabled above; deploy custom HelmCharts via k3s auto-deploy manifests
    # (symlinked into /var/lib/rancher/k3s/server/manifests by the NixOS k3s module).
    manifests = {
      "cert-manager.yaml".source = "${coreManifests}/cert-manager.yaml";
      "db-operator.yaml".source = "${coreManifests}/db-operator.yaml";
      "postgresql.yaml".source = "${coreManifests}/postgresql.yaml";
      "cluster-issuer.yaml".source = "${coreManifests}/cluster-issuer.yaml";
      "db-instance.yaml".source = "${coreManifests}/db-instance.yaml";
      # Not traefik.yaml — k3s tries to manage that path for its bundled addon even with --disable=traefik.
      traefik = {
        target = "traefik-helm.yaml";
        source = "${coreManifests}/traefik.yaml";
      };
    };
  };

  # SSH access for deployment
  services.openssh.enable = true;
  users.users.deploy = {
    isNormalUser = true;
    openssh.authorizedKeys.keys = [
      # Add your public key here
    ];
    extraGroups = [ "docker" ];
  };

  # Allow deploy user to run kubectl
  environment.systemPackages = with pkgs; [ kubectl ];
  environment.variables.KUBECONFIG = "/etc/rancher/k3s/k3s.yaml";

  # CI image import fallback when registry push is unavailable
  security.sudo.extraRules = [{
    users = [ "deploy" ];
    commands = [{
      command = "${pkgs.k3s}/bin/k3s ctr images import *";
      options = [ "NOPASSWD" ];
    }];
  }];

  deployer.welcome.enable = true;

  system.stateVersion = "24.11";
}
