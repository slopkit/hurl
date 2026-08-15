{ lib, config, ... }:

let
  app = config.app;
  inherit (lib) mkIf;
  hasEnv = app.env != { };
  componentEnv = lib.filterAttrs (_: c: c.env != { }) app.components;
in {
  config = mkIf (app ? name) {
    kubernetes.resources.secrets = lib.mkMerge [
      (mkIf hasEnv {
        "${app.name}-env" = {
          metadata.namespace = app.name;
          type = "Opaque";
          stringData = app.env;
        };
      })
      (lib.mapAttrs' (name: component: {
        name = "${app.name}-${name}-env";
        value = {
          metadata.namespace = app.name;
          type = "Opaque";
          stringData = component.env;
        };
      }) componentEnv)
    ];
  };
}
