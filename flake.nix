{
  description = "SlopKit Push — deploy small web apps with Nix + k3s";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.05";
    kubenix.url = "github:hall/kubenix";
  };

  outputs = inputs@{ self, nixpkgs, kubenix, ... }:
    let
      # Server VM is a separate flake inside the repo; importing via
      # builtins.getFlake avoids a mutable path lock in the main
      # flake.lock (Lix 2.95 errors on `path:./server-vm` with
      # `locked: {path,type}` and no narHash).
      server-vm =
        if builtins.pathExists ./server-vm/flake.nix
        then builtins.getFlake "path:./server-vm"
        else { packages.x86_64-linux = { }; };
    in
    let
      system = "x86_64-linux";
      lib = nixpkgs.lib;
      deployLib = import ./lib/normalize-deploy.nix { inherit lib; };

      mkAppEval = { deployNix, extraModules ? [ ] }:
        kubenix.evalModules.${system} {
          module = { kubenix, ... }: {
            imports = [
              kubenix.modules.k8s
              ./modules
              (deployLib.callDeploy deployNix)
            ] ++ extraModules;
          };
        };

      mkAppPackage = args: (mkAppEval args).config.kubernetes.result;

      appPackages = {
        example = mkAppPackage { deployNix = ./apps/example/deploy.nix; };
        example-static = mkAppPackage { deployNix = ./apps/example-static/deploy.nix; };
        example-web = mkAppPackage { deployNix = ./apps/example-web/deploy.nix; };
      };

      pkgs = nixpkgs.legacyPackages.${system};

      pushImage = import ./ci/push-image.nix { inherit pkgs; };
    in {
      packages.${system} = appPackages // {
        default = appPackages.example;
        # Re-export server-vm flake packages for existing scripts/CI paths.
        inherit (server-vm.packages.${system}) server-vm-image server-vm-local;
        # SlopKit Push: podman container that deploys apps to a running server.
        push-image = pushImage;
      };

      lib.${system} = {
        inherit mkAppEval mkAppPackage;
        mkDeployNix = deployNix: mkAppPackage { inherit deployNix; };

        listDeployEnv = deployNix:
          let
            evaluated = (deployLib.callDeploy deployNix).app;
            componentEnv = lib.foldl' (acc: component: acc // (component.env or { })) { }
              (lib.attrValues (evaluated.components or { }));
          in (evaluated.env or { }) // componentEnv;

        listComponents = deployNix:
          (deployLib.callDeploy deployNix).app.components or { };

        listStaticPaths = deployNix:
          (deployLib.callDeploy deployNix).app.staticPaths or [ ];

        mkDeployNixWithImage = {
          deployNix,
          image ? "",
          images ? { },
          rootDomain ? null,
          imagePullSecret ? null,
          contentRevision ? null,
        }:
          mkAppPackage {
            inherit deployNix;
            extraModules = [
              (_: {
                app.build.image = lib.mkIf (image != "") image;
                app.components = lib.mapAttrs (_: img: { image = img; }) images;
              })
            ] ++ lib.optionals (rootDomain != null) [
              (_: { app.rootDomain = rootDomain; })
            ] ++ lib.optionals (imagePullSecret != null) [
              (_: { app.pullSecret = imagePullSecret; })
            ] ++ lib.optionals (contentRevision != null) [
              (_: { app.contentRevision = contentRevision; })
            ];
          };

        mkDeployNixWithRootDomain = { deployNix, rootDomain, contentRevision ? "dev" }:
          mkAppPackage {
            inherit deployNix;
            extraModules = [
              (_: {
                app.rootDomain = rootDomain;
                app.contentRevision = contentRevision;
              })
            ];
          };

        inherit (kubenix) evalModules;
        appModules = ./modules;
      };
    };
}
