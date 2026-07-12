# Server VM disk image: bootable k3s host for cloud providers (qcow2 + cloud-init).
{ config, lib, modulesPath, sshPublicKey ? "", ... }:

{
  imports = [
    (modulesPath + "/profiles/qemu-guest.nix")
    (modulesPath + "/virtualisation/disk-image.nix")
  ];

  image = {
    baseName = "server-vm";
    format = "qcow2";
    efiSupport = true;
  };

  # Default for disk-image.nix: size to closure + 512M headroom.
  virtualisation.diskSize = lib.mkDefault "auto";

  boot.loader.efi.canTouchEfiVariables = lib.mkForce false;
  networking.useDHCP = lib.mkDefault false;
  networking.useNetworkd = true;

  services = {
    cloud-init = {
      enable = true;
      network.enable = true;
      config = ''
        system_info:
          default_user:
            name: deploy
            lock_passwd: true
          distro: nixos
          network:
            renderers: [ network-manager, systemd-networkd, eni, sysconfig, dhclient ]
        datasource_list: [ NoCloud, ConfigDrive, OpenStack, Ec2, GCE, Azure, Hetzner ]
      '';
    };
    qemuGuest.enable = true;
  };

  users.users.deploy.openssh.authorizedKeys.keys = lib.mkIf (sshPublicKey != "") [
    sshPublicKey
  ];
}
