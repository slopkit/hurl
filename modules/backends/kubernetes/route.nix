{ lib, config, ... }:

let
  inherit (lib) mkIf;
in {
  config = mkIf (config.app ? name && config.app.type != "static") (
    let
      app = config.app;

      effectiveComponents =
        if app.components != { } then app.components
        else {
          ${app.name} = {
            port = 80;
            domain = app.domain;
            extraDomains = app.extraDomains;
            prefix = [ "/" ];
            localOnly = false;
          };
        };

      defaultDomain = if app.domain != null then app.domain else "${app.name}.${app.rootDomain}";

      authMiddlewaresFor = host:
        if !app.sso.enable then [ ]
        else if lib.hasSuffix ".wito.dev" host || lib.hasSuffix ".slopkit.dev" host
          || host == "wito.dev" || host == "slopkit.dev"
        then [ "authelia-authelia-proto@kubernetescrd" "sso-bridge-authz@kubernetescrd" ]
        else [ "authelia-authelia@kubernetescrd" ];

      localOnlyMiddleware = [ "traefik-lan-only@kubernetescrd" ];

      middlewareAnnotation = { hosts, localOnly }:
        let
          host = builtins.head hosts;
          mw =
            (lib.optionals localOnly localOnlyMiddleware)
            ++ (lib.optionals (!localOnly) (authMiddlewaresFor host));
        in lib.optionalAttrs (mw != [ ]) {
          "traefik.ingress.kubernetes.io/router.middlewares" = lib.concatStringsSep "," mw;
        };

      localDev = host: lib.hasInfix "nip.io" host;

      # Previews do not request their own certificate: Let's Encrypt allows 50
      # new certificates per registered domain per week, and one per preview
      # branch used that up. Traefik serves its default certificate (a
      # *.<rootDomain> wildcard in the default TLSStore) on websecure instead.
      ownCert = host: !(localDev host) && !app.preview;

      ingressAnnotations = { hosts, localOnly }:
        let host = builtins.head hosts;
        in (lib.optionalAttrs (localDev host) {
          "traefik.ingress.kubernetes.io/router.entrypoints" = "web";
        }) // (lib.optionalAttrs (ownCert host) {
          "cert-manager.io/cluster-issuer" = "default";
        }) // middlewareAnnotation { inherit hosts localOnly; };

      sortPaths = paths:
        lib.sort (a: b: lib.stringLength a.path > lib.stringLength b.path) paths;

      componentRoutes = lib.mapAttrsToList (name: component: {
        inherit name;
        domain = if component.domain != null then component.domain else defaultDomain;
        extraDomains = component.extraDomains;
        prefix = component.prefix;
        port = component.port;
        localOnly = component.localOnly;
      }) effectiveComponents;

      groupedRoutes = lib.foldl' (acc: route:
        let
          key = route.domain;
          existing = acc.${key} or {
            hosts = [ ];
            paths = [ ];
            localOnly = false;
          };
        in acc // {
          ${key} = {
            hosts = lib.unique (existing.hosts ++ [ route.domain ] ++ route.extraDomains);
            paths = existing.paths ++ map (path: {
              inherit path;
              pathType = "Prefix";
              backend.service = {
                name = route.name;
                port.number = route.port;
              };
            }) route.prefix;
            localOnly = existing.localOnly || route.localOnly;
          };
        }
      ) { } componentRoutes;

      mkIngress = name: { hosts, paths, localOnly }: {
        metadata = {
          namespace = app.name;
          annotations = ingressAnnotations { inherit hosts localOnly; };
        };
        spec = {
          ingressClassName = "traefik";
          tls = lib.optionals (ownCert (builtins.head hosts)) [{
            inherit hosts;
            secretName = "${name}-tls";
          }];
          rules = map (host: {
            inherit host;
            http.paths = sortPaths paths;
          }) hosts;
        };
      };
    in {
      kubernetes.resources.ingresses = lib.mapAttrs mkIngress groupedRoutes;
    }
  );
}
