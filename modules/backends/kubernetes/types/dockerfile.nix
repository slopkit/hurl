{ lib, config, ... }:

let
  app = config.app;
  inherit (lib) mkIf optional;
  hasComponents = app.components != { };

  pullSecrets = lib.optional (app.pullSecret != null) {
    name = app.pullSecret;
  };

  envFromFor = { shared ? true, componentName ? null, componentEnv ? { } }:
    (lib.optional (shared && app.env != { }) {
      secretRef.name = "${app.name}-env";
    }) ++ (lib.optional (componentEnv != { }) {
      secretRef.name = "${app.name}-${componentName}-env";
    });

  probesFor = { healthPath, port }:
    lib.optionalAttrs (healthPath != null) {
      livenessProbe = {
        httpGet = { path = healthPath; inherit port; };
        initialDelaySeconds = 10;
        periodSeconds = 30;
      };
      readinessProbe = {
        httpGet = { path = healthPath; inherit port; };
        initialDelaySeconds = 5;
        periodSeconds = 10;
      };
    };

  mkDeployment = {
    name,
    image,
    port,
    envFrom,
    cpu,
    memory,
    replicas,
    storageEnable,
    storagePath,
    storageClaim,
    healthPath,
  }: {
    metadata.namespace = app.name;
    spec = {
      inherit replicas;
      selector.matchLabels.app = name;
      template = {
        metadata.labels.app = name;
        spec = {
          imagePullSecrets = pullSecrets;
          containers.${name} = {
            inherit image;
            imagePullPolicy = "IfNotPresent";
            ports = [{ containerPort = port; protocol = "TCP"; }];
            inherit envFrom;
            resources = {
              requests = { inherit cpu memory; };
              limits = { inherit cpu memory; };
            };
            volumeMounts = optional storageEnable {
              name = "data";
              mountPath = storagePath;
            };
          } // probesFor { inherit healthPath port; };
          volumes = optional storageEnable {
            name = "data";
            persistentVolumeClaim.claimName = storageClaim;
          };
        };
      };
    };
  };

  defaultImage = if app.build.image != "" then app.build.image else "${app.registry}/${app.name}:latest";

  componentImage = name: component:
    if component.image != "" then component.image
    else "${app.registry}/${app.name}/${name}:latest";
in {
  config = mkIf (app.type == "dockerfile") (
    if hasComponents then {
      kubernetes.resources.deployments = lib.mapAttrs (name: component:
        mkDeployment {
          inherit name;
          image = componentImage name component;
          port = component.port;
          envFrom = envFromFor {
            componentName = name;
            componentEnv = component.env;
          };
          cpu = if component.resources.cpu != null then component.resources.cpu else app.resources.cpu;
          memory = if component.resources.memory != null then component.resources.memory else app.resources.memory;
          replicas = if component.replicas != null then component.replicas else app.replicas;
          storageEnable = component.storage.enable;
          storagePath = component.storage.path;
          storageClaim = "${name}-data";
          healthPath = component.healthPath;
        }
      ) app.components;

      kubernetes.resources.persistentVolumeClaims = lib.mapAttrs' (name: component: {
        name = "${name}-data";
        value = mkIf component.storage.enable {
          metadata.namespace = app.name;
          spec = {
            accessModes = [ "ReadWriteOnce" ];
            resources.requests.storage = component.storage.size;
          };
        };
      }) app.components;
    } else {
      kubernetes.resources.deployments.${app.name} = mkDeployment {
        name = app.name;
        image = defaultImage;
        port = 80;
        envFrom = envFromFor { };
        cpu = app.resources.cpu;
        memory = app.resources.memory;
        replicas = app.replicas;
        storageEnable = app.storage.enable;
        storagePath = app.storage.path;
        storageClaim = "${app.name}-data";
        healthPath = null;
      };

      kubernetes.resources.persistentVolumeClaims."${app.name}-data" = mkIf app.storage.enable {
        metadata.namespace = app.name;
        spec = {
          accessModes = [ "ReadWriteOnce" ];
          resources.requests.storage = app.storage.size;
        };
      };
    }
  );
}
