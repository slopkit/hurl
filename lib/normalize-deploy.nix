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

  deployLabel = deployNix:
    if lib.isPath deployNix then toString deployNix
    else if lib.isString deployNix then deployNix
    else "<inline deploy.nix>";

  asFunction = deployNix:
    let imported = importDeploy deployNix;
    in if lib.isFunction imported then imported else (_: imported);

  evalDeploy = deployNix: args:
    (asFunction deployNix) args;

  reservedNamespaces = [ "default" "garage" "kube-node-lease" "kube-public" "kube-system" ];

  isMergeWrapped = value: lib.isAttrs value && value ? _type;

  describeMergeWrapper = value:
    "merge-wrapped value (_type = \"${toString value._type}\")";

  describeExtraKeys = keys:
    let
      quoted = lib.concatStringsSep ", " (map (key: "'${key}'") keys);
      singular = builtins.length keys == 1;
    in
    "top-level ${if singular then "attribute" else "attributes"} ${quoted} ${if singular then "is" else "are"} not allowed; only 'app' may be set";

  validateAppName = deployNix: app:
    let
      label = deployLabel deployNix;
    in
    if !(app ? name) then
      throw "deploy.nix ${label}: app.name is required"
    else
      let name = app.name;
      in
      if isMergeWrapped name then
        throw "deploy.nix ${label}: app.name must be a plain string, got ${describeMergeWrapper name}"
      else if !lib.isString name then
        throw "deploy.nix ${label}: app.name must be a string, got ${builtins.typeOf name}"
      else if builtins.elem name reservedNamespaces then
        throw "deploy.nix ${label}: app.name '${name}' is a reserved system namespace"
      else if builtins.stringLength name > 63 then
        throw "deploy.nix ${label}: app.name '${name}' exceeds 63 characters"
      else if builtins.match "[a-z0-9]([-a-z0-9]*[a-z0-9])?" name == null then
        throw "deploy.nix ${label}: app.name '${name}' is not an RFC 1123 DNS label (lowercase letters, digits and '-', cannot start or end with '-')"
      else
        name;

  validateApp = deployNix: app:
    let
      label = deployLabel deployNix;
    in
    if isMergeWrapped app then
      throw "deploy.nix ${label}: app must be a plain attrset, got ${describeMergeWrapper app}"
    else if !lib.isAttrs app then
      throw "deploy.nix ${label}: app must be an attrset, got ${builtins.typeOf app}"
    else
      builtins.seq (validateAppName deployNix app) app;

  validateDeploy = deployNix: result:
    let
      label = deployLabel deployNix;
    in
    if !lib.isAttrs result then
      throw "deploy.nix ${label} must evaluate to an attrset with an 'app' attribute (got ${builtins.typeOf result})"
    else
      let
        extraKeys = builtins.filter (key: key != "app") (builtins.attrNames result);
      in
      if extraKeys != [ ] then
        throw "deploy.nix ${label}: ${describeExtraKeys extraKeys}"
      else if !(result ? app) then
        throw "deploy.nix ${label} must set the 'app' attribute"
      else
        { app = validateApp deployNix result.app; };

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

  # `valueOf` gives each `variables.NAME` its value.
  callDeployWith = valueOf: deployNix:
    validateDeploy deployNix (evalDeploy deployNix {
      variables = lib.listToAttrs (
        map (name: {
          inherit name;
          value = valueOf name;
        }) (listVariableRefs deployNix)
      );
    });

  callDeploy = callDeployWith builtins.getEnv;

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
      # Tells whether anything but files is different (ci/lib/preview-files.sh).
      filesSetup =
        if lib.any (component: component.previewFiles or null != null) (lib.attrValues (evaluated.components or { })) then
          builtins.hashString "sha256" (builtins.toJSON evaluated)
        else
          "";
      dockerfile = (evaluated.build or { }).dockerfile or "Dockerfile";
      staticPaths = evaluated.staticPaths or [ ];
      staticRoot = evaluated.staticRoot or "";
      staticUpload = evaluated.staticUpload or true;
      previewData = evaluated.previewData or "empty";
      corsEnable = (evaluated.cors or { }).enable or false;
      buildCommand = (evaluated.build or { }).command or "";
      buildPackages = (evaluated.build or { }).packages or [ "bun" ];
    };
in {
  inherit listVariableRefs callDeploy callDeployWith listDeployApp;
}
