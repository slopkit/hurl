{ lib, config, ... }:

let
  inherit (lib) mkIf;
in {
  config = mkIf (config.app ? name && config.app.postgres.enable) (
    let
      app = config.app;
      # Credentials reach a process only through dockerfile envFrom; static
      # sites have nothing to read them.
      guard = value:
        if app.type != "dockerfile"
        then throw "app.postgres.enable requires app.type = \"dockerfile\" (got \"${app.type}\")"
        else value;
    in {
      kubernetes.customTypes.database = {
        attrName = "databases";
        group = "kinda.rocks";
        version = "v1beta1";
        kind = "Database";
      };

      # db-operator writes POSTGRES_DB / POSTGRES_USER / POSTGRES_PASSWORD plus
      # the templates below into <name>-db-creds; dockerfile components load the
      # whole Secret through envFrom (types/dockerfile.nix).
      kubernetes.resources.databases."${app.name}-db" = guard {
        metadata.namespace = app.name;
        spec = {
          deletionProtected = !app.preview;
          # Required by the CRD (db-operator 2.28); backups run outside the operator.
          backup = { enable = false; cron = "0 0 * * *"; };
          instance = app.postgres.instance;
          secretName = "${app.name}-db-creds";
          credentials.templates = [{
            name = "DATABASE_URL";
            template = "postgres://{{ .Username }}:{{ .Password }}@{{ .Hostname }}:{{ .Port }}/{{ .Database }}?sslmode=disable";
            secret = true;
          }];
        };
      };
    }
  );
}
