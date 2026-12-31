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
      {
        from = "host";
        host.port = 2222;
        guest.port = 22;
      }
      {
        from = "host";
        host.port = 18080;
        guest.port = 80;
      }
      {
        from = "host";
        host.port = 18443;
        guest.port = 443;
      }
      {
        from = "host";
        host.port = 16443;
        guest.port = 6443;
      }
      {
        from = "host";
        host.port = 18787;
        guest.port = 7878;
      }
      {
        from = "host";
        host.port = 18788;
        guest.port = 7879;
      }
    ];
  };

  # QEMU user-net hostfwd reaches the guest's default address, not loopback.
  push.provision.host = "0.0.0.0";
  push.provision.apiServer = "https://127.0.0.1:16443";
  networking.firewall.allowedTCPPorts = [
    7878
    7879
  ];
  # Test-only tokens for the example apps the local e2e suite deploys.
  push.provision.tokens = {
    example = "e2e-token-example";
    example-static = "e2e-token-example-static";
    example-web = "e2e-token-example-web";
    example-data = "e2e-token-example-data";
  };
  push.provision.registries = {
    example = "push.local/apps";
    example-static = "push.local/apps";
    example-web = "push.local/apps";
    example-data = "push.local/apps";
  };

  # test/e2e-new-apps.sh is the server that signs, on the host.
  push.provision.newApps = {
    enable = true;
    host = "0.0.0.0";
    issuer = "http://10.0.2.2:18790";
    organisations.e2e = "push.local/apps";
    domains = [ "127.0.0.1.nip.io" ];
  };

  environment.systemPackages = with pkgs; [
    curl
    k9s
  ];

  push.welcome.testMode = true;
  push.welcome.hostHttpPort = 18080;
}
