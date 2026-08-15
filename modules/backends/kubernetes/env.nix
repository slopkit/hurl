{ lib, config, ... }:

let
  inherit (lib) mkIf;
in {
  config = mkIf (config.app ? name) (
    let
      app = config.app;
      hasEnv = app.env != { };
      componentEnv = lib.filterAttrs (_: c: c.env != { }) app.components;
    in {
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
     }
   );
}
