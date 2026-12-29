# `app.vm`: what the VM backend needs on top of modules/app.nix.
{ lib, ... }:

let
  inherit (lib) types mkOption;

  cramType = types.submodule {
    options = {
      domain = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "hunt.slopkit.dev";
        description = "Host that serves the app's `.well-known/cram/` update pointers";
      };

      url = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "https://pile.example.com/pkg/acme/files/hunt/.well-known/cram";
        description = "Instead of `domain`: where the app's update pointers are, its `update_url` in cram.toml";
      };

      channel = mkOption {
        type = types.str;
        default = "stable";
        description = "Update channel the VM installs and follows";
      };

      args = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "serve" ];
        description = "Arguments that start the server";
      };
    };
  };

  secretType = types.submodule {
    options = {
      from = mkOption {
        type = types.enum [
          "generate"
          "ask"
        ];
        description = ''
          `generate`: 32 random bytes in hex, made on the VM at install time.
          `ask`: the person deploying gives the value.
        '';
      };

      description = mkOption {
        type = types.str;
        description = "One line shown where the value is asked for or printed";
      };

      optional = mkOption {
        type = types.bool;
        default = false;
        description = "`ask` only: an empty answer is allowed";
      };
    };
  };
in
{
  options.app.components = mkOption {
    type = types.attrsOf (
      types.submodule {
        options.cram = mkOption {
          type = types.nullOr cramType;
          default = null;
          description = ''
            Run a Cram binary as a systemd service instead of a container. It
            must listen on 127.0.0.1 and the component's `port`.
          '';
        };
      }
    );
  };

  options.app.vm = {
    title = mkOption {
      type = types.str;
      description = "Product name shown in cloud consoles";
    };

    baseUrl = mkOption {
      type = types.str;
      example = "https://rig.slopkit.dev/vm";
      description = "Public URL of the directory the generated files are served from. VMs update from `<baseUrl>/apt`";
    };

    awsTemplateUrl = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "S3 URL of the uploaded aws.json. CloudFormation launch links only accept templates stored in S3";
    };

    linodeStackScriptId = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      description = "Id of the public StackScript made from linode.sh";
    };

    memoryGb = mkOption {
      type = types.enum [
        2
        4
        8
      ];
      default = 4;
      description = "Memory of the VM the cloud templates pick by default";
    };

    diskGb = mkOption {
      type = types.ints.positive;
      default = 30;
      description = "Disk of the VM the cloud templates create";
    };

    autoUpdate = mkOption {
      type = types.bool;
      default = true;
      description = "Install new images, Cram releases and versions of the VM setup every day";
    };

    postgresVersion = mkOption {
      type = types.ints.between 18 99;
      default = 18;
      description = ''
        Major version of the database with `app.postgres.enable`. A newer one
        cannot read the data of an older one, so a VM that has a database
        refuses a setup with another number and keeps running as it is
      '';
    };

    secrets = mkOption {
      type = types.attrsOf secretType;
      default = { };
      description = "How the VM fills each `variables.NAME` the file refers to";
    };

    packages = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "fonts-dejavu-core" ];
      description = "Debian packages the app needs on the VM";
    };

    setup = mkOption {
      type = types.lines;
      default = "";
      description = ''
        POSIX shell run as root before the services start, and again on every
        package upgrade. It runs inside dpkg, so it cannot use apt: list
        packages in `packages`
      '';
    };

    nextSteps = mkOption {
      type = types.lines;
      default = "";
      description = "Text shown after the install and at SSH login. `@HOST@` becomes the VM's address";
    };
  };
}
