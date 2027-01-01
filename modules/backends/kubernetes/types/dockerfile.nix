{ lib, config, ... }:

let
  inherit (lib) mkIf optional optionalAttrs filterAttrs;

  orElse = default: v: if v != null then v else default;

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
        })
        # Backing-service credentials go to every component. Written by
        # db-operator / s3-operator, so a pod waits in CreateContainerConfigError
        # until the operator has reconciled the Database / S3Bucket.
        ++ (lib.optional app.postgres.enable {
          secretRef.name = "${app.name}-db-creds";
        }) ++ (lib.optional app.objectStorage.enable {
          secretRef.name = "${app.name}-objects";
        });

      # A 1s budget (the API default when the field is omitted) reads a busy
      # event loop as a dead one, and a liveness kill is a SIGKILL with no
      # drain. Keep the window wide enough for a loaded process to answer and
      # require six consecutive misses, so only a wedged process recreates.
      probesFor = { healthPath, port, readiness }:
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
            initialDelaySeconds = readiness.initialDelaySeconds;
            periodSeconds = readiness.periodSeconds;
            timeoutSeconds = 5;
            failureThreshold = 6;
          };
        };

      # A preview that gets its files while it runs (ci/lib/preview-files.sh).
      filesFor = component: if app.preview then component.previewFiles or null else null;
      withFiles = lib.filterAttrs (_: component: filesFor component != null) effectiveComponents;
      inPod = {
        "hold.sh" = builtins.readFile ../in-pod/hold.sh;
        "take.sh" = builtins.readFile ../in-pod/take.sh;
      };

      mkDeployment = {
        name,
        files,
        image,
        port,
        extraPorts,
        strategy,
        terminationGracePeriodSeconds,
        envFrom,
        cpu,
        memory,
        replicas,
        storageEnable,
        storagePath,
        storageClaim,
        healthPath,
        readiness,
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
            metadata = { labels.app = name; } // optionalAttrs (files != null) {
              # Pods do not see a ConfigMap change, and these scripts run from the start.
              annotations."push.slopkit.dev/in-pod" = builtins.hashString "sha256" (builtins.toJSON inPod);
            };
            spec = {
              inherit terminationGracePeriodSeconds;
              imagePullSecrets = pullSecrets;
              containers.${name} = {
                inherit image imagePullPolicy;
                ports = [{ containerPort = port; protocol = "TCP"; }]
                  ++ map (p: { containerPort = p; protocol = "TCP"; })
                    (lib.filter (p: p != port) extraPorts);
                inherit envFrom;
                securityContext = lib.optionalAttrs privileged {
                  privileged = true;
                } // optionalAttrs (files != null && files.user or null != null) {
                  runAsUser = files.user;
                };
                volumeMounts = optional storageEnable {
                  name = "data";
                  mountPath = storagePath;
                } ++ lib.optionals (files != null) [
                  { name = "push"; mountPath = "/push"; }
                  { name = "push-files"; mountPath = "/push-files"; }
                ];
              } // optionalAttrs (files != null) {
                command = [ "sh" "/push/hold.sh" files.run ];
              } // containerResources cpu memory
              // probesFor { inherit healthPath port readiness; }
              // optionalAttrs (files != null && healthPath != null) {
                # Somebody waits for it with each push.
                readinessProbe = {
                  httpGet = { path = healthPath; inherit port; };
                  periodSeconds = 3;
                  timeoutSeconds = 5;
                  failureThreshold = 6;
                };
              };
              volumes = optional storageEnable {
                name = "data";
                persistentVolumeClaim.claimName = storageClaim;
              } ++ lib.optionals (files != null) [
                { name = "push"; configMap.name = "push-files"; }
                { name = "push-files"; emptyDir = { }; }
              ];
            } // lib.optionalAttrs (serviceAccountName != null) {
              inherit serviceAccountName;
            };
          };
        };
      };

      componentImage = name: component:
        if component.image != "" then component.image
        else "${app.registry}/${app.name}/${name}:latest";

      replicasFor = component:
        if component.replicas != null then component.replicas else app.replicas;

      # Single-replica storage apps share an RWO volume: a rolling update
      # schedules a second pod that cannot mount it, so the new pod stays
      # Pending, the old pod is never terminated, and the rollout times out with
      # `1 old replicas are pending termination`. Derive `recreate` for that
      # shape unless the app asked for a strategy explicitly.
      strategyFor = component:
        let explicit = component.deploy.strategy or null;
        in if explicit != null then explicit
        else if component.storage.enable && replicasFor component <= 1 then "recreate"
        else "rolling";

    in {
      kubernetes.resources.deployments = lib.mapAttrs (name: component:
        mkDeployment {
          inherit name;
          files = filesFor component;
          image = if filesFor component != null then component.previewFiles.image else componentImage name component;
          port = component.port;
          extraPorts = component.extraPorts or [ ];
          strategy = strategyFor component;
          terminationGracePeriodSeconds =
            component.deploy.terminationGracePeriodSeconds or 30;
          envFrom = envFromFor {
            componentName = name;
            componentEnv = component.env;
          };
          cpu = if component.resources.cpu != null then component.resources.cpu else app.resources.cpu;
          memory = if component.resources.memory != null then component.resources.memory else app.resources.memory;
          replicas = replicasFor component;
          storageEnable = component.storage.enable;
          storagePath = component.storage.path;
          storageClaim = "${name}-data";
          healthPath = component.healthPath;
          readiness = {
            initialDelaySeconds = orElse 5 (component.readiness.initialDelaySeconds or null);
            periodSeconds = orElse 10 (component.readiness.periodSeconds or null);
          };
          privileged = component.privileged;
          imagePullPolicy = component.imagePullPolicy or "IfNotPresent";
          serviceAccountName =
            if component.serviceAccountName or null != null
            then component.serviceAccountName
            else app.serviceAccountName;
        }
      ) effectiveComponents;

      kubernetes.resources.configMaps = mkIf (withFiles != { }) {
        push-files = {
          metadata.namespace = app.name;
          data = inPod;
        };
      };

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
