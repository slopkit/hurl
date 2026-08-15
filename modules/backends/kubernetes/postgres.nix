{ lib, config, ... }:

let
  inherit (lib) mkIf;
in {
  config = mkIf (config.app ? name && config.app.postgres.enable) (
    let
      app = config.app;
    in {
      kubernetes.resources.customResources."kinda.rocks/v1beta1".databases."${app.name}-db" = {
        metadata.namespace = app.name;
        spec = {
          deletionProtected = false;
          instance = "postgres-main";
          secretName = "${app.name}-db-creds";
        };
      };
    }
  );
}
