# deploy.nix helpers: normalize plain attrset or `{ variables, ... }:` function.
{ lib ? (import <nixpkgs/lib>) }:

let
  importDeploy = deployNix:
    if lib.isPath deployNix || lib.isString deployNix then import deployNix else deployNix;

  deployPath = deployNix:
    if lib.isPath deployNix then deployNix
    else if lib.isString deployNix && lib.hasPrefix "/" deployNix then
      /. + (lib.removePrefix "/" deployNix)
    else
      throw "listVariableRefs requires an absolute deploy.nix path";

  asFunction = deployNix:
    let imported = importDeploy deployNix;
    in if lib.isFunction imported then imported else (_: imported);

  evalDeploy = deployNix: args:
    (asFunction deployNix) args;

  removeLineComments = text:
    lib.concatStringsSep "\n" (
      map (line: builtins.elemAt (lib.splitString "#" line) 0) (lib.splitString "\n" text)
    );

  extractVariableReferences = text:
    let
      parts = lib.tail (lib.splitString "variables." (removeLineComments text));
      takeIdent = s:
        let m = builtins.match "([A-Za-z_][A-Za-z0-9_]*)(.*)" s;
        in if m == null then [ ] else [ (builtins.elemAt m 0) ];
    in
      lib.unique (lib.concatLists (map takeIdent parts));

  listVariableRefs = deployNix:
    extractVariableReferences (builtins.readFile (deployPath deployNix));

  callDeploy = deployNix:
    evalDeploy deployNix {
      variables = lib.listToAttrs (
        map (name: {
          inherit name;
          value = builtins.getEnv name;
        }) (listVariableRefs deployNix)
      );
    };

  listDeployApp = deployNix:
    let
      evaluated = (callDeploy deployNix).app;
      componentEnv = lib.foldl' (acc: component: acc // (component.env or { })) { }
        (lib.attrValues (evaluated.components or { }));
    in {
      name = evaluated.name or "";
      type = evaluated.type or "dockerfile";
      env = (evaluated.env or { }) // componentEnv;
      components = evaluated.components or { };
      dockerfile = (evaluated.build or { }).dockerfile or "Dockerfile";
      staticPaths = evaluated.staticPaths or [ ];
      staticRoot = evaluated.staticRoot or "";
      staticUpload = evaluated.staticUpload or true;
      corsEnable = (evaluated.cors or { }).enable or false;
      buildCommand = (evaluated.build or { }).command or "";
      buildPackages = (evaluated.build or { }).packages or [ "bun" ];
    };
in {
  inherit listVariableRefs callDeploy listDeployApp;
}
