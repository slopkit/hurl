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

      # What runs an app on one VM (modules/backends/vm): `files` to publish and
      # the contents of its Debian `package`.
      mkVmFiles = { deployNix, extraModules ? [ ] }:
        let
          placeholders = import ./modules/backends/vm/placeholders.nix { inherit lib; };
        in
        (lib.evalModules {
          modules = [
            ./modules/app.nix
            ./modules/backends/vm
            (deployLib.callDeployWith placeholders.mark deployNix)
          ] ++ extraModules;
        }).config.vm;

      appPackages = {
        example = mkAppPackage { deployNix = ./apps/example/deploy.nix; };
        example-static = mkAppPackage { deployNix = ./apps/example-static/deploy.nix; };
        example-web = mkAppPackage { deployNix = ./apps/example-web/deploy.nix; };
        example-data = mkAppPackage { deployNix = ./apps/example-data/deploy.nix; };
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
        # `nix run <push>#vm-files -- vm.nix <output directory>`
        vm-files = pkgs.writeShellApplication {
          name = "vm-files";
          runtimeInputs = [ pkgs.jq ];
          text = ''PUSH_FLAKE=${self} exec bash ${./ci/vm-files.sh} "$@"'';
        };
      };

      lib.${system} = {
        inherit mkAppEval mkAppPackage mkVmFiles;
        inherit (deployLib) listDeployApp;
        mkDeployNix = deployNix: mkAppPackage { inherit deployNix; };

        listDeployEnv = deployNix: (deployLib.listDeployApp deployNix).env;

        listComponents = deployNix: (deployLib.listDeployApp deployNix).components;

        listStaticPaths = deployNix:
          (deployLib.callDeploy deployNix).app.staticPaths or [ ];

        mkDeployNixWithImage = {
          deployNix,
          image ? "",
          images ? { },
          rootDomain ? null,
          imagePullSecret ? null,
          contentRevision ? null,
          preview ? false,
          previewName ? "",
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
            ] ++ lib.optionals preview [
              ({ lib, ... }: {
                app.name = lib.mkForce previewName;
                app.domain = lib.mkForce null;
                app.extraDomains = lib.mkForce [ ];
                app.preview = true;
                app.sso.enable = lib.mkForce false;
              })
            ];
          };

        mkDeployNixWithRootDomain = {
          deployNix,
          rootDomain,
          contentRevision ? "dev",
          preview ? false,
          previewName ? "",
        }:
          mkAppPackage {
            inherit deployNix;
            extraModules = [
              (_: {
                app.rootDomain = rootDomain;
                app.contentRevision = contentRevision;
              })
            ] ++ lib.optionals preview [
              ({ lib, ... }: {
                app.name = lib.mkForce previewName;
                app.domain = lib.mkForce null;
                app.extraDomains = lib.mkForce [ ];
                app.preview = true;
                app.sso.enable = lib.mkForce false;
              })
            ];
          };

        inherit (kubenix) evalModules;
        appModules = ./modules;
      };
    };
}
