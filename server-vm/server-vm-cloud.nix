# Cloud qcow2 disk image: cloud-init + qemu-guest drivers.
{ lib, modulesPath, ... }:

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
}
