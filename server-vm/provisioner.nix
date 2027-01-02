{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.push.provision;
  helper = "${./provisioner}/provision-app.sh";
  server = "${./provisioner}/provision-server.py";
  tokensFile =
    if cfg.tokens != { } then
      pkgs.writeText "push-provision-tokens.json" (
        builtins.toJSON (
          lib.mapAttrs (app: token: {
            inherit token;
            registry = cfg.registries.${app} or "";
          }) cfg.tokens
        )
      )
    else
      cfg.tokensFile;
  newApps = pkgs.writeText "push-new-apps.json" (
    builtins.toJSON {
      inherit (cfg.newApps)
        host
        port
        issuer
        audience
        organisations
        domains
        ;
      personal =
        if cfg.newApps.personal.enable then
          {
            inherit (cfg.newApps.personal)
              registry
              domains
              each
              most
              ;
          }
        else
          null;
      state = "/var/lib/push-provision/apps.json";
    }
  );
  python = pkgs.python3.withPackages (
    ps: lib.optionals cfg.newApps.enable ([ ps.pyjwt ] ++ ps.pyjwt.optional-dependencies.crypto)
  );
  provisionerCli = pkgs.writeShellScriptBin "push-provisioner" ''
    export PUSH_ADMIN_KUBECONFIG="''${PUSH_ADMIN_KUBECONFIG:-${cfg.adminKubeconfig}}"
    export PUSH_K3S_BIN="''${PUSH_K3S_BIN:-${cfg.k3sBin}}"
    export PUSH_API_SERVER="''${PUSH_API_SERVER:-${cfg.apiServer}}"
    export PATH="${
      lib.makeBinPath [
        cfg.postgresqlPackage
        pkgs.python3
      ]
    }:$PATH"
    export PUSH_PRIVILEGED_APPS="''${PUSH_PRIVILEGED_APPS:-${lib.concatStringsSep " " cfg.privilegedApps}}"
    export PUSH_PERSONAL_CLOSED="''${PUSH_PERSONAL_CLOSED:-${lib.concatStringsSep " " cfg.newApps.personal.closed}}"
    exec ${pkgs.bash}/bin/bash ${helper} "$@"
  '';
in
{
  imports = [
    ./personal-host.nix
    ./personal-backup.nix
  ];

  options.push.provision = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Run the privileged Push provisioner service (preview namespaces/RBAC, credentials, image import).";
    };

    host = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Address the provisioner HTTP service listens on.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 7878;
      description = "Port the provisioner HTTP service listens on.";
    };

    apiServer = lib.mkOption {
      type = lib.types.str;
      default = "https://127.0.0.1:6443";
      description = "Kubernetes API server URL written into credentials, as CI runners reach it.";
    };

    adminKubeconfig = lib.mkOption {
      type = lib.types.str;
      default = "/etc/rancher/k3s/k3s.yaml";
      description = "Admin kubeconfig the provisioner uses (root-readable).";
    };

    k3sBin = lib.mkOption {
      type = lib.types.str;
      default = "${pkgs.k3s}/bin/k3s";
      description = "k3s binary used for privileged image import and pull.";
    };

    postgresqlPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.postgresql_18;
      defaultText = lib.literalExpression "pkgs.postgresql_18";
      description = ''
        Postgres whose pg_dump and psql copy live databases for previews
        (`app.previewData`). As new as the server, or newer.
      '';
    };

    privilegedApps = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Apps with `privileged` components. Their namespaces and previews accept
        privileged pods, so every job that deploys one can become root on the node.
        All other apps get the Pod Security level `baseline`.
      '';
    };

    tokensFile = lib.mkOption {
      type = lib.types.str;
      default = "/etc/push-provision/tokens.json";
      description = "Root-only JSON file mapping app name to provisioning token.";
    };

    tokens = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Inline app->token map for local/test VMs. Production should use tokensFile.";
    };

    registries = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "app->registry project prefix (e.g. registry.example/slopkit/roast) whose image tars the app may import.";
    };

    previews = {
      enable = lib.mkEnableOption "one more port that answers only what previews need, each request with the app's token, and never for `privilegedApps`. Put a proxy with HTTPS before it, and steps and jobs anywhere can make previews";

      host = lib.mkOption {
        type = lib.types.str;
        default = "127.0.0.1";
        description = "Address for previews only.";
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 7880;
        description = "Port for previews only.";
      };
    };

    newApps = {
      enable = lib.mkEnableOption "a second port where a server such as Pile makes new apps (`POST /v1/apps`), each with a token (JWT) that it signs. It cannot touch an app, a namespace or a host that exists";

      host = lib.mkOption {
        type = lib.types.str;
        default = "127.0.0.1";
        description = "Address for new apps. Nothing else is served there.";
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 7879;
        description = "Port for new apps.";
      };

      issuer = lib.mkOption {
        type = lib.types.str;
        example = "https://code.example.com";
        description = "Server whose tokens count, without a slash at the end. Its public keys are read from /.well-known/jwks.json there.";
      };

      audience = lib.mkOption {
        type = lib.types.str;
        default = "push-provisioner";
        description = "What the claim `aud` of the tokens has to be.";
      };

      organisations = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        example = {
          "01a2c119-bca9-7213-8da2-b3e2e0f76c09" = "code.example.com/acme";
        };
        description = "Id of each organisation that may make apps -> where the registry has the images of its repositories.";
      };

      domains = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        example = [ "example.com" ];
        description = "New apps may only ask for host names below these domains.";
      };

      personal = {
        enable = lib.mkEnableOption ''
          new apps for everybody's Personal Organisation at the issuer (the claim
          `personal`). Such an app gets a namespace that the cluster closes: no
          way to other apps, to the nodes or to private networks, limits on what
          it uses, its own hosts and images only, and no previews. Needs
          Kubernetes 1.34 or newer, Traefik in kube-system, and k3s's network
          policies (on by default). The node closes what those leave open
          (personal-host.nix), with a container runtime for these pods alone:
          k3s restarts once, and other pods keep theirs'';

        registry = lib.mkOption {
          type = lib.types.str;
          example = "code.example.com";
          description = "Where the issuer has images. Those of an app are below <registry>/<organisation>/<repository>.";
        };

        domains = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          example = [ "example.app" ];
          description = ''
            These apps answer one label below these domains, with the default
            certificate of Traefik, so that has to be for `*.<domain>`. Take a
            domain that carries nothing else: a site can read and set cookies of
            its whole domain, a login for all of `example.com` included.
          '';
        };

        each = lib.mkOption {
          type = lib.types.ints.positive;
          default = 3;
          description = "How many apps one Personal Organisation can have.";
        };

        most = lib.mkOption {
          type = lib.types.ints.positive;
          default = 20;
          description = "How many apps all Personal Organisations can have together.";
        };

        k3sDataDir = lib.mkOption {
          type = lib.types.path;
          default = "/var/lib/rancher/k3s";
          description = "The `--data-dir` of k3s.";
        };

        dns = lib.mkOption {
          type = lib.types.str;
          default = "10.43.0.10";
          description = "The address of the cluster's DNS, as k3s has it unless it is told otherwise (`--cluster-dns`).";
        };

        closed = lib.mkOption {
          type = lib.types.listOf (lib.types.strMatching "[0-9.]+/[0-9]+");
          default = [ ];
          example = [ "203.0.113.7/32" ];
          description = "Addresses that these apps cannot reach either. Private networks and the addresses of the nodes are always closed.";
        };
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion =
          !cfg.newApps.personal.enable
          || !lib.any (
            personal:
            lib.any (
              other: personal == other || lib.hasSuffix ".${other}" personal || lib.hasSuffix ".${personal}" other
            ) cfg.newApps.domains
          ) cfg.newApps.personal.domains;
        message = "push.provision.newApps.personal.domains shares a domain with newApps.domains. Apps of strangers would get the cookies of the others.";
      }
      {
        assertion = !cfg.newApps.personal.enable || cfg.newApps.personal.domains != [ ];
        message = "push.provision.newApps.personal needs a domain.";
      }
      {
        # Before that, Pod Security let a probe ask any address, from the node.
        assertion =
          !cfg.newApps.personal.enable || lib.versionAtLeast config.services.k3s.package.version "1.34";
        message = "push.provision.newApps.personal needs k3s 1.34 or newer.";
      }
    ];

    environment.systemPackages = [
      provisionerCli
      pkgs.python3
    ];

    systemd.tmpfiles.rules = [
      "d /etc/push-provision 0700 root root -"
    ];

    systemd.services.push-provisioner = {
      description = "SlopKit Push privileged provisioner";
      after = [ "k3s.service" ];
      wants = [ "k3s.service" ];
      wantedBy = [ "multi-user.target" ];
      path = with pkgs; [
        kubectl
        bash
        coreutils
        gnugrep
        systemd
        python3
        cfg.postgresqlPackage
      ];
      environment = {
        PUSH_PROVISION_TOKENS_FILE = tokensFile;
        PUSH_PROVISION_HOST = cfg.host;
        PUSH_PROVISION_PORT = toString cfg.port;
        PUSH_API_SERVER = cfg.apiServer;
        PUSH_ADMIN_KUBECONFIG = cfg.adminKubeconfig;
        PUSH_PROVISION_HELPER = helper;
        PUSH_K3S_BIN = cfg.k3sBin;
        PUSH_PRIVILEGED_APPS = lib.concatStringsSep " " cfg.privilegedApps;
        PUSH_PERSONAL_CLOSED = lib.concatStringsSep " " cfg.newApps.personal.closed;
      }
      // lib.optionalAttrs cfg.previews.enable {
        PUSH_PROVISION_PREVIEWS_HOST = cfg.previews.host;
        PUSH_PROVISION_PREVIEWS_PORT = toString cfg.previews.port;
      }
      // lib.optionalAttrs cfg.newApps.enable {
        PUSH_PROVISION_NEW_APPS = newApps;
        SSL_CERT_FILE = config.security.pki.caBundle;
      };
      serviceConfig = {
        ExecStart = "${python}/bin/python3 ${server}";
        # What was made for new apps, their tokens included.
        StateDirectory = "push-provision";
        StateDirectoryMode = "0700";
        Restart = "on-failure";
        RestartSec = "5s";
      };
      unitConfig.ConditionPathExists = tokensFile;
    };
  };
}
