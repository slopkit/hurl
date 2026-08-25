{ pkgs, src }:

pkgs.buildGoModule {
  pname = "s3-operator";
  version = "git";
  inherit src;
  vendorHash = "sha256-HwdCZLkGsEAZCqAiWCfcXRdGoUgt/QQ5R+7eyg76lhE=";
  subPackages = [ "cmd" ];
  postInstall = ''
    mv $out/bin/cmd $out/bin/s3-operator
  '';
  meta.mainProgram = "s3-operator";
}
