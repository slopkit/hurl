{ lib, config, ... }:

let
  inherit (lib) mkIf;
in {
  imports = [
    ./env.nix
    ./postgres.nix
    ./route.nix
    ./types
  ];

  config = mkIf (config.app ? name) (
    let
      app = config.app;

      effectiveComponents =
        if app.components != { } then app.components
        else {
          ${app.name} = {
            port = 80;
          };
        };
    in {
      kubernetes.resources.namespaces.${app.name} = {
        metadata.name = app.name;
      };

      kubernetes.resources.services = lib.mkIf (app.type != "static") (
        lib.mapAttrs (name: component: {
          metadata.namespace = app.name;
          spec = {
            selector.app = name;
            ports = [{
              name = "http";
              port = component.port;
              targetPort = component.port;
              protocol = "TCP";
            }];
          };
        }) effectiveComponents
      );
    }
  );
}
