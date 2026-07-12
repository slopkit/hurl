{
  description = "Web Agency k3s server VM (cloud qcow2 + local QEMU)";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";
  };

  outputs = inputs@{ self, nixpkgs, ... }:
    let
      system = "x86_64-linux";

      mkServerVm = targetModule: nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {
          sshPublicKey = builtins.getEnv "DEPLOYER_SSH_PUBLIC_KEY";
        };
        modules = [
          ./configuration.nix
          targetModule
        ];
      };
    in {
      packages.${system} = {
        server-vm-image = self.nixosConfigurations.server-vm.config.system.build.image;
        server-vm-local = self.nixosConfigurations.server-vm-local.config.system.build.vm;
        default = self.packages.${system}.server-vm-image;
      };

      nixosConfigurations = {
        server-vm = mkServerVm ./server-vm-cloud.nix;
        server-vm-local = mkServerVm ./server-vm-local.nix;
      };
    };
}
