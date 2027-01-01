{ lib, ... }:

let
  inherit (lib) types mkOption;

  storageOptions = {
    enable = mkOption {
      type = types.bool;
      default = false;
      description = "Mount persistent storage for this component";
    };

    size = mkOption {
      type = types.str;
      default = "1Gi";
      description = "Persistent volume size";
    };

    path = mkOption {
      type = types.str;
      default = "/data";
      description = "Mount path inside the container";
    };

    class = mkOption {
      type = types.str;
      default = "fast-essential";
      description = ''
        PersistentVolumeClaim storageClassName.
        Used for dockerfile component volumes and static-nginx content PVCs.
        Override when the cluster default differs (e.g. fast-essential-immediate).
      '';
    };
  };

  resourcesOptions = {
    cpu = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "CPU request/limit. Null inherits app.resources.cpu";
    };

    memory = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Memory request/limit. Null inherits app.resources.memory";
    };
  };

  deployOptions = {
    strategy = mkOption {
      type = types.nullOr (types.enum [ "rolling" "recreate" ]);
      default = null;
      description = ''
        How a new revision replaces the old one (Fly `[deploy] strategy`).
        `rolling` is Kubernetes RollingUpdate.
        `recreate` stops the old pod before starting the new one (single-writer volumes).
        Null derives it: `recreate` for a single-replica app with storage (an
        RWO volume cannot be mounted by two pods, so a rolling update stalls on
        the old pod and leaves the new one Pending), else `rolling`.
      '';
    };

    terminationGracePeriodSeconds = mkOption {
      type = types.ints.positive;
      default = 30;
      description = ''
        Seconds the pod gets between SIGTERM and SIGKILL. Raise it for an app
        that drains work on shutdown (a runtime finishing in-flight jobs), and
        keep the app's own drain budget below it.
      '';
    };
  };

  readinessOptions = {
    initialDelaySeconds = mkOption {
      type = types.nullOr types.ints.unsigned;
      default = null;
      description = ''
        Seconds from the start of a pod to the first question at `healthPath`.
        An app with `deploy.strategy = "recreate"` is away at least that long,
        so lower it for one that starts at once. Null is 5.
      '';
    };

    periodSeconds = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      description = ''
        Seconds between two questions at `healthPath`. Six in a row without an
        answer take the pod out of service until it answers again. Null is 10.
      '';
    };
  };

  componentType = types.submodule ({ name, ... }: {
    options = {
      dockerfile = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Dockerfile path relative to deploy.nix. Null uses image";
      };

      image = mkOption {
        type = types.str;
        default = "";
        description = "Full image reference. Auto-generated from dockerfile if empty";
      };

      imagePullPolicy = mkOption {
        type = types.enum [ "IfNotPresent" "Always" "Never" ];
        default = "IfNotPresent";
        description = "Kubernetes imagePullPolicy. Use Always with a :latest remote image";
      };

      previewFiles = mkOption {
        type = types.nullOr (types.submodule {
          options = {
            image = mkOption {
              type = types.str;
              description = "Image the preview runs in. Any with `sh` and `tar`, such as docker.io/library/node:26";
            };
            from = mkOption {
              type = types.str;
              description = ''
                What the preview runs, relative to deploy.nix and made before the
                deploy: a folder, or a .tar, .tar.gz or .tar.zst file.
              '';
            };
            run = mkOption {
              type = types.str;
              example = "exec node server.js";
              description = "Shell command that starts the app, in the folder with these files";
            };
            user = mkOption {
              type = types.nullOr types.ints.unsigned;
              default = null;
              description = "Number of the user it runs as. Null takes the image's";
            };
          };
        });
        default = null;
        description = ''
          Previews build no image for this component. The first deploy starts
          `image`, and each deploy sends it the files `from` and runs `run`
          there. While nothing else in deploy.nix changes, the pod stays and only
          the command starts again. The files are not on a volume, so a pod that
          is replaced waits for the next deploy. Production does not read this.
        '';
      };

      port = mkOption {
        type = types.port;
        default = 80;
        description = "HTTP port the component listens on";
      };

      extraPorts = mkOption {
        type = types.listOf types.port;
        default = [ ];
        description = ''
          Extra container and ClusterIP ports. Not added to Ingress.
          Use for cluster-internal listeners (for example Quack on 9494).
        '';
      };

      deploy = deployOptions;

      prefix = mkOption {
        type = types.listOf types.str;
        default = [ "/" ];
        description = "URL path prefixes this component serves on its domain";
      };

      domain = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Hostname for this component. Null uses app.domain";
      };

      extraDomains = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Additional hostnames for the same component";
      };

      localOnly = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Restrict this component to the LAN. Public DNS must not publish the
          hostname. The active backend enforces a local-network allowlist.
        '';
      };

      env = mkOption {
        type = types.attrsOf types.str;
        default = { };
        description = "Component environment variables";
      };

      storage = storageOptions;

      resources = resourcesOptions;

      replicas = mkOption {
        type = types.nullOr types.int;
        default = null;
        description = "Replica count. Null inherits app.replicas";
      };

      healthPath = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "HTTP path for liveness/readiness. Null disables probes";
      };

      readiness = readinessOptions;

      privileged = mkOption {
        type = types.bool;
        default = false;
        description = "Run the container privileged (bwrap / KVM).";
      };

      serviceAccountName = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Kubernetes ServiceAccount for the component pod. Null inherits app.serviceAccountName";
      };
    };
  });
in {
  options.app = {
    name = mkOption {
      type = types.str;
      description = "Application name (namespace / resource prefix)";
    };

    type = mkOption {
      type = types.enum [ "dockerfile" "static" "static-nginx" ];
      description = "Project type: dockerfile builds images, static uploads to S3, static-nginx serves from a PVC";
    };

    preview = mkOption {
      type = types.bool;
      default = false;
      description = "Ephemeral GitLab review app. Preview S3 buckets are not deletion-protected";
    };

    personal = mkOption {
      type = types.bool;
      default = false;
      description = ''
        The app belongs to a Personal Organisation in Pile and runs in the closed
        namespace that the provisioner made for it (docs/guide.md, "Apps of
        Personal Organisations"). Says in the manifests what the cluster insists
        on there: the server's certificate, and containers whose root is nobody
        on the node. Only images that the app builds itself, and no `sso`,
        `postgres`, `objectStorage`, `localOnly`, `privileged` or previews.
        dockerfile apps only.
      '';
    };

    previewData = mkOption {
      type = types.enum [ "empty" "copy" ];
      default = "empty";
      description = ''
        What a preview starts with. `copy` gives each one a copy of the live
        Postgres database (`postgres`) and of the live volumes (`storage`), made
        by the provisioner. It keeps that copy, with what is changed in it, until
        the preview is removed. Files in `objectStorage` are not copied.

        The copy is complete: whoever can run code in a preview can read every
        user's data and every secret the app keeps there. Only what the default
        branch has deployed counts, so a branch cannot turn this on for itself.
        dockerfile apps only.
      '';
    };

    domain = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Primary hostname. Null generates <name>.<rootDomain>";
    };

    extraDomains = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Additional hostnames for the primary app";
    };

    rootDomain = mkOption {
      type = types.str;
      default = "apps.example.com";
      description = "Root domain for auto-generated subdomains";
    };

    sso = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = "Require SSO on non-localOnly routes";
      };

      publicPaths = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "/public" ];
        description = ''
          Path prefixes that stay open when `sso.enable` is set, for example a
          public JSON endpoint on an SSO-protected panel. Push routes each one
          through a second Ingress without the SSO middleware, to the component
          whose prefix matches it longest on the same host. dockerfile apps only.
        '';
      };
    };

    cors = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          static only: answer cross-origin requests on the primary host with
          CORS headers, set by a Traefik `headers` Middleware on the app's
          ingress. The bucket's own S3 CORS rules are not touched, so no
          bucket-owner key is needed. Preflight (OPTIONS) requests are answered
          by Traefik.
        '';
      };

      allowOrigins = mkOption {
        type = types.listOf types.str;
        default = [ "*" ];
        example = [ "https://example.com" ];
        description = "Origins sent back in Access-Control-Allow-Origin; `*` allows any";
      };

      allowMethods = mkOption {
        type = types.listOf types.str;
        default = [ "GET" "HEAD" "OPTIONS" ];
        description = "Access-Control-Allow-Methods";
      };

      allowHeaders = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Access-Control-Allow-Headers: request headers a preflight may ask for";
      };

      maxAge = mkOption {
        type = types.int;
        default = 3600;
        description = "Access-Control-Max-Age in seconds: how long a browser caches a preflight";
      };
    };

    pullSecret = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Optional registry pull credential name";
    };

    registry = mkOption {
      type = types.str;
      default = "ghcr.io/push";
      description = "Container registry for dockerfile images";
    };

    postgres = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Provision a PostgreSQL database (db-operator `Database` CR) on
          `postgres.instance`. dockerfile apps only.

          Every component gets the Secret `<name>-db-creds` through envFrom:
          `DATABASE_URL` (`postgres://user:pass@host:port/db?sslmode=disable`)
          plus db-operator's `POSTGRES_DB`, `POSTGRES_USER`, `POSTGRES_PASSWORD`.
          Pods start once the operator has created the database. Preview apps
          drop the database when the preview stops; others are deletion-protected.
        '';
      };

      instance = mkOption {
        type = types.str;
        default = "postgres-main";
        description = ''
          db-operator `DbInstance` to create the database on. `postgres-main`
          is the instance on the cluster Push deploys to (agentix) and on the
          Push server VM.
        '';
      };

      size = mkOption {
        type = types.str;
        default = "1Gi";
        description = "Unused: the database lives on the shared instance's volume";
      };
    };

    objectStorage = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Provision a private S3 bucket (s3-operator `S3Bucket` CR, not a
          website bucket) and an access key for it. dockerfile apps only.

          Every component gets the Secret `<name>-objects` through envFrom:
          `S3_ENDPOINT`, `S3_BUCKET`, `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`,
          `S3_REGION`, plus the same values as `AWS_ENDPOINT_URL`,
          `AWS_DEFAULT_REGION`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` for
          AWS SDKs. The endpoint is cluster-internal and needs path-style access.
          Stopping a preview empties its bucket; the s3-operator leaves the empty
          Garage bucket and key behind. Other buckets are deletion-protected.
        '';
      };

      bucket = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Bucket name. Null uses app.name. Bucket names are global on the S3
          instance (Garage), so pick a unique one when overriding.
        '';
      };

      instance = mkOption {
        type = types.str;
        default = "garage";
        description = "s3-operator `S3Instance` to create the bucket on";
      };
    };

    storage = storageOptions;

    build = {
      dockerfile = mkOption {
        type = types.str;
        default = "Dockerfile";
        description = "Path to Dockerfile relative to deploy.nix";
      };

      image = mkOption {
        type = types.str;
        default = "";
        description = "Full container image reference. Auto-generated if empty";
      };

      command = mkOption {
        type = types.str;
        default = "";
        example = "bun install --frozen-lockfile && bun run build";
        description = "static: shell command run in the deploy.nix directory before upload, e.g. a site generator. Empty skips the build";
      };

      packages = mkOption {
        type = types.listOf types.str;
        default = [ "bun" ];
        description = "static: nixpkgs attribute names on PATH while `build.command` runs";
      };
    };

    staticPaths = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Relative paths under the deploy.nix directory uploaded to S3 (static) or copied onto a PVC (static-nginx) at apply time";
    };

    staticRoot = mkOption {
      type = types.str;
      default = "";
      example = "dist";
      description = "static: directory under deploy.nix, usually `build.command`'s output, whose whole tree is uploaded as the site root. Replaces `staticPaths`";
    };

    staticUpload = mkOption {
      type = types.bool;
      default = true;
      description = ''
        static: false makes the deploy upload nothing. Push still owns the
        bucket, its key and the ingress, and another writer fills the bucket
        (for example `rig publish` for an image repository). Leave
        `staticPaths`, `staticRoot` and `build.command` unset. Uploads never
        delete objects, so turning this on later only adds files.
      '';
    };

    contentRevision = mkOption {
      type = types.str;
      default = "dev";
      description = "Deploy revision suffix for static content (set from CI_COMMIT_SHORT_SHA in deploy)";
    };

    staticContent = {
      size = mkOption {
        type = types.str;
        default = "64Mi";
        description = "Size of static site content storage";
      };
    };

    env = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = ''
        Application environment variables.

        Reference GitLab CI/CD values as `variables.VAR_NAME` when deploy.nix is
        `{ variables, ... }:`; Push discovers required names from those references.
        Plain attrsets work for static apps with no CI variables:

        ```nix
        { variables, ... }:
        {
          app.env = {
            PORT = "80";
            ADMIN_ENCRYPTION_KEY = variables.ADMIN_ENCRYPTION_KEY;
          };
        }
        ```

        Push also exports a few names of its own, so a deploy.nix does not have to
        spell out cluster DNS: `PUSH_POSTGRES_HOST` is the address of the Postgres
        instance Push provisions (the headless service, which resolves to the pod
        rather than the ClusterIP). Reference it the same way, and compare against
        `""` rather than relying on `or` — an unset reference evaluates to an empty
        string:

        ```nix
        host = if variables.PUSH_POSTGRES_HOST or "" != ""
               then variables.PUSH_POSTGRES_HOST
               else "postgresql-hl.postgresql.svc.cluster.local";
        ```
      '';
    };

    resources = {
      cpu = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Default CPU request/limit. Null omits Kubernetes CPU requests";
      };

      memory = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Default memory request/limit. Null omits Kubernetes memory requests";
      };
    };

    replicas = mkOption {
      type = types.int;
      default = 1;
      description = "Default replica count";
    };

    serviceAccountName = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = ''
        Default Kubernetes ServiceAccount for component pods. Null leaves the
        namespace `default` ServiceAccount in place (the generated Deployment
        omits `serviceAccountName`). The ServiceAccount must already exist in
        the app namespace.
      '';
    };

    components = mkOption {
      type = types.attrsOf componentType;
      default = { };
      description = ''
        Optional named components. Empty keeps a single-process app.

        Each component may set its own domain, prefix, port, extraPorts, deploy.strategy, and localOnly flag.
        Components without domain share app.domain and are routed by prefix.
      '';
    };
  };
}
