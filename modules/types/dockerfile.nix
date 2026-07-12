{ lib, config, ... }:

let
  app = config.app;
  inherit (lib) mkIf optional;
  envFrom = lib.optional (app.env != { }) {
    secretRef.name = "${app.name}-env";
  };
  image = if app.build.image != "" then app.build.image else "${app.registry}/${app.name}:latest";
in {
  config = mkIf (app.type == "dockerfile") {
    kubernetes.resources.deployments.${app.name} = {
      metadata.namespace = app.name;
      spec = {
        replicas = app.replicas;
        selector.matchLabels.app = app.name;
        template = {
          metadata.labels.app = app.name;
          spec = {
            containers.${app.name} = {
              inherit image;
              imagePullPolicy = "IfNotPresent";
              ports = [{ containerPort = 80; protocol = "TCP"; }];
              inherit envFrom;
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
              volumeMounts = optional app.storage.enable {
                name = "data";
                mountPath = app.storage.path;
              };
            };
            volumes = optional app.storage.enable {
              name = "data";
              persistentVolumeClaim.claimName = "${app.name}-data";
            };
          };
        };
      };
    };

    kubernetes.resources.persistentVolumeClaims."${app.name}-data" = mkIf app.storage.enable {
      metadata.namespace = app.name;
      spec = {
        accessModes = [ "ReadWriteOnce" ];
        resources.requests.storage = app.storage.size;
      };
    };
  };
}
