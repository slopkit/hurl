{ ... }: {
  imports = [
    ./dockerfile.nix
    ./static.nix
    ./static-nginx.nix
  ];
}
