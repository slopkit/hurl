{
  description = "Web Agency — deploy small web apps with Nix + k3s";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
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

      deployerCiNixos = nixpkgs.lib.nixosSystem {
        inherit system;
        modules = [ ./ci/nixos/configuration.nix ];
      };

      deployerCiImage = pkgs.dockerTools.buildLayeredImage {
        name = "deployer-ci";
        tag = "latest";
        contents = [ deployerCiNixos.config.system.build.toplevel ];
        # containerd 2.2+ (k3s GitLab runner) rejects absolute symlinks under /etc.
        # NixOS toplevel has etc -> /nix/store/...; passwd/group are activation-time only.
        extraCommands = ''
          if [ -L etc ]; then
            storeEtc=$(readlink -f etc)
            rm etc
            mkdir -p etc
            cat > etc/passwd <<'EOF'
root:x:0:0:root:/root:/bin/bash
nobody:x:65534:65534:Nobody:/var/empty:/sbin/nologin
EOF
            cat > etc/group <<'EOF'
root:x:0:
nobody:x:65534:
EOF
            for f in "$storeEtc"/*; do
              base=$(basename "$f")
              case "$base" in passwd|group) continue ;; esac
              ln -s "$(realpath --relative-to="$(pwd)/etc" "$f")" "etc/$base"
            done
          fi
        '';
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
    };
}
