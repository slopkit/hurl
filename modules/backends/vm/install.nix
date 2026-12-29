# The Debian package that runs the app on a VM, and the script that adds its apt
# repository and installs it.
#
# Fixed files (units, the update script) belong to the package. What depends on
# the VM (address, secrets, env files, Caddyfile) is written by
# `slopkit-install`, which runs again on every package upgrade.
{
  lib,
  placeholders,
  spec,
}:

let
  inherit (lib)
    escapeShellArg
    concatMapStrings
    optionalString
    ;

  names = lib.attrNames spec.components;
  containers = lib.filter (n: spec.components.${n}.cram == null) names;
  crams = lib.filter (n: spec.components.${n}.cram != null) names;

  unit = name: "slopkit-${name}";

  hasPostgres = spec.postgres != null;
  postgresImage = "docker.io/library/postgres:${toString spec.postgres.postgresVersion}";
  postgresUnitFile = "/usr/share/containers/systemd/${unit "postgres"}.container";
  # Containers that talk to each other need a network with names.
  sharedNetwork = lib.length containers > 1 || (hasPostgres && containers != [ ]);

  # Loopback port Caddy forwards to. A container's own port is free to clash
  # with another one's, so each gets a host port of its own.
  hostPort =
    name:
    let
      c = spec.components.${name};
    in
    if c.cram != null then c.port else 20080 + lib.lists.findFirstIndex (n: n == name) 0 containers;

  shellValue =
    value:
    let
      parts = placeholders.parts value;
    in
    if parts == [ ] then
      "''"
    else
      lib.concatStrings (
        map (
          p:
          if lib.isString p then
            escapeShellArg p
          else if p.variable == placeholders.hostVariable then
            "\"$host\""
          else
            "\"$secret_${p.variable}\""
        ) parts
      );

  # Podman reads an env file raw, systemd unquotes it.
  envFile =
    name:
    let
      c = spec.components.${name};
      writer = if c.cram == null then "env_raw" else "env_quoted";
    in
    ''
      {
      ${
        concatMapStrings (var: "  ${writer} ${var} ${shellValue c.env.${var}}\n") (lib.attrNames c.env)
      }  :
      } | private "$etc/env/${name}.env"
    '';

  # The app starts once Postgres answers, and keeps running when it restarts.
  after = "network-online.target${optionalString hasPostgres " ${unit "postgres"}.service"}";

  postgresUnit = ''
    [Unit]
    Description=${spec.title}: database
    Wants=network-online.target
    After=network-online.target

    [Container]
    ContainerName=${unit "postgres"}
    Image=${postgresImage}
    Network=${if sharedNetwork then "slopkit.network" else "podman"}
    ${
      optionalString (crams != [ ]) "PublishPort=127.0.0.1:5432:5432\n"
    }EnvironmentFile=/etc/slopkit/env/postgres.env
    Volume=${unit "postgres"}:/var/lib/postgresql
    PodmanArgs=--stop-timeout=60 --shm-size=256m${optionalString sharedNetwork " --network-alias=postgres"}

    [Service]
    # Over TCP: while a new database is made, Postgres answers on its socket only.
    ExecStartPost=/bin/sh -c 'until podman exec ${unit "postgres"} pg_isready -q -h 127.0.0.1; do sleep 1; done'
    Restart=always
    RestartSec=5
    TimeoutStartSec=900
    TimeoutStopSec=75

    [Install]
    WantedBy=multi-user.target
  '';

  # The database is the one thing here that a new version cannot just replace.
  setupPostgres = ''
    data=$(podman volume inspect -f '{{.Mountpoint}}' ${unit "postgres"} 2>/dev/null || :)
    if [ -n "$data" ] && [ -n "$(ls "$data")" ] && [ ! -d "$data/${toString spec.postgres.postgresVersion}" ]; then
      die "the database here is Postgres $(ls "$data" | tr '\n' ' ')and this setup wants ${toString spec.postgres.postgresVersion}: move its data first"
    fi
    generate ${placeholders.postgresPassword}
    {
      env_raw POSTGRES_USER ${spec.postgres.user}
      env_raw POSTGRES_DB ${spec.postgres.user}
      env_raw POSTGRES_PASSWORD "$secret_${placeholders.postgresPassword}"
    } | private "$etc/env/postgres.env"
  '';

  containerUnit =
    name:
    let
      c = spec.components.${name};
      grace = c.deploy.terminationGracePeriodSeconds;
      # Quadlet's StopTimeout= and NetworkAlias= need a newer Podman than
      # Ubuntu 24.04 has, and an unknown key drops the whole unit.
      args = [
        "--stop-timeout=${toString grace}"
      ]
      ++ lib.optional c.privileged "--privileged"
      ++ lib.optional sharedNetwork "--network-alias=${name}";
    in
    ''
      [Unit]
      Description=${spec.title}: ${name}
      Wants=${after}
      After=${after}

      [Container]
      ContainerName=${unit name}
      Image=${c.image}
      Network=${if sharedNetwork then "slopkit.network" else "podman"}
      PublishPort=127.0.0.1:${toString (hostPort name)}:${toString c.port}
      EnvironmentFile=/etc/slopkit/env/${name}.env
      ${optionalString c.storage.enable "Volume=${unit name}:${c.storage.path}\n"}PodmanArgs=${lib.concatStringsSep " " args}

      [Service]
      Restart=always
      RestartSec=5
      TimeoutStartSec=900
      TimeoutStopSec=${toString (grace + 15)}

      [Install]
      WantedBy=multi-user.target
    '';

  # A fixed user, not DynamicUser=: newer systemd mounts a dynamic user's state
  # noexec, and Cram unpacks the app into its home and runs it from there.
  cramUnit =
    name:
    let
      c = spec.components.${name};
      state = unit name;
      quote = arg: "\"${lib.replaceStrings [ "\\" "\"" "%" "$" ] [ "\\\\" "\\\"" "%%" "$$" ] arg}\"";
    in
    ''
      [Unit]
      Description=${spec.title}: ${name}
      Wants=${after}
      After=${after}

      [Service]
      ExecStart=/usr/local/bin/${name} ${lib.concatMapStringsSep " " quote c.cram.args}
      EnvironmentFile=/etc/slopkit/env/${name}.env
      User=${state}
      NoNewPrivileges=yes
      ProtectSystem=strict
      ProtectHome=yes
      PrivateTmp=yes
      StateDirectory=${state}${optionalString c.storage.enable " ${state}/data"}
      Environment=HOME=/var/lib/${state}
      WorkingDirectory=/var/lib/${state}
      ${optionalString c.storage.enable "BindPaths=/var/lib/${state}/data:${c.storage.path}\n"}Restart=always
      RestartSec=5
      TimeoutStartSec=300
      TimeoutStopSec=${toString c.deploy.terminationGracePeriodSeconds}

      [Install]
      WantedBy=multi-user.target
    '';

  healthUrl =
    name:
    let
      path = spec.components.${name}.healthPath;
    in
    if path == null then "" else "http://127.0.0.1:${toString (hostPort name)}${path}";

  updateScript = import ./update.nix {
    inherit lib unit healthUrl;
    inherit (spec) components;
    postgresImage = if hasPostgres then postgresImage else null;
  };

  installCram =
    name:
    let
      c = spec.components.${name};
      from = if c.cram.url != null then c.cram.url else "https://${c.cram.domain}/.well-known/cram";
    in
    ''
      if [ ! -x /usr/local/bin/${name} ]; then
        say "downloading ${name}"
        url=$(curl -fsSL --retry 5 ${escapeShellArg "${from}/channels/${c.cram.channel}"} | head -n 1 | tr -d '\r')
        case $url in https://*) ;; *) die "no ${name} release at ${from}" ;; esac
        curl -fsSL --retry 5 -o /usr/local/bin/${name}.new "$url"
        chmod 0755 /usr/local/bin/${name}.new
        mv /usr/local/bin/${name}.new /usr/local/bin/${name}
      fi
      id ${unit name} >/dev/null 2>&1 || useradd --system --home-dir /var/lib/${unit name} --shell /usr/sbin/nologin ${unit name}
    '';

  # Longest prefix first, as an Ingress matches them.
  routes = lib.sort (a: b: lib.stringLength a.prefix > lib.stringLength b.prefix) (
    lib.concatMap (name: map (prefix: { inherit name prefix; }) spec.components.${name}.prefix) names
  );

  route =
    i:
    { name, prefix }:
    let
      p = lib.removeSuffix "/" prefix;
      target = "reverse_proxy 127.0.0.1:${toString (hostPort name)}";
    in
    if p == "" then
      "  handle {\n    ${target}\n  }\n"
    else
      "  @route${toString i} path ${p} ${p}/*\n  handle @route${toString i} {\n    ${target}\n  }\n";

  health = lib.filter (n: spec.components.${n}.healthPath != null) names;

  generated = lib.filter (n: spec.secrets.${n}.from == "generate") (lib.attrNames spec.secrets);

  secretLine =
    name:
    let
      s = spec.secrets.${name};
    in
    if s.from == "generate" then
      "generate ${name}\n"
    else
      "ask ${name} ${escapeShellArg s.description} ${if s.optional then "optional" else "required"}\n";

  caddyUnit = ''
    [Unit]
    Description=HTTPS for ${spec.title}
    Wants=network-online.target
    After=network-online.target

    [Container]
    ContainerName=slopkit-caddy
    Image=docker.io/library/caddy:2
    Network=host
    Volume=/etc/slopkit/Caddyfile:/etc/caddy/Caddyfile:ro
    Volume=slopkit-caddy:/data

    [Service]
    Restart=always
    RestartSec=5
    TimeoutStartSec=900

    [Install]
    WantedBy=multi-user.target
  '';

  # Also part of the setup, so an upgrade can bring a new key or address.
  # `@@KEYRING@@` is filled by ci/vm-files.sh.
  addRepository = ''
    base64 -d >/usr/share/keyrings/slopkit.gpg <<'SLOPKIT_EOF'
    @@KEYRING@@
    SLOPKIT_EOF
    echo "deb [arch=amd64 signed-by=/usr/share/keyrings/slopkit.gpg] ${spec.baseUrl}/apt ./" >/etc/apt/sources.list.d/slopkit.list'';

  services = map (n: "${unit n}.service") (names ++ lib.optional hasPostgres "postgres") ++ [
    "slopkit-caddy.service"
  ];

  setup = ''
    #!/bin/sh
    # Sets up ${spec.title} on this VM. Generated by SlopKit Push from vm.nix.
    # Safe to run again: it keeps secrets and data, and restarts only what
    # changed. It also runs when the package is upgraded, so it must not use apt.
    #
    # Optional environment:
    #   SLOPKIT_HOST  a domain that points here (default: the public IPv4)
    #   SLOPKIT_TLS   "internal" for a self-signed certificate
    ${concatMapStrings (n: "#   ${n}  ${spec.secrets.${n}.description}\n") (lib.attrNames spec.secrets)}
    # shellcheck disable=SC2154 # save_secret sets every secret_NAME
    set -eu
    umask 022

    etc=/etc/slopkit

    say() { printf 'slopkit: %s\n' "$*"; }
    die() { printf 'slopkit: %s\n' "$*" >&2; exit 1; }

    # answer NAME FILE: the environment variable, else what an earlier run or
    # cloud-init saved in FILE.
    answer() {
      eval "value=\''${$1:-}"
      if [ -z "$value" ] && [ -s "$2" ]; then value=$(cat "$2"); fi
      case $value in *"$newline"*) die "$1 must be one line" ;; esac
      printf '%s' "$value"
    }
    newline='
    '

    # private FILE: stdin into a file only root can read.
    private() { (umask 077; cat >"$1"); }

    save_secret() {
      printf '%s' "$2" | private "$etc/secrets/$1"
      eval "secret_$1=\$2"
    }

    generate() {
      value=$(answer "$1" "$etc/secrets/$1")
      [ -n "$value" ] || value=$(od -An -v -tx1 -N32 /dev/urandom | tr -d ' \n')
      save_secret "$1" "$value"
    }

    ask() {
      value=$(answer "$1" "$etc/secrets/$1")
      if [ -z "$value" ] && (: </dev/tty) 2>/dev/null; then
        printf '%s (%s): ' "$2" "$3" >/dev/tty
        stty -echo </dev/tty; read -r value </dev/tty || :; stty echo </dev/tty; echo >/dev/tty
      fi
      [ -n "$value" ] || [ "$3" = optional ] || die "set $1: $2"
      save_secret "$1" "$value"
    }

    env_raw() { printf '%s=%s\n' "$1" "$2"; }
    env_quoted() { printf '%s="%s"\n' "$1" "$(printf '%s' "$2" | sed 's/[\\"$`]/\\&/g')"; }

    is_ipv4() { printf '%s\n' "$1" | grep -Eqx '([0-9]{1,3}\.){3}[0-9]{1,3}'; }

    [ "$(id -u)" = 0 ] || die "run this as root"
    # A restart in the middle of slopkit-update would look like a bad release.
    exec 9>/run/slopkit-update.lock
    flock 9

    ${addRepository}

    install -d -m 0700 "$etc" "$etc/secrets" "$etc/env"
    printf '%s\n' ${spec.name} >"$etc/app"

    # Only a chosen address is saved, so a rerun follows a changed public IP.
    host=$(answer SLOPKIT_HOST "$etc/host")
    printf '%s' "$host" >"$etc/host"
    if [ -z "$host" ]; then
      host=$(curl -4 -fsS --retry 3 --max-time 10 https://checkip.amazonaws.com || curl -4 -fsS --retry 3 --max-time 10 https://api.ipify.org || :)
      is_ipv4 "$host" || die "cannot find the public IPv4: set SLOPKIT_HOST"
    fi
    printf '%s\n' "$host" | grep -Eqx '[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?' || die "SLOPKIT_HOST must be a domain or an IPv4 address"

    tls=$(answer SLOPKIT_TLS "$etc/tls")
    [ -z "$tls" ] || [ "$tls" = internal ] || die "SLOPKIT_TLS must be empty or internal"
    printf '%s' "$tls" >"$etc/tls"

    ${concatMapStrings secretLine (lib.attrNames spec.secrets)}
    ${optionalString hasPostgres setupPostgres}${concatMapStrings envFile names}
    # Let's Encrypt gives a bare IPv4 only certificates of its short-lived
    # profile, and clients that connect to an IP send no server name.
    {
      if is_ipv4 "$host"; then
        printf '{\n  default_sni %s\n}\n' "$host"
        [ -n "$tls" ] || tls=shortlived
      fi
      printf 'https://%s {\n' "$host"
      case $tls in
        internal) printf '  tls internal\n' ;;
        shortlived) printf '  tls {\n    issuer acme {\n      profile shortlived\n    }\n  }\n' ;;
      esac
      cat <<'SLOPKIT_EOF'
    ${lib.removeSuffix "\n" (lib.concatStrings (lib.imap0 route routes))}
    }
    SLOPKIT_EOF
    } >"$etc/Caddyfile"

    if command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
      ufw allow 80/tcp >/dev/null
      ufw allow 443/tcp >/dev/null
    fi

    # Newer images are slopkit-update's job: it goes back from a broken one.
    pull() {
      podman image exists "$1" && return
      say "pulling $1"
      for wait in 5 15 30 0; do
        podman pull -q "$1" >/dev/null && return
        sleep "$wait"
      done
      die "cannot pull $1"
    }
    pull docker.io/library/caddy:2
    ${optionalString hasPostgres "pull ${postgresImage}\n"}${
      concatMapStrings (n: "pull ${escapeShellArg spec.components.${n}.image}\n") containers
    }
    ${concatMapStrings installCram crams}
    ${optionalString (spec.setup != "") ''
      say "preparing the host"
      ${spec.setup}''}
    systemctl daemon-reload
    ${optionalString spec.autoUpdate ''
      # Security fixes for the VM itself. Cloud images turn these on already.
      [ -e /etc/apt/apt.conf.d/20auto-upgrades ] || printf '%s\n' \
        'APT::Periodic::Update-Package-Lists "1";' 'APT::Periodic::Unattended-Upgrade "1";' \
        >/etc/apt/apt.conf.d/20auto-upgrades
      systemctl enable -q --now slopkit-update.timer
    ''}${concatMapStrings (n: "systemctl enable -q ${unit n}.service\n") crams}
    # start UNIT FILE...: restart it when it is down or a file it reads changed.
    start() {
      service=$1
      shift
      now=$(cat "$@" | sha256sum)
      if [ "$now" != "$(cat "$etc/applied/$service" 2>/dev/null)" ] || ! systemctl is-active -q "$service"; then
        say "starting $service"
        systemctl restart "$service"
        printf '%s\n' "$now" >"$etc/applied/$service"
      fi
    }
    install -d "$etc/applied"
    ${optionalString hasPostgres "start ${unit "postgres"}.service ${postgresUnitFile} \"$etc/env/postgres.env\"\n"}${
      concatMapStrings (n: "start ${unit n}.service ${unitFile n} \"$etc/env/${n}.env\"\n") names
    }start slopkit-caddy.service /usr/share/containers/systemd/slopkit-caddy.container "$etc/Caddyfile"

    # healthy NAME URL
    healthy() {
      tries=0
      until curl -fsS -o /dev/null --max-time 5 "$2" 2>/dev/null; do
        tries=$((tries + 1))
        [ "$tries" -lt 100 ] || die "$1 does not answer; see: journalctl -u slopkit-$1"
        sleep 3
      done
    }
    ${concatMapStrings (n: "healthy ${n} ${healthUrl n}\n") health}
    {
      printf '\n%s: https://%s\n' ${escapeShellArg spec.title} "$host"
      ${
        concatMapStrings (
          n:
          "printf '%s: sudo cat %s\\n' ${
            escapeShellArg spec.secrets.${n}.description
          } /etc/slopkit/secrets/${n}\n  "
        ) generated
      }sed "s/@HOST@/$host/g" <<'SLOPKIT_EOF'
    ${spec.nextSteps}
    SLOPKIT_EOF
    } >"$etc/motd"
    rm -f "$etc/setup-problem"
    cat "$etc/motd"
  '';

  unitFile =
    name:
    if spec.components.${name}.cram == null then
      "/usr/share/containers/systemd/${unit name}.container"
    else
      "/usr/lib/systemd/system/${unit name}.service";

  # `@@VERSION@@` is filled by ci/vm-files.sh.
  package = {
    "DEBIAN/control" = ''
      Package: slopkit-${spec.name}
      Version: @@VERSION@@
      Architecture: amd64
      Maintainer: SlopKit <https://slopkit.dev>
      Section: admin
      Priority: optional
      Provides: slopkit-app
      Conflicts: slopkit-app
      Depends: ${
        lib.concatStringsSep ", " (
          [
            "podman (>= 4.4)"
            "curl"
            "ca-certificates"
          ]
          ++ lib.optional spec.autoUpdate "unattended-upgrades"
          ++ spec.packages
        )
      }
      Description: ${spec.title}
       Runs ${spec.title} on this machine behind HTTPS and keeps it up to date.
       Set it up with: sudo slopkit-install
    '';

    # A failed setup must not leave dpkg half-configured: that would block the
    # security updates of the whole VM.
    "DEBIAN/postinst" = ''
      #!/bin/sh
      set -e
      [ "$1" = configure ] || exit 0
      systemctl daemon-reload || :
      if [ ! -s /etc/slopkit/app ]; then
        echo "slopkit: now run: sudo slopkit-install"
      # In its own session, without the terminal unattended-upgrades gives dpkg:
      # it would wait there for an answer.
      elif ! setsid --wait slopkit-install </dev/null; then
        echo "The newest setup did not finish. Run: sudo slopkit-install" >/etc/slopkit/setup-problem
      fi
    '';

    "DEBIAN/prerm" = ''
      #!/bin/sh
      set -e
      [ "$1" = remove ] || exit 0
      ${optionalString spec.autoUpdate "systemctl disable -q --now slopkit-update.timer || :\n"}${
        concatMapStrings (n: "systemctl disable -q ${unit n}.service || :\n") crams
      }systemctl stop ${toString services} || :
    '';

    # Data and secrets stay, even on purge: nothing else has a copy of them.
    "DEBIAN/postrm" = ''
      #!/bin/sh
      set -e
      systemctl daemon-reload || :
      [ "$1" != purge ] || echo "slopkit: kept /etc/slopkit and the data; delete them by hand"
    '';

    "usr/sbin/slopkit-install" = setup;

    "etc/update-motd.d/99-slopkit" = ''
      #!/bin/sh
      cd /etc/slopkit 2>/dev/null || exit 0
      [ ! -s motd ] || cat motd
      [ ! -s setup-problem ] || cat setup-problem
      [ ! -s last-update ] || echo "Last update check: $(cat last-update)"
      [ ! -s update-problems ] || sed 's/^/Update problem: /' update-problems
      [ ! -e /run/reboot-required ] || echo "Security fixes are waiting for a restart: sudo reboot"
    '';

    "usr/share/containers/systemd/slopkit-caddy.container" = caddyUnit;
  }
  // lib.optionalAttrs hasPostgres { ${lib.removePrefix "/" postgresUnitFile} = postgresUnit; }
  // lib.optionalAttrs sharedNetwork {
    "usr/share/containers/systemd/slopkit.network" = ''
      [Network]
      NetworkName=slopkit
    '';
  }
  // lib.listToAttrs (
    map (n: {
      name = lib.removePrefix "/" (unitFile n);
      value = if spec.components.${n}.cram == null then containerUnit n else cramUnit n;
    }) names
  )
  // lib.optionalAttrs spec.autoUpdate {
    "usr/sbin/slopkit-update" = updateScript;

    # New versions of this package install like security fixes do.
    "etc/apt/apt.conf.d/52slopkit" = ''
      Unattended-Upgrade::Origins-Pattern:: "origin=SlopKit";
    '';

    "usr/lib/systemd/system/slopkit-update.service" = ''
      [Unit]
      Description=Update ${spec.title}
      Wants=network-online.target
      After=network-online.target

      [Service]
      Type=oneshot
      ExecStart=/usr/sbin/slopkit-update
    '';

    "usr/lib/systemd/system/slopkit-update.timer" = ''
      [Unit]
      Description=Update ${spec.title} daily

      [Timer]
      OnCalendar=daily
      RandomizedDelaySec=1h
      Persistent=true

      [Install]
      WantedBy=timers.target
    '';
  };

  bootstrap = ''
    #!/bin/sh
    # Installs ${spec.title} on this VM from its signed apt repository.
    # Generated by SlopKit Push from vm.nix. Needs root on x86_64 Ubuntu 24.04+
    # or Debian 13+. Safe to run again. For the settings it takes, see
    # /usr/sbin/slopkit-install, which it runs at the end.
    set -eu
    umask 022

    die() { printf 'slopkit: %s\n' "$*" >&2; exit 1; }

    [ "$(id -u)" = 0 ] || die "run this as root"
    [ "$(uname -m)" = x86_64 ] || die "only x86_64 VMs are supported"
    if ! [ -d /run/systemd/system ] || ! command -v apt-get >/dev/null; then
      die "needs Ubuntu 24.04+ or Debian 13+"
    fi
    if [ -s /etc/slopkit/app ] && [ "$(cat /etc/slopkit/app)" != ${spec.name} ]; then
      die "$(cat /etc/slopkit/app) is already installed; use one VM per app"
    fi

    echo "slopkit: installing packages"
    export DEBIAN_FRONTEND=noninteractive
    ${addRepository}
    apt-get -o DPkg::Lock::Timeout=300 update -qq
    apt-get -o DPkg::Lock::Timeout=300 install -y -qq slopkit-${spec.name} >/dev/null
    exec slopkit-install
  '';
in
{
  inherit package bootstrap;
}
