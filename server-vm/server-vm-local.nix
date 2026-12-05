# Local QEMU runner for e2e (port forwards + dev tools).
{ pkgs, modulesPath, ... }:

{
  imports = [
    "${modulesPath}/virtualisation/qemu-vm.nix"
    (modulesPath + "/profiles/qemu-guest.nix")
  ];

  virtualisation = {
    memorySize = 4096;
    cores = 2;
    # MiB, sparse. The qemu-vm default (1 GiB) fills up with k3s images and
    # taints the node with disk-pressure before Garage or Postgres schedule.
    diskSize = 20480;
    graphics = false;
    forwardPorts = [
      { from = "host"; host.port = 2222; guest.port = 22; }
      { from = "host"; host.port = 18080; guest.port = 80; }
      { from = "host"; host.port = 18443; guest.port = 443; }
      { from = "host"; host.port = 16443; guest.port = 6443; }
    ];
  };

  environment.systemPackages = with pkgs; [ curl k9s ];

  push.welcome.testMode = true;
  push.welcome.hostHttpPort = 18080;
}
