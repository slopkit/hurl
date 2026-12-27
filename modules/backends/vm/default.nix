# VM backend: turns an app description into an install script for one Linux VM
# and the files that start it from a cloud console. The VM needs no Nix.
{ lib, config, ... }:

let
  inherit (lib) mkOption types;

  app = config.app;

  components =
    if app.components != { } then
      app.components
    else
      {
        ${app.name} = {
          inherit (app) storage;
          image = app.build.image;
          imagePullPolicy = "IfNotPresent";
          port = 80;
          extraPorts = [ ];
          prefix = [ "/" ];
          domain = null;
          extraDomains = [ ];
          localOnly = false;
          env = { };
          resources = {
            cpu = null;
            memory = null;
          };
          replicas = null;
          healthPath = null;
          privileged = false;
          serviceAccountName = null;
          deploy = {
            strategy = null;
            terminationGracePeriodSeconds = 30;
          };
          cram = null;
        };
      };

  placeholders = import ./placeholders.nix { inherit lib; };

  allEnv = lib.concatMap (c: lib.attrValues (app.env // c.env)) (lib.attrValues components);
  usedSecrets = lib.unique (
    lib.filter (n: n != placeholders.hostVariable) (lib.concatMap placeholders.names allEnv)
  );

  prefixes = lib.concatMap (c: c.prefix) (lib.attrValues components);
  cramPorts = map (c: c.port) (lib.filter (c: c.cram != null) (lib.attrValues components));

  # Every option another backend implements and this one does not fails here,
  # so a file never deploys with a setting silently dropped.
  problems =
    let
      refuse = cond: message: lib.optional cond message;
      noVm = option: "${option} is not supported on a VM";
    in
    refuse (app.type != "dockerfile") "app.type must be \"dockerfile\""
    ++ refuse (
      app.domain != null || app.extraDomains != [ ]
    ) "app.domain and app.extraDomains are not used on a VM: whoever deploys it picks the address"
    ++ refuse app.sso.enable (noVm "app.sso")
    ++ refuse app.cors.enable (noVm "app.cors")
    ++ refuse app.postgres.enable (noVm "app.postgres")
    ++ refuse app.objectStorage.enable (noVm "app.objectStorage")
    ++ refuse (
      app.pullSecret != null
    ) "app.pullSecret is not supported on a VM: the image must be public"
    ++ refuse (app.replicas != 1) (noVm "app.replicas")
    ++ refuse (app.serviceAccountName != null) (noVm "app.serviceAccountName")
    ++ refuse (
      app.resources.cpu != null || app.resources.memory != null
    ) "app.resources is not supported on a VM: size it with app.vm.memoryGb"
    ++ lib.concatLists (
      lib.mapAttrsToList (
        name: c:
        let
          at = "app.components.${name}";
        in
        refuse (
          builtins.match "[a-z0-9]([-a-z0-9]*[a-z0-9])?" name == null || builtins.stringLength name > 24
        ) "${at}: the name must be lowercase letters, digits and '-', at most 24 characters"
        ++ refuse (
          c.cram == null && c.image == ""
        ) "${at} needs an image or a cram release: a VM does not build Dockerfiles"
        ++ refuse (c.cram != null && c.image != "") "${at} sets both image and cram"
        ++ refuse (c.cram != null && c.privileged) "${at}.privileged only applies to containers"
        ++ refuse (c.domain != null || c.extraDomains != [ ]) (noVm "${at}.domain")
        ++ refuse c.localOnly (noVm "${at}.localOnly")
        ++ refuse (c.extraPorts != [ ]) (noVm "${at}.extraPorts")
        ++ refuse (c.replicas != null && c.replicas != 1) (noVm "${at}.replicas")
        ++ refuse (c.serviceAccountName != null) (noVm "${at}.serviceAccountName")
        ++ refuse (c.resources.cpu != null || c.resources.memory != null) (noVm "${at}.resources")
        ++ refuse (c.deploy.strategy == "rolling") (noVm "${at}.deploy.strategy = \"rolling\"")
        ++ refuse (c.prefix == [ ]) "${at}.prefix is empty"
      ) components
    )
    ++ refuse (
      lib.length (lib.unique prefixes) != lib.length prefixes
    ) "two components serve the same prefix"
    ++ refuse (
      lib.length (lib.unique cramPorts) != lib.length cramPorts
    ) "two cram components listen on the same port"
    ++ refuse (lib.any (
      p: p == 80 || p == 443
    ) cramPorts) "a cram component cannot use port 80 or 443: Caddy listens there"
    ++ refuse (lib.any (lib.hasInfix "\n") allEnv) "environment values must be one line"
    ++ map (n: "variables.${n} has no app.vm.secrets.${n} saying how the VM fills it") (
      lib.filter (n: !(app.vm.secrets ? ${n})) usedSecrets
    )
    ++ map (n: "app.vm.secrets.${n} is not used by any env value") (
      lib.filter (n: !(lib.elem n usedSecrets)) (lib.attrNames app.vm.secrets)
    )
    ++
      map (n: "app.vm.secrets.${n}.description must be one line without quotes, '<', '>' or backslashes")
        (
          lib.filter (n: builtins.match "[^\n\"'<>\\\\`$]+" app.vm.secrets.${n}.description == null) (
            lib.attrNames app.vm.secrets
          )
        )
    ++ refuse (
      builtins.match "(.*[^-a-z])?apt(-get)? .*" (lib.replaceStrings [ "\n" ] [ " " ] app.vm.setup)
      != null
    ) "app.vm.setup cannot use apt: list packages in app.vm.packages"
    ++ refuse (
      builtins.match "https?://[^ \"'`$\\\\]+[^/ \"'`$\\\\]" app.vm.baseUrl == null
    ) "app.vm.baseUrl must be an http(s) URL without a trailing slash"
    ++ refuse (
      builtins.match "[^\n\"'<>\\\\`$]+" app.vm.title == null
    ) "app.vm.title must be one line without quotes, '<', '>' or backslashes";

  spec = {
    inherit (app) name;
    inherit (app.vm)
      title
      baseUrl
      awsTemplateUrl
      linodeStackScriptId
      memoryGb
      diskGb
      autoUpdate
      secrets
      packages
      setup
      nextSteps
      ;
    components = lib.mapAttrs (_: c: c // { env = app.env // c.env; }) components;
  };

  install = import ./install.nix { inherit lib placeholders spec; };
  clouds = import ./clouds.nix {
    inherit lib spec;
    installer = install.bootstrap;
  };
  checked =
    value:
    if problems != [ ] then
      throw "VM backend, app '${app.name}':\n${lib.concatMapStringsSep "\n" (p: "- ${p}") problems}"
    else
      value;
in
{
  imports = [ ./options.nix ];

  options.vm.files = mkOption {
    type = types.attrsOf types.str;
    readOnly = true;
    description = "Generated files to publish, by name";
  };

  options.vm.package = mkOption {
    type = types.attrsOf types.str;
    readOnly = true;
    description = "Contents of the Debian package, by path";
  };

  config.vm = {
    files = checked ({ "install.sh" = install.bootstrap; } // clouds);
    package = checked install.package;
  };
}
