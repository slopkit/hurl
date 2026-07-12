{
  description = "Web Agency — deploy small web apps with Nix + k3s";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";
    kubenix.url = "github:hall/kubenix";
    server-vm.url = "path:./server-vm";
    server-vm.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = inputs@{ self, nixpkgs, kubenix, server-vm, ... }:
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
        # Re-export server-vm flake packages for existing scripts/CI paths.
        inherit (server-vm.packages.${system}) server-vm-image server-vm-local;
        # Deployer: podman container that deploys apps to a running server.
        deployer-image = deployerImage;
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
              ({ config, ... }: {
                kubernetes.resources.deployments.${config.app.name}.spec.template.spec.imagePullSecrets = [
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
