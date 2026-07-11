{
  description = "Web Agency — deploy small web apps with Nix + k3s";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";
    kubenix.url = "github:hall/kubenix";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = inputs@{ self, nixpkgs, kubenix, flake-utils, ... }:
    let
      system = "x86_64-linux";
      lib = nixpkgs.lib;

      mkAppEval = { deployNix, extraModules ? [ ] }:
        kubenix.evalModules.${system} {
          module = { kubenix, ... }: {
            imports = [
              kubenix.modules.k8s
              ./modules
              deployNix
            ] ++ extraModules;
          };
        };

      mkAppPackage = args: (mkAppEval args).config.kubernetes.result;

      appPackages = {
        example = mkAppPackage { deployNix = ./apps/example/deploy.nix; };
        example-static = mkAppPackage { deployNix = ./apps/example-static/deploy.nix; };
      };

      pkgs = nixpkgs.legacyPackages.${system};

      deployerImage = import ./ci/deployer-image.nix { inherit pkgs; };
    in {
      packages.${system} = appPackages // {
        default = appPackages.example;
        # Server VM: k3s host (cloud disk image + local QEMU runner for e2e).
        server-vm-image = self.nixosConfigurations.server-vm.config.system.build.image;
        server-vm-local = self.nixosConfigurations.server-vm-local.config.system.build.vm;
        # Deployer: podman container that deploys apps to a running server.
        deployer-image = deployerImage;
      };

      nixosConfigurations = {
        server-vm-local = nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = {
            sshPublicKey = builtins.getEnv "DEPLOYER_SSH_PUBLIC_KEY";
          };
          modules = [
            ./cluster/configuration.nix
            ./cluster/server-vm-local.nix
          ];
        };

        server-vm = nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = {
            sshPublicKey = builtins.getEnv "DEPLOYER_SSH_PUBLIC_KEY";
          };
          modules = [
            ./cluster/configuration.nix
            ./cluster/server-vm-cloud.nix
          ];
        };
      };

      lib.${system} = {
        inherit mkAppEval mkAppPackage;
        mkDeployNix = deployNix: mkAppPackage { inherit deployNix; };

        mkDeployNixWithImage = { deployNix, image, rootDomain ? null, imagePullSecret ? null }:
          mkAppPackage {
            inherit deployNix;
            extraModules = [
              (_: {
                app.build.image = image;
              })
            ] ++ lib.optionals (rootDomain != null) [
              (_: { app.rootDomain = rootDomain; })
            ] ++ lib.optionals (imagePullSecret != null) [
              (cfg: {
                kubernetes.resources.deployments.${cfg.app.name}.spec.template.spec.imagePullSecrets = [
                  { name = imagePullSecret; }
                ];
              })
            ];
          };

        mkDeployNixWithRootDomain = { deployNix, rootDomain }:
          mkAppPackage {
            inherit deployNix;
            extraModules = [
              (_: { app.rootDomain = rootDomain; })
            ];
          };

        inherit (kubenix) evalModules;
        appModules = ./modules;
      };
    };
}
