{
  description = "Web Agency — deploy small web apps with Nix + k3s";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    kubenix.url = "github:hall/kubenix";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, kubenix, flake-utils, ... }:
    let
      system = "x86_64-linux";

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
    in {
      packages.${system} = appPackages // {
        default = appPackages.example;
        vm = self.nixosConfigurations.webagency-vm.config.system.build.vm;
      };

      nixosConfigurations.webagency-vm = nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {
          sshPublicKey = builtins.getEnv "DEPLOYER_SSH_PUBLIC_KEY";
        };
        modules = [
          ./cluster/configuration.nix
          ./cluster/vm-test.nix
        ];
      };

      lib.${system} = {
        inherit mkAppEval mkAppPackage;
        mkDeployNix = deployNix: mkAppPackage { inherit deployNix; };

        mkDeployNixWithImage = { deployNix, image }:
          mkAppPackage {
            inherit deployNix;
            extraModules = [
              (_: {
                app.build.image = image;
              })
            ];
          };

        inherit (kubenix) evalModules;
        appModules = ./modules;
      };

      devShells.${system}.default = nixpkgs.legacyPackages.${system}.mkShell {
        packages = with nixpkgs.legacyPackages.${system}; [
          kubectl
          kubenix.packages.${system}.default
          gitlab-runner
          docker
          openssh
          curl
          jq
          zellij
        ];
      };
    };
}
