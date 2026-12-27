{ lib, config, ... }:

let
  inherit (lib) mkIf;
in {
  config = mkIf (config.app.type == "static") (
    let
      app = config.app;
      defaultDomain = if app.domain != null then app.domain else "${app.name}.${app.rootDomain}";
      localDev = lib.hasInfix "nip.io" defaultDomain;
      # Previews use Traefik's default (wildcard) certificate; see route.nix.
      ownCert = !localDev && !app.preview;

      authMiddlewares =
        if !app.sso.enable then [ ]
        else if lib.hasSuffix ".wito.dev" defaultDomain || lib.hasSuffix ".slopkit.dev" defaultDomain
          || defaultDomain == "wito.dev" || defaultDomain == "slopkit.dev"
        then [ "authelia-authelia-proto@kubernetescrd" "sso-bridge-authz@kubernetescrd" ]
        else [ "authelia-authelia@kubernetescrd" ];

      # CORS headers on the primary host's ingress (app.cors). The Middleware
      # lives next to the Ingress in the garage namespace; kubernetescrd
      # references are <namespace>-<name>. It runs before SSO so a preflight,
      # which carries no cookies, is answered instead of sent to the login.
      corsMiddlewares = lib.optional app.cors.enable "garage-${app.name}-cors@kubernetescrd";
      # The bucket serves files as they are, so Traefik compresses them.
      compressMiddleware = "garage-${app.name}-compress@kubernetescrd";
      routerMiddlewares = corsMiddlewares ++ authMiddlewares ++ [ compressMiddleware ];

      garageBackend = {
        name = "garage";
        port.number = 3902;
      };

      ingressAnnotations = extra:
        (lib.optionalAttrs localDev {
          "traefik.ingress.kubernetes.io/router.entrypoints" = "web";
        })
        // (lib.optionalAttrs ownCert {
          "cert-manager.io/cluster-issuer" = "default";
        })
        // extra;
    in {
      kubernetes.customTypes = {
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

      kubernetes.resources.middlewares = lib.mkMerge [
        {
          "${app.name}-compress" = {
            metadata.namespace = "garage";
            # Text only: a listed type is never one that browsers ask for in
            # ranges, as they do for video.
            spec.compress.includedContentTypes = [
              "text/html"
              "text/css"
              "text/plain"
              "text/markdown"
              "text/javascript"
              "text/xml"
              "application/javascript"
              "application/json"
              "application/manifest+json"
              "application/xml"
              "image/svg+xml"
            ];
          };
        }
        (mkIf app.cors.enable {
          "${app.name}-cors" = {
            metadata.namespace = "garage";
            spec.headers = {
              accessControlAllowOriginList = app.cors.allowOrigins;
              accessControlAllowMethods = app.cors.allowMethods;
              accessControlMaxAge = app.cors.maxAge;
              # Caches must not serve one origin's answer to another.
              addVaryHeader = true;
            } // lib.optionalAttrs (app.cors.allowHeaders != [ ]) {
              accessControlAllowHeaders = app.cors.allowHeaders;
            };
          };
        })
        (mkIf (app.extraDomains != [ ]) {
          "${app.name}-redirect-primary" = {
            metadata.namespace = "garage";
            spec.redirectRegex = {
              regex = "^https?://[^/]+(.*)";
              replacement = if localDev then "http://${defaultDomain}$1" else "https://${defaultDomain}$1";
              permanent = true;
            };
          };
        })
      ];

      kubernetes.resources.ingresses = {
        ${app.name} = {
          metadata = {
            namespace = "garage";
            annotations = ingressAnnotations {
              "traefik.ingress.kubernetes.io/router.middlewares" =
                lib.concatStringsSep "," routerMiddlewares;
            };
          };
          spec = {
            ingressClassName = "traefik";
            tls = lib.optionals ownCert [{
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
            tls = lib.optionals ownCert [{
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
