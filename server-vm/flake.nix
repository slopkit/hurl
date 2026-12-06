{
  description = "SlopKit Push k3s server VM (cloud qcow2 + local QEMU)";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";
    s3-operator = {
      url = "git+https://gitlab.techtailors.net/slopkit/s3-operator";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = inputs@{ self, nixpkgs, s3-operator, ... }:
    let
      system = "x86_64-linux";

      mkServerVm = targetModule: nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {
          sshPublicKey = builtins.getEnv "PUSH_SSH_PUBLIC_KEY";
          s3-operator = s3-operator.packages.${system}.s3-operator;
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
