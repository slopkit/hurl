{ lib, config, ... }:

let
  app = config.app;
  inherit (lib) mkIf;
  domain = if app.domain != null then app.domain else "${app.name}.${app.rootDomain}";
  localDev = lib.hasInfix "nip.io" domain;
in {
  config = mkIf (app ? name) {
    kubernetes.resources.ingresses.${app.name} = {
      metadata = {
        namespace = app.name;
        annotations = {
          "traefik.ingress.kubernetes.io/router.entrypoints" =
            if localDev then "web" else "websecure";
        } // lib.optionalAttrs (!localDev) {
          "cert-manager.io/cluster-issuer" = "letsencrypt-prod";
        };
      };
      spec = {
        ingressClassName = "traefik";
        tls = lib.optionals (!localDev) [{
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
