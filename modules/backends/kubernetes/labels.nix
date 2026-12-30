# The label a deploy prunes by (`PUSH_APP_LABEL` in ci/apply-manifests.sh). It
# goes on each object's own metadata and nowhere else: a pod template or a
# selector that gained a label would restart the pods or fail the rollout.
{ lib, config, ... }:
{
  config = lib.mkIf (config.app ? name) {
    kubernetes.api.defaults = [
      { default.metadata.labels."push.slopkit.dev/app-name" = config.app.name; }
    ];
  };
}
