# What the node itself does to pods of personal apps (provisioner/personal-app.sh).
# Nothing of it exists while `newApps.personal` is off, and nothing of it is about
# another pod.
#
# Their NetworkPolicy has gaps that a policy cannot close. k3s writes its rules a
# moment after a pod runs, takes them away when somebody force-deletes the pod,
# while its processes may go on, and lets a connection live that began in between.
# It writes none for IPv6, and every pod has a link-local address of that.
#
# So the node knows the network interface of each such pod before the pod's first
# process runs, and holds what comes from there to a short version of the policy:
# IPv4 only, to the internet, to pods of the same app and to the cluster's DNS.
# The policy says the same and more, and this is there when the policy is not.
#
# It knows them through a container runtime of their own: the cluster lets these
# pods run with the RuntimeClass `push-personal` only, and the node has that as
# `runc` with a question before it. When anything here is missing, these pods do
# not start. Other pods use the same runtime as ever.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.push.provision.newApps.personal;
  enable = config.push.provision.enable && cfg.enable;

  # A bit that nobody here uses: kube-proxy has 0xc000, k3s's network policies
  # 0x30000, Tailscale 0xff0000, NetBird 0x1bd00.
  ours = "0x01000000";
  table = "push_personal";
  known = "/run/push-personal";

  # As in emit_personal_limits. The node's own addresses need no entry: what is
  # for the node never gets through.
  closed = [
    "0.0.0.0/8"
    "10.0.0.0/8"
    "100.64.0.0/10"
    "127.0.0.0/8"
    "169.254.0.0/16"
    "172.16.0.0/12"
    "192.168.0.0/16"
    "224.0.0.0/3"
  ]
  ++ cfg.closed;

  # `add` and `flush chain`, so that a new version keeps the pods it knows.
  rules = pkgs.writeText "push-personal.nft" ''
    add table bridge ${table}
    add set bridge ${table} pods { type ifname; }
    add chain bridge ${table} first { type filter hook prerouting priority -350; policy accept; }
    add chain bridge ${table} pod
    flush chain bridge ${table} first
    flush chain bridge ${table} pod
    add rule bridge ${table} first iifname @pods jump pod
    add rule bridge ${table} pod ether type arp accept
    add rule bridge ${table} pod ether type ip meta mark set meta mark or ${ours} accept
    add rule bridge ${table} pod drop

    add table inet ${table}
    add set inet ${table} own { type ipv4_addr . ipv4_addr; }
    add set inet ${table} closed { type ipv4_addr; flags interval; auto-merge; }
    flush set inet ${table} closed
    add element inet ${table} closed { ${lib.concatStringsSep ", " closed} }
    add chain inet ${table} away { type filter hook postrouting priority mangle; policy accept; }
    add chain inet ${table} node { type filter hook input priority 10; policy accept; }
    flush chain inet ${table} away
    flush chain inet ${table} node
    add rule inet ${table} away meta mark and ${ours} == 0 accept
    add rule inet ${table} away ct state established,related accept
    add rule inet ${table} away ip daddr != @closed accept
    add rule inet ${table} away ip saddr . ip daddr @own accept
    add rule inet ${table} away ct original ip daddr ${cfg.dns} meta l4proto { tcp, udp } th dport 53 accept
    add rule inet ${table} away drop
    add rule inet ${table} node meta mark and ${ours} == 0 accept
    add rule inet ${table} node ct state established,related accept
    add rule inet ${table} node drop
  '';

  # Each pod has a file with the name of its interface on the node, which says
  # "<address> <namespace>". `tell` writes what they say into the rules, all at
  # once, and forgets the pods that are gone.
  tell = ''
    alone() {
      exec 9>/run/push-personal.lock
      flock 9
    }
    tell() {
      local file names="" pairs="" address space other_address other_space
      for file in ${known}/*; do
        if [ -e "$file" ] && [ ! -e "/sys/class/net/''${file##*/}" ]; then rm -f "$file"; fi
      done
      for file in ${known}/*; do
        [ -e "$file" ] || continue
        names+="\"''${file##*/}\", "
        read -r address space <"$file"
        while read -r other_address other_space; do
          if [ "$space" = "$other_space" ]; then pairs+="$address . $other_address, "; fi
        done < <(cat ${known}/*)
      done
      nft -f - <<EOT
    flush set bridge ${table} pods
    flush set inet ${table} own
    ''${names:+add element bridge ${table} pods { $names \}}
    ''${pairs:+add element inet ${table} own { $pairs \}}
    EOT
    }
  '';

  # What containerd calls in place of runc. Whoever names a bundle makes a
  # container: the first one of a pod, which holds its network, comes before all
  # that the pod's owner can choose.
  runtime = pkgs.writeShellApplication {
    name = "push-personal-runc";
    runtimeInputs = with pkgs; [
      coreutils
      iproute2
      jq
      nftables
      util-linux
    ];
    text = ''
      ${tell}
      refuse() {
        echo "push-personal: $*" >&2
        exit 1
      }

      bundle="" before=""
      for given in "$@"; do
        case "$given" in
          --bundle=*) bundle="''${given#*=}" ;;
          *) if [ "$before" = --bundle ] || [ "$before" = -b ]; then bundle="$given"; fi ;;
        esac
        before="$given"
      done

      if [ -n "$bundle" ]; then
        alone
        network="$(jq -r '.linux.namespaces[] | select(.type == "network") | .path // empty' "$bundle/config.json")"
        [ -n "$network" ] || refuse "this pod has no network of its own"
        found="$(nsenter --net="$network" ip -json address show | jq -r '
          .[] | select(.link_index and .link_type == "ether")
          | "\(.link_index) \([.addr_info[] | select(.family == "inet")][0].local // "")"')"
        [ -n "$found" ] || refuse "no network interface in $network"
        space="$(jq -r '.annotations["io.kubernetes.cri.sandbox-namespace"] // empty' "$bundle/config.json")"
        [ -n "$space" ] || refuse "a pod without a namespace"
        while read -r index address; do
          interface="$(ip -json link show | jq -r --argjson i "$index" '.[] | select(.ifindex == $i) | .ifname')"
          if [ -z "$interface" ] || [ -z "$address" ]; then refuse "nobody knows interface $index"; fi
          printf '%s %s\n' "$address" "$space" >"${known}/$interface"
        done <<<"$found"
        tell || refuse "the node's rules are not there: systemctl status push-personal"
        exec 9>&-
      fi
      # k3s has its own, and containerd has that in its PATH.
      exec runc "$@"
    '';
  };

  # k3s's own file, and this behind it.
  template = pkgs.writeText "config-v3.toml.tmpl" ''
    {{ template "base" . }}

    [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.'push-personal']
      runtime_type = "io.containerd.runc.v2"

    [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.'push-personal'.options]
      BinaryName = "/etc/push-personal/runc"
      SystemdCgroup = {{ .SystemdCgroup }}
  '';
  templateAt = "${cfg.k3sDataDir}/agent/etc/containerd/config-v3.toml.tmpl";

  load = pkgs.writeShellApplication {
    name = "push-personal-load";
    runtimeInputs = with pkgs; [
      coreutils
      nftables
      util-linux
    ];
    text = ''
      ${tell}
      mkdir -p ${known}
      alone
      nft -f ${rules}
      tell
      if [ -e ${templateAt} ] && [ ! -L ${templateAt} ]; then
        echo "${templateAt} is somebody else's. Personal apps do not start without the runtime in ${template}" >&2
        exit 1
      fi
      mkdir -p "$(dirname ${templateAt})"
      ln -sfn ${template} ${templateAt}
    '';
  };
  unload = pkgs.writeShellApplication {
    name = "push-personal-unload";
    runtimeInputs = with pkgs; [
      coreutils
      nftables
    ];
    text = ''
      if [ -L ${templateAt} ]; then rm -f ${templateAt}; fi
      nft delete table bridge ${table} || true
      nft delete table inet ${table} || true
    '';
  };
in
{
  config = lib.mkIf enable {
    # An address that stays, so a new version needs no restart of k3s.
    environment.etc."push-personal/runc".source = lib.getExe runtime;

    # Not `requiredBy`: k3s and everybody else's pods start without it.
    systemd.services.push-personal = {
      description = "What the node does to pods of personal apps";
      wantedBy = [
        "multi-user.target"
        "k3s.service"
      ];
      before = [ "k3s.service" ];
      reloadIfChanged = true;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.getExe load;
        ExecReload = lib.getExe load;
        ExecStop = lib.getExe unload;
      };
    };
    # It reads the runtimes once, at start. Pods go on meanwhile.
    systemd.services.k3s.restartTriggers = [ template ];
  };
}
