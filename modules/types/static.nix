{ lib, config, ... }:

let
  app = config.app;
  inherit (lib) mkIf;
  envFrom = lib.optional (app.env != { }) {
    secretRef.name = "${app.name}-env";
  };
  staticImage = "docker.io/library/nginx:1.27.4-alpine";
in {
  config = mkIf (app.type == "static") {
    kubernetes.resources.deployments.${app.name} = {
      metadata.namespace = app.name;
      spec = {
        replicas = app.replicas;
        selector.matchLabels.app = app.name;
        template = {
          metadata.labels.app = app.name;
          spec = {
            containers.${app.name} = {
              image = staticImage;
              imagePullPolicy = "IfNotPresent";
              ports = [{ containerPort = 80; protocol = "TCP"; }];
              inherit envFrom;
              volumeMounts = [{
                name = "content";
                mountPath = "/usr/share/nginx/html";
                readOnly = true;
              }];
              resources = {
                requests = {
                  cpu = app.resources.cpu;
                  memory = app.resources.memory;
                };
                limits = {
                  cpu = app.resources.cpu;
                  memory = app.resources.memory;
                };
              };
            };
            volumes = [{
              name = "content";
              configMap.name = "${app.name}-content";
            }];
          };
        };
      };
    };

    kubernetes.resources.configMaps."${app.name}-content" = {
      metadata.namespace = app.name;
      data = app.staticFiles or {
        "index.html" = "<html><body><h1>${app.name}</h1><p>Static site</p></body></html>";
      };
    };
  };
}
