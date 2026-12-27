let
  lib = import <nixpkgs/lib>;
in
{
  app = {
    name = lib.mkForce "kube-system";
    type = "static";
  };
}
