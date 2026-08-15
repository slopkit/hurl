{ lib, config, ... }:

let
  app = config.app;
  inherit (lib) mkIf;
  hasComponents = app.components != { };
in {
  imports = [
    ./env.nix
    ./postgres.nix
    ./route.nix
    ./types
  ];

  config = mkIf (app ? name) {
    kubernetes.resources.namespaces.${app.name} = {
      metadata.name = app.name;
    };

    kubernetes.resources.services = lib.mkMerge [
      (mkIf (!hasComponents) {
        ${app.name} = {
          metadata.namespace = app.name;
          spec = {
            selector.app = app.name;
            ports = [{
              name = "http";
              port = 80;
              targetPort = 80;
              protocol = "TCP";
            }];
          };
        };
      })
      (mkIf hasComponents (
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
        }) app.components
      ))
    ];
  };
}
