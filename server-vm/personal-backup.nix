# Backups of what personal apps store: a timer of the node, and nothing in their
# namespaces. provisioner/personal-backup.py says how and why. Nothing of it exists
# while `newApps.personal` is off.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  personal = config.push.provision.newApps.personal;
  cfg = personal.backup;
  enable = config.push.provision.enable && personal.enable && cfg.enable;

  snapshots = "${personal.k3sDataDir}/push-personal-backup";
  settings = pkgs.writeText "push-personal-backup.json" (
    builtins.toJSON {
      inherit (cfg)
        to
        region
        keyFile
        secretFile
        passwordFile
        volumes
        days
        ;
      inherit snapshots;
      kubeconfig = config.push.provision.adminKubeconfig;
      state = "/var/lib/push-personal-backup";
      limits = { inherit (cfg) megabytes files minutes; };
    }
  );
  cli = pkgs.writeShellApplication {
    name = "push-personal-backup";
    runtimeInputs = with pkgs; [
      btrfs-progs
      coreutils
      kubectl
      python3
      rclone
      restic
      util-linux
    ];
    text = ''
      export PUSH_PERSONAL_BACKUP=${settings} SSL_CERT_FILE=${config.security.pki.caBundle}
      exec python3 -I ${./provisioner/personal-backup.py} "$@"
    '';
  };
  # No snapshot holds on to deleted files for longer than the backup runs. Whoever
  # has the lock still reads it.
  after = pkgs.writeShellScript "push-personal-backup-after" ''
    if [ -e ${snapshots}/now ]; then
      ${pkgs.util-linux}/bin/flock --nonblock --conflict-exit-code 0 ${snapshots}/lock \
        ${pkgs.btrfs-progs}/bin/btrfs subvolume delete ${snapshots}/now
    fi
  '';
in
{
  options.push.provision.newApps.personal.backup = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Backups of what these apps store, made by the node every night. They need
        btrfs below `volumes`, because only a read-only snapshot is safe to read.
        Without them, tell people so.
      '';
    };

    to = lib.mkOption {
      type = lib.types.strMatching "s3:https?://[A-Za-z0-9.:-]+/[a-z0-9][a-z0-9.-]+(/[A-Za-z0-9._-]+)*";
      example = "s3:https://s3.example.com/personal-apps";
      description = "A bucket that holds nothing else. Each app has a restic repository of its own in it.";
    };

    region = lib.mkOption {
      type = lib.types.str;
      default = "us-east-1";
      description = "The region of the bucket.";
    };

    keyFile = lib.mkOption {
      type = lib.types.str;
      description = "File with the id of an access key that reaches this bucket only. For root alone, as the next two.";
    };

    secretFile = lib.mkOption {
      type = lib.types.str;
      description = "File with the secret of that key.";
    };

    passwordFile = lib.mkOption {
      type = lib.types.str;
      description = ''
        File with the main password, 32 characters or more, from which the one of
        each app is made. Keep a copy elsewhere: **without it nobody can read the
        backups**, and with another one every backup fails.
      '';
    };

    volumes = lib.mkOption {
      type = lib.types.str;
      default = "${personal.k3sDataDir}/storage";
      defaultText = lib.literalExpression ''"''${k3sDataDir}/storage"'';
      description = "Where k3s's local storage has the volumes.";
    };

    onCalendar = lib.mkOption {
      type = lib.types.str;
      default = "*-*-* 21:00:00 UTC";
      description = "When, as systemd.time(7) has it.";
    };

    megabytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10000;
      description = ''
        An app that stores more gets no backup, which is reported. In the store it
        has three times as much, and its oldest backups go earlier when that is full.
      '';
    };

    files = lib.mkOption {
      type = lib.types.ints.positive;
      default = 500000;
      description = "The same for the number of its files and directories.";
    };

    minutes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      description = "How long the backup of one app may take, and half of that for removing old ones.";
    };

    days = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "How long the backups of a deleted app stay.";
    };
  };

  config = lib.mkIf enable {
    environment.systemPackages = [ cli ];

    systemd.tmpfiles.rules = [ "d ${snapshots} 0700 root root -" ];

    systemd.timers.push-personal-backup = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.onCalendar;
        Persistent = true;
      };
    };

    systemd.services.push-personal-backup = {
      description = "Backups of what personal apps store";
      after = [
        "k3s.service"
        "network-online.target"
        "push-personal-backup-after.service"
      ];
      wants = [ "network-online.target" ];
      unitConfig.RequiresMountsFor = [ cfg.volumes ];
      # A rebuild does not start it, and does not stop it halfway.
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe cli} run";
        # When it was killed.
        ExecStopPost = after;
        StateDirectory = "push-personal-backup";
        StateDirectoryMode = "0700";
        TimeoutStartSec = "${toString ((personal.most + 1) * cfg.minutes * 2)}min";

        # Behind everything that somebody waits for.
        Nice = 19;
        CPUQuota = "100%";
        CPUWeight = 10;
        IOSchedulingClass = "idle";
        IOWeight = 10;
        MemoryMax = "2G";
        MemorySwapMax = 0;
        TasksMax = 200;
        # restic is the large one, and the next app's turn comes.
        OOMPolicy = "continue";

        # It reads files of strangers as root.
        CapabilityBoundingSet = [
          "CAP_DAC_READ_SEARCH"
          "CAP_SETPCAP"
          "CAP_SYS_ADMIN" # snapshots
        ];
        NoNewPrivileges = true;
        PrivateDevices = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ReadWritePaths = [ snapshots ];
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        LockPersonality = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
        UMask = "0077";
      };
    };

    # When the machine went off halfway. tmpfiles cannot delete a read-only snapshot.
    systemd.services.push-personal-backup-after = {
      description = "Takes away what a backup of personal apps left behind";
      wantedBy = [ "multi-user.target" ];
      unitConfig.RequiresMountsFor = [ snapshots ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = after;
      };
    };
  };
}
