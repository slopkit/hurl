{ lib, config, ... }:

let
  app = config.app;
  inherit (lib) mkIf;
  domain = if app.domain != null then app.domain else "${app.name}.${app.rootDomain}";
in {
  config = mkIf (app ? name) {
    kubernetes.resources.ingresses."${app.name}" = {
      metadata = {
        namespace = app.name;
        annotations = {
          "cert-manager.io/cluster-issuer" = "letsencrypt-prod";
          "traefik.ingress.kubernetes.io/router.entrypoints" = "websecure";
        };
      };
      spec = {
        ingressClassName = "traefik";
        tls = [{
          hosts = [ domain ];
          secretName = "${app.name}-tls";
        }];
        rules = [{
          host = domain;
          http.paths = [{
            path = "/";
            pathType = "Prefix";
            backend.service = {
              name = app.name;
              port.number = 80;
            };
          }];
        }];
      };
    };
  };
}
