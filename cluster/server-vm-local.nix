# Local QEMU runner for the server VM (e2e tests with port forwards).
{ lib, pkgs, modulesPath, sshPublicKey ? "", ... }:

{
  imports = [
    "${modulesPath}/virtualisation/qemu-vm.nix"
  ];

  virtualisation = {
    memorySize = 4096;
    cores = 2;
    graphics = false;
    forwardPorts = [
      { from = "host"; host.port = 2222; guest.port = 22; }
      { from = "host"; host.port = 18080; guest.port = 80; }
      { from = "host"; host.port = 18443; guest.port = 443; }
      { from = "host"; host.port = 16443; guest.port = 6443; }
    ];
  };

  users.users.deploy.openssh.authorizedKeys.keys = lib.mkIf (sshPublicKey != "") [
    sshPublicKey
  ];

  users.users.root.openssh.authorizedKeys.keys = lib.mkIf (sshPublicKey != "") [
    sshPublicKey
  ];

  services.openssh.settings = {
    PermitRootLogin = lib.mkDefault "prohibit-password";
    PasswordAuthentication = lib.mkDefault false;
    KbdInteractiveAuthentication = lib.mkDefault false;
  };

  environment.systemPackages = with pkgs; [ curl k9s ];

  deployer.welcome.testMode = true;
  deployer.welcome.hostHttpPort = 18080;
}
