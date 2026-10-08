{ lib, config, ... }:

let
  inherit (lib) mkIf optionalAttrs filterAttrs;
  staticImage = "docker.io/library/nginx:1.27.4-alpine";
  staticNginxConf = builtins.readFile ../../../../ci/nginx-static.conf;

  containerResources = cpu: memory:
    optionalAttrs (cpu != null || memory != null) {
      resources = {
        requests = filterAttrs (_: v: v != null) { inherit cpu memory; };
        limits = filterAttrs (_: v: v != null) { inherit cpu memory; };
      };
    };
in {
  config = mkIf (config.app.type == "static-nginx") (
    let
      app = config.app;
      envFrom = lib.optional (app.env != { }) {
        secretRef.name = "${app.name}-env";
      };
      contentPvc = "${app.name}-content-${app.contentRevision}";
      pullSecrets = lib.optional (app.pullSecret != null) {
        name = app.pullSecret;
      };
    in {
      kubernetes.resources.deployments.${app.name} = {
        metadata.namespace = app.name;
        spec = {
          replicas = app.replicas;
          selector.matchLabels.app = app.name;
          template = {
            metadata.labels.app = app.name;
            spec = {
              imagePullSecrets = pullSecrets;
              containers.${app.name} = {
                image = staticImage;
                imagePullPolicy = "IfNotPresent";
                ports = [{ containerPort = 80; protocol = "TCP"; }];
                inherit envFrom;
                volumeMounts = [
                  {
                    name = "content";
                    mountPath = "/usr/share/nginx/html";
                    readOnly = true;
                  }
                  {
                    name = "nginx-config";
                    mountPath = "/etc/nginx/conf.d/default.conf";
                    subPath = "default.conf";
                    readOnly = true;
                  }
                ];
              } // containerResources app.resources.cpu app.resources.memory;
              volumes = [
                {
                  name = "content";
                  persistentVolumeClaim.claimName = contentPvc;
                }
                {
                  name = "nginx-config";
                  configMap.name = "${app.name}-nginx";
                }
              ];
            } // lib.optionalAttrs (app.serviceAccountName != null) {
              inherit (app) serviceAccountName;
            };
          };
        };
      };

      kubernetes.resources.persistentVolumeClaims.${contentPvc} = {
        metadata = {
          namespace = app.name;
          labels = {
            "push.slopkit.dev/content" = "true";
            "push.slopkit.dev/revision" = app.contentRevision;
            "app.kubernetes.io/name" = app.name;
          };
        };
        spec = {
          accessModes = [ "ReadWriteOnce" ];
          resources.requests.storage = app.staticContent.size;
          storageClassName = app.storage.class;
        };
      };

      kubernetes.resources.configMaps."${app.name}-nginx" = {
        metadata.namespace = app.name;
        data = {
          "default.conf" = staticNginxConf;
        };
      };
    }
  );
}
