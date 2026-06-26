{
  description = "Web Agency — deploy small web apps with Nix + k3s";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    kubenix.url = "github:hall/kubenix";
    flake-utils.url = "github:numtide/flake-utils";
    determinate.url = "github:DeterminateSystems/determinate";
  };

  outputs = inputs@{ self, nixpkgs, kubenix, flake-utils, determinate, ... }:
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

      deployerCiNixos = nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = { inherit inputs; };
        modules = [ ./ci/nixos/configuration.nix ];
      };

      deployerCiImage = pkgs.dockerTools.buildLayeredImage {
        name = "deployer-ci";
        tag = "latest";
        contents = [ deployerCiNixos.config.system.build.toplevel ];
        config = {
          Cmd = [ "${pkgs.bash}/bin/bash" ];
          WorkingDir = "/builds";
        };
      };
    in {
      packages.${system} = appPackages // {
        default = appPackages.example;
        vm = self.nixosConfigurations.webagency-vm.config.system.build.vm;
        deployer-ci-image = deployerCiImage;
      };

      nixosConfigurations = {
        webagency-vm = nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = {
            sshPublicKey = builtins.getEnv "DEPLOYER_SSH_PUBLIC_KEY";
          };
          modules = [
            ./cluster/configuration.nix
            ./cluster/vm-test.nix
          ];
        };
        deployer-ci = deployerCiNixos;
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

      devShells.${system}.default = let
        pkgs = nixpkgs.legacyPackages.${system};
        podmanRegistries = pkgs.writeText "podman-registries.conf" ''
          unqualified-search-registries = ["docker.io"]
        '';
      in pkgs.mkShell {
        packages = with pkgs; [
          kubectl
          kubenix.packages.${system}.default
          gitlab-runner
          gitlab-ci-local
          podman
          openssh
          curl
          jq
          zellij
        ];
        shellHook = ''
          export CONTAINERS_REGISTRIES_CONF="${podmanRegistries}"
        '';
      };
    };
}
