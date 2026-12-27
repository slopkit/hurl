let
  lib = import <nixpkgs/lib>;
in
{
  app = lib.mkForce {
    name = "rogue";
    type = "static";
  };
}
