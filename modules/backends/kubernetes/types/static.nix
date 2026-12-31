{ lib, config, ... }:

let
  inherit (lib) mkIf;
in
{
  config = mkIf (config.app.type == "static") (
    let
      app = config.app;
      defaultDomain = if app.domain != null then app.domain else "${app.name}.${app.rootDomain}";
      localDev = lib.hasInfix "nip.io" defaultDomain;
      # Previews use Traefik's default (wildcard) certificate; see route.nix.
      ownCert = !localDev && !app.preview;

      authMiddlewares =
        if !app.sso.enable then
          [ ]
        else if
          lib.hasSuffix ".wito.dev" defaultDomain
          || lib.hasSuffix ".slopkit.dev" defaultDomain
          || defaultDomain == "wito.dev"
          || defaultDomain == "slopkit.dev"
        then
          [
            "authelia-authelia-proto@kubernetescrd"
            "sso-bridge-authz@kubernetescrd"
          ]
        else
          [ "authelia-authelia@kubernetescrd" ];

      # The route lives in the app's namespace so the deploy credential only
      # writes where it has a RoleBinding. This ExternalName Service points at
      # the Garage website service in the shared garage namespace; Traefik must
      # run with providers.kubernetesIngress.allowExternalNameServices=true.
      #
      # CORS headers on the primary host's ingress (app.cors). The Middleware
      # lives next to the Ingress in the app namespace; kubernetescrd references
      # are <namespace>-<name>. It runs before SSO so a preflight, which carries
      # no cookies, is answered instead of sent to the login.
      corsMiddlewares = lib.optional app.cors.enable "${app.name}-cors@kubernetescrd";
      # The bucket serves files as they are, so Traefik compresses them.
      compressMiddleware = "${app.name}-compress@kubernetescrd";
      routerMiddlewares = corsMiddlewares ++ authMiddlewares ++ [ compressMiddleware ];

      garageBackend = {
        name = "garage";
        port.number = 3902;
      };

      ingressAnnotations =
        extra:
        (lib.optionalAttrs localDev {
          "traefik.ingress.kubernetes.io/router.entrypoints" = "web";
        })
        // (lib.optionalAttrs ownCert {
          "cert-manager.io/cluster-issuer" = "default";
        })
        // extra;
    in
    {
      kubernetes.customTypes.middleware = {
        attrName = "middlewares";
        group = "traefik.io";
        version = "v1alpha1";
        kind = "Middleware";
      };

      kubernetes.resources.s3buckets.${app.name} = {
        metadata.namespace = app.name;
        spec = {
          instance = "garage";
          bucket = defaultDomain;
          secretName = "${app.name}-s3";
          deletionProtected = !app.preview;
          website = true;
          # `owner` lets the deploy name the site's /404.html as the error page.
          permissions = {
            read = true;
            write = true;
            owner = true;
          };
        };
      };

      kubernetes.resources.services.garage = {
        metadata.namespace = app.name;
        spec = {
          type = "ExternalName";
          externalName = "garage.garage.svc.cluster.local";
          ports = [
            {
              name = "web";
              port = 3902;
              protocol = "TCP";
            }
          ];
        };
      };

      kubernetes.resources.middlewares = lib.mkMerge [
        {
          "compress" = {
            metadata.namespace = app.name;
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
          "cors" = {
            metadata.namespace = app.name;
            spec.headers = {
              accessControlAllowOriginList = app.cors.allowOrigins;
              accessControlAllowMethods = app.cors.allowMethods;
              accessControlMaxAge = app.cors.maxAge;
              # Caches must not serve one origin's answer to another.
              addVaryHeader = true;
            }
            // lib.optionalAttrs (app.cors.allowHeaders != [ ]) {
              accessControlAllowHeaders = app.cors.allowHeaders;
            };
          };
        })
        (mkIf (app.extraDomains != [ ]) {
          "redirect-primary" = {
            metadata.namespace = app.name;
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
            namespace = app.name;
            annotations = ingressAnnotations {
              "traefik.ingress.kubernetes.io/router.middlewares" = lib.concatStringsSep "," routerMiddlewares;
            };
          };
          spec = {
            ingressClassName = "traefik";
            tls = lib.optionals ownCert [
              {
                hosts = [ defaultDomain ];
                secretName = "${app.name}-tls";
              }
            ];
            rules = [
              {
                host = defaultDomain;
                http.paths = [
                  {
                    path = "/";
                    pathType = "Prefix";
                    backend.service = garageBackend;
                  }
                ];
              }
            ];
          };
        };
      }
      // lib.optionalAttrs (app.extraDomains != [ ]) {
        "${app.name}-aliases" = {
          metadata = {
            namespace = app.name;
            annotations = ingressAnnotations {
              # kubernetescrd middleware references are <namespace>-<name>.
              "traefik.ingress.kubernetes.io/router.middlewares" = "${app.name}-redirect-primary@kubernetescrd";
            };
          };
          spec = {
            ingressClassName = "traefik";
            tls = lib.optionals ownCert [
              {
                hosts = app.extraDomains;
                secretName = "${app.name}-aliases-tls";
              }
            ];
            rules = map (host: {
              inherit host;
              http.paths = [
                {
                  path = "/";
                  pathType = "Prefix";
                  backend.service = garageBackend;
                }
              ];
            }) app.extraDomains;
          };
        };
      };
    }
  );
}
