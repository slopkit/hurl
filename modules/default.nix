{ lib, config, ... }:

let
  app = config.app;
  inherit (lib) mkIf;
in {
  imports = [
    ./lib/types.nix
    ./types
    ./postgres.nix
    ./ingress.nix
    ./autodomain.nix
  ];

  config = mkIf (app ? name) {
    kubernetes.resources.namespaces.${app.name} = {
      metadata.name = app.name;
    };

    kubernetes.resources.services.${app.name} = {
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

    kubernetes.resources.configMaps."${app.name}-env" = {
      metadata.namespace = app.name;
      data = app.env;
    };
  };
}
