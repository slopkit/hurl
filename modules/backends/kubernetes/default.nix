{ lib, config, ... }:

let
  inherit (lib) mkIf;
in {
  imports = [
    ./env.nix
    ./labels.nix
    ./postgres.nix
    ./object-storage.nix
    ./preview-data.nix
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
      kubernetes.customTypes.s3bucket = {
        attrName = "s3buckets";
        group = "s3.techtailors.net";
        version = "v1";
        kind = "S3Bucket";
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
            }] ++ map (p: {
              name = "p${toString p}";
              port = p;
              targetPort = p;
              protocol = "TCP";
            }) (lib.filter (p: p != component.port) (component.extraPorts or []));
          };
        }) effectiveComponents
      );
    }
  );
}
