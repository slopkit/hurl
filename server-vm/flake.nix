{
  description = "Web Agency k3s server VM (cloud qcow2 + local QEMU)";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";
  };

  outputs = inputs@{ self, nixpkgs, ... }:
    let
      system = "x86_64-linux";
    in {
      packages.${system} = {
        server-vm-image = self.nixosConfigurations.server-vm.config.system.build.image;
        server-vm-local = self.nixosConfigurations.server-vm-local.config.system.build.vm;
        default = self.packages.${system}.server-vm-image;
      };

      nixosConfigurations = {
        server-vm-local = nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = {
            sshPublicKey = builtins.getEnv "DEPLOYER_SSH_PUBLIC_KEY";
          };
          modules = [
            ./configuration.nix
            ./server-vm-local.nix
          ];
        };

        server-vm = nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = {
            sshPublicKey = builtins.getEnv "DEPLOYER_SSH_PUBLIC_KEY";
          };
          modules = [
            ./configuration.nix
            ./server-vm-cloud.nix
          ];
        };
      };
    };
}
