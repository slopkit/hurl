{ lib, ... }:

let
  inherit (lib) types mkOption;
in {
  options.app = {
    name = mkOption {
      type = types.str;
      description = "Application name, used as namespace and resource names";
    };

    type = mkOption {
      type = types.enum [ "dockerfile" "static" ];
      description = "Project type: dockerfile builds from Dockerfile, static serves pre-built HTML";
    };

    domain = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Custom domain. Null generates <name>.<rootDomain> automatically";
    };

    extraDomains = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Additional hostnames for the same ingress (TLS + routing)";
    };

    rootDomain = mkOption {
      type = types.str;
      default = "apps.example.com";
      description = "Root domain for auto-generated subdomains";
    };

    registry = mkOption {
      type = types.str;
      default = "ghcr.io/push";
      description = "Container registry for dockerfile type images";
    };

    postgres = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = "Provision a PostgreSQL database via db-operator";
      };

      size = mkOption {
        type = types.str;
        default = "1Gi";
        description = "Persistent volume size for PostgreSQL";
      };
    };

    storage = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = "Mount a persistent volume at /data (Dockerfile only)";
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
    };

    build = {
      dockerfile = mkOption {
        type = types.str;
        default = "Dockerfile";
        description = "Path to Dockerfile relative to deploy.nix";
      };

      image = mkOption {
        type = types.str;
        default = "";
        description = "Full container image reference (registry/name:tag). Auto-generated if empty";
      };
    };

    staticFiles = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = "Static text files for 'static' project type (key: filename, value: content)";
    };

    staticBinaryFiles = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = "Static binary files for 'static' project type (key: filename, value: base64-encoded content as a Nix string)";
    };

    env = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = ''
        Container environment variables (Kubernetes Secret).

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
      '';
    };

    resources = {
      cpu = mkOption {
        type = types.str;
        default = "250m";
        description = "CPU request/limit";
      };

      memory = mkOption {
        type = types.str;
        default = "512Mi";
        description = "Memory request/limit";
      };
    };

    replicas = mkOption {
      type = types.int;
      default = 1;
      description = "Number of replicas";
    };
  };
}
