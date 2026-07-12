{ lib, config, ... }:

let
  app = config.app;
  inherit (lib) mkIf;
  domain = if app.domain != null then app.domain else "${app.name}.${app.rootDomain}";
  hosts = lib.unique ([ domain ] ++ (app.extraDomains or [ ]));
  localDev = lib.hasInfix "nip.io" domain;
  httpPaths = [{
    path = "/";
    pathType = "Prefix";
    backend.service = {
      name = app.name;
      port.number = 80;
    };
  }];
in {
  config = mkIf (app ? name) {
    kubernetes.resources.ingresses.${app.name} = {
      metadata = {
        namespace = app.name;
        annotations = lib.optionalAttrs localDev {
          "traefik.ingress.kubernetes.io/router.entrypoints" = "web";
        } // lib.optionalAttrs (!localDev) {
          "cert-manager.io/cluster-issuer" = "default";
        };
      };
      spec = {
        ingressClassName = "traefik";
        tls = lib.optionals (!localDev) [{
          hosts = hosts;
          secretName = "${app.name}-tls";
        }];
        rules = map (host: {
          inherit host;
          http.paths = httpPaths;
        }) hosts;
      };
    };
  };
}
