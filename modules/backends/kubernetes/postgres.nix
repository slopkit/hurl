{ lib, config, ... }:

let
  app = config.app;
  inherit (lib) mkIf;
in {
  config = mkIf (app ? name && app.postgres.enable) {
    kubernetes.resources.customResources."kinda.rocks/v1beta1".databases."${app.name}-db" = {
      metadata.namespace = app.name;
      spec = {
        deletionProtected = false;
        instance = "postgres-main";
        secretName = "${app.name}-db-creds";
      };
    };
  };
}
