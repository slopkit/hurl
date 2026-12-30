{
  pkgs,
  lib,
  sshPublicKey ? "",
  s3-operator,
  ...
}:

let
  token = "CHANGE_ME_CLUSTER_TOKEN";

  coreManifests = ./core-manifests;
in
{
  imports = [
    ./deployed-apps-welcome.nix
    ./provisioner.nix
  ];

  # Minimal NixOS config for a k3s server node
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # Slim image: the VM only runs k3s; deploy/build happens on CI runners.
  documentation.enable = false;
  nix.enable = false;

  networking = {
    hostName = "push";
    firewall.allowedTCPPorts = [
      80
      443
      6443
    ];
  };

  # k3s server
  services.k3s = {
    enable = true;
    role = "server";
    token = token;
    extraFlags = "--write-kubeconfig-mode 600 --disable=traefik";

    # Traefik is disabled above; deploy custom HelmCharts via k3s auto-deploy manifests
    # (symlinked into /var/lib/rancher/k3s/server/manifests by the NixOS k3s module).
    manifests = {
      "cert-manager.yaml".source = "${coreManifests}/cert-manager.yaml";
      "db-operator.yaml".source = "${coreManifests}/db-operator.yaml";
      "postgresql.yaml".source = "${coreManifests}/postgresql.yaml";
      "cluster-issuer.yaml".source = "${coreManifests}/cluster-issuer.yaml";
      "db-instance.yaml".source = "${coreManifests}/db-instance.yaml";
      "storage-classes.yaml".source = "${coreManifests}/storage-classes.yaml";
      "s3-crds-buckets.yaml".source = "${coreManifests}/s3-crds-buckets.yaml";
      "s3-crds-instances.yaml".source = "${coreManifests}/s3-crds-instances.yaml";
      "s3-garage.yaml".source = "${coreManifests}/s3-garage.yaml";
      "s3-instance.yaml".source = "${coreManifests}/s3-instance.yaml";
      # Not traefik.yaml — k3s tries to manage that path for its bundled addon even with --disable=traefik.
      traefik = {
        target = "traefik-helm.yaml";
        source = "${coreManifests}/traefik.yaml";
      };
    };
  };

  # SSH access for deployment
  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = lib.mkDefault "prohibit-password";
      PasswordAuthentication = lib.mkDefault false;
      KbdInteractiveAuthentication = lib.mkDefault false;
    };
  };
  # The deploy user is the operator SSH login and carries no cluster-admin
  # rights: no sudo rules, and the k3s kubeconfig is root-only (0600). Deploy
  # jobs talk to the API with an app-scoped credential and use the provisioner
  # service for privileged operations.
  users.users.deploy = {
    isNormalUser = true;
    openssh.authorizedKeys.keys = lib.optionals (sshPublicKey != "") [ sshPublicKey ];
  };
  users.users.root.openssh.authorizedKeys.keys = lib.optionals (sshPublicKey != "") [ sshPublicKey ];

  environment.systemPackages = with pkgs; [ kubectl ];

  # Privileged provisioner service: preview namespaces/RBAC, credential
  # issuance, image import/pull and the welcome banner refresh.
  push.provision.enable = lib.mkDefault true;

  push.welcome.enable = true;

  # s3-operator runs on the host, outside cluster DNS, and reaches the Garage
  # admin API named in the S3Instance. The Service's ClusterIP is pinned in
  # core-manifests/s3-garage.yaml; kube-proxy routes it from the node.
  networking.hosts."10.43.200.10" = [
    "garage.garage.svc"
    "garage.garage.svc.cluster.local"
  ];

  systemd.services.s3-operator = {
    description = "S3 bucket operator";
    after = [ "k3s.service" ];
    wants = [ "k3s.service" ];
    wantedBy = [ "multi-user.target" ];
    environment.KUBECONFIG = "/etc/rancher/k3s/k3s.yaml";
    serviceConfig = {
      ExecStart = "${lib.getExe s3-operator}";
      Restart = "on-failure";
      RestartSec = "5s";
    };
  };

  system.stateVersion = "26.05";
}
