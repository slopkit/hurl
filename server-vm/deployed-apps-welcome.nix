{ config, pkgs, lib, ... }:

let
  cfg = config.deployer.welcome;
  updateScript = pkgs.writeShellScript "deployer-update-apps-welcome" ''
    set -euo pipefail

    export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
    issue=/run/issue
    test_mode="${lib.boolToString cfg.testMode}"
    host_http_port="${toString cfg.hostHttpPort}"

    hosts="$(${pkgs.kubectl}/bin/kubectl get ingress -A -o json 2>/dev/null \
      | ${pkgs.jq}/bin/jq -r '[.items[] | .spec.rules[]? | select(.host != null) | .host] | unique | .[]' \
      || true)"

    {
      printf '\n'
      echo "Web Agency k3s (${config.networking.hostName})"
      echo ""
      echo "Deployed apps:"
      if [ -z "$hosts" ]; then
        echo "  (none yet - waiting for deploy)"
        if [ "$test_mode" = "true" ]; then
          echo "  e.g. http://<app>.127.0.0.1.nip.io:''${host_http_port}/"
        fi
      else
        while IFS= read -r host; do
          [ -n "$host" ] || continue
          if [ "$test_mode" = "true" ]; then
            echo "  http://''${host}/"
            echo "  from host: http://''${host}:''${host_http_port}/"
          else
            echo "  https://''${host}/"
          fi
        done <<< "$hosts"
      fi
      echo ""
      echo "Log in as deploy (SSH key auth)"
      printf '\n'
    } > "$issue"
  '';
in {
  options.deployer.welcome = {
    enable = lib.mkEnableOption "dynamic deployed app links on the console login banner (/run/issue)";

    testMode = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Use nip.io HTTP URLs with the forwarded host port";
    };

    hostHttpPort = lib.mkOption {
      type = lib.types.port;
      default = 18080;
      description = "Host HTTP port forwarded to the VM (test mode only)";
    };
  };

  config = lib.mkIf cfg.enable {
    # agetty reads /etc/issue then /run/issue; keep the static file empty so only
    # the dynamic banner from deployer-apps-welcome is shown on the console.
    environment.etc."issue".text = lib.mkForce "";

    environment.systemPackages = [ pkgs.jq ];

    services.openssh.settings.PrintMotd = lib.mkDefault false;

    systemd.services.deployer-apps-welcome = {
      description = "Refresh /run/issue with deployed app URLs";
      wantedBy = [ "multi-user.target" ];
      after = [ "k3s.service" "network-online.target" ];
      wants = [ "network-online.target" ];
      path = with pkgs; [ kubectl jq coreutils bash ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.mkForce "${updateScript}";
      };
    };
  };
}
