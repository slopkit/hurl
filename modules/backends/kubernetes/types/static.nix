{ lib, config, ... }:

let
  inherit (lib) mkIf;
in {
  config = mkIf (config.app.type == "static") (
    let
      app = config.app;
      defaultDomain = if app.domain != null then app.domain else "${app.name}.${app.rootDomain}";
      localDev = lib.hasInfix "nip.io" defaultDomain;

      authMiddlewares =
        if !app.sso.enable then [ ]
        else if lib.hasSuffix ".wito.dev" defaultDomain || lib.hasSuffix ".slopkit.dev" defaultDomain
          || defaultDomain == "wito.dev" || defaultDomain == "slopkit.dev"
        then [ "authelia-authelia-proto@kubernetescrd" "sso-bridge-authz@kubernetescrd" ]
        else [ "authelia-authelia@kubernetescrd" ];

      garageBackend = {
        name = "garage";
        port.number = 3902;
      };

      ingressAnnotations = extra:
        (lib.optionalAttrs localDev {
          "traefik.ingress.kubernetes.io/router.entrypoints" = "web";
        })
        // (lib.optionalAttrs (!localDev) {
          "cert-manager.io/cluster-issuer" = "default";
        })
        // extra;
    in {
      kubernetes.customTypes = {
        s3bucket = {
          attrName = "s3buckets";
          group = "s3.techtailors.net";
          version = "v1";
          kind = "S3Bucket";
        };
        middleware = {
          attrName = "middlewares";
          group = "traefik.io";
          version = "v1alpha1";
          kind = "Middleware";
        };
      };

      kubernetes.resources.s3buckets.${app.name} = {
        metadata.namespace = app.name;
        spec = {
          instance = "garage";
          bucket = defaultDomain;
          secretName = "${app.name}-s3";
          deletionProtected = !app.preview;
          website = true;
        };
      };

      kubernetes.resources.middlewares = mkIf (app.extraDomains != [ ]) {
        "${app.name}-redirect-primary" = {
          metadata.namespace = "garage";
          spec.redirectRegex = {
            regex = "^https?://[^/]+(.*)";
            replacement = if localDev then "http://${defaultDomain}$1" else "https://${defaultDomain}$1";
            permanent = true;
          };
        };
      };

      kubernetes.resources.ingresses = {
        ${app.name} = {
          metadata = {
            namespace = "garage";
            annotations = ingressAnnotations (
              lib.optionalAttrs (authMiddlewares != [ ]) {
                "traefik.ingress.kubernetes.io/router.middlewares" =
                  lib.concatStringsSep "," authMiddlewares;
              }
            );
          };
          spec = {
            ingressClassName = "traefik";
            tls = lib.optionals (!localDev) [{
              hosts = [ defaultDomain ];
              secretName = "${app.name}-tls";
            }];
            rules = [{
              host = defaultDomain;
              http.paths = [{
                path = "/";
                pathType = "Prefix";
                backend.service = garageBackend;
              }];
            }];
          };
        };
      } // lib.optionalAttrs (app.extraDomains != [ ]) {
        "${app.name}-aliases" = {
          metadata = {
            namespace = "garage";
            annotations = ingressAnnotations {
              # kubernetescrd middleware references are <namespace>-<name>.
              "traefik.ingress.kubernetes.io/router.middlewares" =
                "garage-${app.name}-redirect-primary@kubernetescrd";
            };
          };
          spec = {
            ingressClassName = "traefik";
            tls = lib.optionals (!localDev) [{
              hosts = app.extraDomains;
              secretName = "${app.name}-aliases-tls";
            }];
            rules = map (host: {
              inherit host;
              http.paths = [{
                path = "/";
                pathType = "Prefix";
                backend.service = garageBackend;
              }];
            }) app.extraDomains;
          };
        };
      };
    }
  );
}
