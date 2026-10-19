{ lib, config, ... }:

let
  inherit (lib) mkIf optional optionalAttrs filterAttrs;

  containerResources = cpu: memory:
    optionalAttrs (cpu != null || memory != null) {
      resources = {
        requests = filterAttrs (_: v: v != null) { inherit cpu memory; };
        limits = filterAttrs (_: v: v != null) { inherit cpu memory; };
      };
    };
in {
  config = mkIf (config.app.type == "dockerfile") (
    let
      app = config.app;

      effectiveComponents =
        if app.components != { } then app.components
        else {
          ${app.name} = {
            port = 80;
            extraPorts = [ ];
            # Single-replica storage apps share an RWO volume; a rolling update
            # can run two writers at once (local-path mounts per node). Recreate
            # stops the old pod first.
            deploy.strategy = if app.storage.enable && app.replicas <= 1 then "recreate" else "rolling";
            domain = app.domain;
            extraDomains = app.extraDomains;
            prefix = [ "/" ];
            localOnly = false;
            env = { };
            storage = app.storage;
            resources = {
              cpu = null;
              memory = null;
            };
            replicas = null;
            image = if app.build.image != "" then app.build.image else "${app.registry}/${app.name}:latest";
            imagePullPolicy = "IfNotPresent";
            dockerfile = app.build.dockerfile;
            healthPath = null;
            privileged = false;
            serviceAccountName = app.serviceAccountName;
          };
        };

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
            timeoutSeconds = 10;
            failureThreshold = 6;
          };
          readinessProbe = {
            httpGet = { path = healthPath; inherit port; };
            initialDelaySeconds = 5;
            periodSeconds = 10;
            timeoutSeconds = 5;
            failureThreshold = 6;
          };
        };

      mkDeployment = {
        name,
        image,
        port,
        extraPorts,
        strategy,
        envFrom,
        cpu,
        memory,
        replicas,
        storageEnable,
        storagePath,
        storageClaim,
        healthPath,
        privileged,
        imagePullPolicy,
        serviceAccountName,
      }: {
        metadata.namespace = app.name;
        spec = {
          inherit replicas;
          strategy = if strategy == "recreate" then { type = "Recreate"; } else {
            type = "RollingUpdate";
            rollingUpdate = { maxSurge = "25%"; maxUnavailable = "25%"; };
          };
          selector.matchLabels.app = name;
          template = {
            metadata.labels.app = name;
            spec = {
              imagePullSecrets = pullSecrets;
              containers.${name} = {
                inherit image imagePullPolicy;
                ports = [{ containerPort = port; protocol = "TCP"; }]
                  ++ map (p: { containerPort = p; protocol = "TCP"; })
                    (lib.filter (p: p != port) extraPorts);
                inherit envFrom;
                securityContext = lib.optionalAttrs privileged {
                  privileged = true;
                };
                volumeMounts = optional storageEnable {
                  name = "data";
                  mountPath = storagePath;
                };
              } // containerResources cpu memory
              // probesFor { inherit healthPath port; };
              volumes = optional storageEnable {
                name = "data";
                persistentVolumeClaim.claimName = storageClaim;
              };
            } // lib.optionalAttrs (serviceAccountName != null) {
              inherit serviceAccountName;
            };
          };
        };
      };

      componentImage = name: component:
        if component.image != "" then component.image
        else "${app.registry}/${app.name}/${name}:latest";

    in {
      kubernetes.resources.deployments = lib.mapAttrs (name: component:
        mkDeployment {
          inherit name;
          image = componentImage name component;
          port = component.port;
          extraPorts = component.extraPorts or [ ];
          strategy = component.deploy.strategy or "rolling";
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
          privileged = component.privileged;
          imagePullPolicy = component.imagePullPolicy or "IfNotPresent";
          serviceAccountName =
            if component.serviceAccountName or null != null
            then component.serviceAccountName
            else app.serviceAccountName;
        }
      ) effectiveComponents;

      kubernetes.resources.persistentVolumeClaims = lib.mapAttrs' (name: component: {
        name = "${name}-data";
        value = mkIf component.storage.enable {
          metadata.namespace = app.name;
          spec = {
            accessModes = [ "ReadWriteOnce" ];
            resources.requests.storage = component.storage.size;
            storageClassName = component.storage.class;
          };
        };
      }) effectiveComponents;
    }
  );
}
