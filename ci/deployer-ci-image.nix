# Lightweight GitLab CI deploy job container image (podman + kubectl + nix).
{ pkgs }:
let
  inherit (pkgs) lib;

  packages = with pkgs; [
    bash
    coreutils
    git
    nix
    openssh
    kubectl
    podman
    cacert
    iana-etc
  ];

  profile = pkgs.buildEnv {
    name = "deployer-ci-profile";
    paths = packages;
    pathsToLink = [ "/bin" "/share" "/lib" ];
  };

  etc = pkgs.runCommand "deployer-ci-etc" { } ''
    mkdir -p $out/etc/containers $out/etc/nix
    cp ${./containers/policy.json} $out/etc/containers/policy.json
    cat > $out/etc/containers/registries.conf <<'EOF'
    unqualified-search-registries = ["docker.io"]
    EOF
    cat > $out/etc/passwd <<'EOF'
    root:x:0:0:root:/root:/bin/bash
    nobody:x:65534:65534:Nobody:/var/empty:/sbin/nologin
    EOF
    cat > $out/etc/group <<'EOF'
    root:x:0:
    nobody:x:65534:
    EOF
    cat > $out/etc/nix/nix.conf <<'EOF'
    experimental-features = nix-command flakes
    sandbox = false
    EOF
  '';

in
pkgs.dockerTools.buildLayeredImage {
  name = "deployer-ci";
  tag = "latest";
  contents = [ profile etc ];
  config = {
    Env = [
      "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
      "CONTAINER_RUNTIME=podman"
      "CONTAINERS_REGISTRIES_CONF=/etc/containers/registries.conf"
      "PATH=${profile}/bin"
    ];
    Cmd = [ "${pkgs.bash}/bin/bash" ];
    WorkingDir = "/builds";
  };
}
