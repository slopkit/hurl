{ lib, config, ... }:

let
  inherit (lib) mkIf;
in
{
  config = mkIf (config.app ? name && config.app.previewData == "copy" && !config.app.preview) (
    let
      app = config.app;
      guard =
        value:
        if app.type != "dockerfile" then
          throw "app.previewData = \"copy\" requires app.type = \"dockerfile\" (got \"${app.type}\")"
        else if !app.postgres.enable && volumes == [ ] then
          throw "app.previewData = \"copy\", but the app has neither postgres nor storage to copy"
        else
          value;

      # An app without components has one volume, and a preview names that after itself.
      volumes =
        if app.components == { } then
          lib.optional app.storage.enable {
            claim = "${app.name}-data";
            perApp = true;
          }
        else
          lib.mapAttrsToList (name: _: {
            claim = "${name}-data";
            perApp = false;
          }) (lib.filterAttrs (_: c: c.storage.enable) app.components);
    in
    {
      # The provisioner looks for this in the live app's namespace, where only
      # the deploy of the default branch can write.
      kubernetes.resources.configMaps.push-preview-data = guard {
        metadata.namespace = app.name;
        data."copy.json" = builtins.toJSON {
          postgres = app.postgres.enable;
          inherit volumes;
        };
      };
    }
  );
}
