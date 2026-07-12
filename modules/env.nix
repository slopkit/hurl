{ lib, config, ... }:

let
  app = config.app;
  inherit (lib) mkIf;
  hasEnv = app.env != { };
in {
  config = mkIf (app ? name) {
    kubernetes.resources.secrets."${app.name}-env" = mkIf hasEnv {
      metadata.namespace = app.name;
      type = "Opaque";
      stringData = app.env;
    };
  };
}
