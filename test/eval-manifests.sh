#!/usr/bin/env bash
# Evaluate Push manifests for the single-app and frontend+backend contracts.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

eval_objects() {
  local deploy_nix="$1"
  nix eval --impure --json --expr "
    let
      push = builtins.getFlake \"${ROOT}\";
      eval = push.lib.x86_64-linux.mkAppEval {
        deployNix = /. + \"${deploy_nix#/}\";
      };
    in map (o: {
      kind = o.kind;
      name = o.metadata.name or \"\";
      namespace = o.metadata.namespace or \"\";
      annotations = o.metadata.annotations or {};
      spec = o.spec or {};
    }) eval.config.kubernetes.objects
  "
}

assert_contains() {
  local label="$1" haystack="$2" needle="$3"
  if ! grep -Fq -- "$needle" <<<"$haystack"; then
    echo "FAIL: $label" >&2
    echo "  missing: $needle" >&2
    exit 1
  fi
  echo "ok: $label"
}

assert_not_contains() {
  local label="$1" haystack="$2" needle="$3"
  if grep -Fq -- "$needle" <<<"$haystack"; then
    echo "FAIL: $label" >&2
    echo "  unexpectedly present: $needle" >&2
    exit 1
  fi
  echo "ok: $label"
}

EXAMPLE="$(eval_objects "$ROOT/apps/example/deploy.nix")"
assert_contains "example deployment" "$EXAMPLE" '"kind":"Deployment"'
assert_contains "example service" "$EXAMPLE" '"name":"example"'
assert_contains "example default storage class" "$EXAMPLE" '"storageClassName":"fast-essential"'
assert_not_contains "example has no SSO middleware" "$EXAMPLE" "authelia-authelia"

MULTI="$(eval_objects "$ROOT/apps/example-web/deploy.nix")"
assert_contains "frontend service" "$MULTI" '"name":"frontend"'
assert_contains "backend service" "$MULTI" '"name":"backend"'
assert_contains "backend prefix" "$MULTI" '"path":"/api"'
assert_contains "frontend prefix" "$MULTI" '"path":"/"'
assert_not_contains "demo has no SSO" "$MULTI" "authelia-authelia"
assert_not_contains "demo has no LAN allowlist" "$MULTI" "traefik-lan-only"

DATA="$(eval_objects "$ROOT/apps/example-data/deploy.nix")"
assert_contains "data Database CR" "$DATA" '"kind":"Database"'
assert_contains "data default DbInstance is the deploy cluster's" "$DATA" '"instance":"postgres-main"'
assert_contains "data Database has required backup" "$DATA" '"backup":{"cron":"0 0 * * *","enable":false}'
assert_contains "data DATABASE_URL template" "$DATA" '"name":"DATABASE_URL"'
assert_contains "data db creds injected" "$DATA" '"secretRef":{"name":"example-data-db-creds"}'
assert_contains "data private bucket" "$DATA" '"bucket":"example-data"'
assert_contains "data S3_ENDPOINT template" "$DATA" '"name":"S3_ENDPOINT"'
assert_contains "data bucket creds injected" "$DATA" '"secretRef":{"name":"example-data-objects"}'
assert_not_contains "data bucket is not a website" "$DATA" '"website":true'
assert_not_contains "example has no db creds" "$EXAMPLE" 'db-creds'

STATIC="$(eval_objects "$ROOT/apps/example-static/deploy.nix")"
assert_contains "static S3Bucket" "$STATIC" '"kind":"S3Bucket"'
assert_contains "static bucket uses garage" "$STATIC" '"instance":"garage"'
assert_contains "static bucket enables website" "$STATIC" '"website":true'
assert_contains "static bucket's key may set the error page" "$STATIC" '"permissions":{"owner":true,"read":true,"write":true}'
assert_contains "static production bucket is deletion-protected" "$STATIC" '"deletionProtected":true'
assert_contains "static ingress lives in the app namespace" "$STATIC" '"namespace":"example-static"'
assert_contains "static ingress uses the in-namespace garage service" "$STATIC" '"name":"garage"'
assert_contains "static ingress" "$STATIC" '"kind":"Ingress"'
assert_contains "static route service is an ExternalName to garage" "$STATIC" '"externalName":"garage.garage.svc.cluster.local"'
assert_contains "static route service is ExternalName" "$STATIC" '"type":"ExternalName"'
assert_not_contains "static route writes nothing in garage" "$STATIC" '"namespace":"garage"'
assert_not_contains "static has no nginx Deployment" "$STATIC" '"kind":"Deployment"'
assert_not_contains "static has no Namespace" "$STATIC" '"kind":"Namespace"'

EXTRA_PORTS="$(eval_objects "$ROOT/test/fixtures/extra-ports-deploy.nix")"
assert_contains "extra port on service" "$EXTRA_PORTS" '"name":"p9494"'
assert_contains "extra container port" "$EXTRA_PORTS" '"containerPort":9494'
assert_contains "recreate strategy" "$EXTRA_PORTS" '"type":"Recreate"'
assert_not_contains "extra port is not an ingress path" "$EXTRA_PORTS" '"path":"/quack"'

REMOTE="$(eval_objects "$ROOT/test/fixtures/remote-image-deploy.nix")"
assert_contains "remote image" "$REMOTE" "registry.example.com/app/panel:latest"
assert_contains "remote image pulls Always" "$REMOTE" '"imagePullPolicy":"Always"'

STATIC_NGINX="$(eval_objects "$ROOT/test/fixtures/static-nginx-deploy.nix")"
assert_contains "static-nginx deployment" "$STATIC_NGINX" '"kind":"Deployment"'
assert_contains "static-nginx nginx image" "$STATIC_NGINX" "nginx:latest"
assert_contains "static-nginx default storage class" "$STATIC_NGINX" '"storageClassName":"fast-essential"'
assert_not_contains "static-nginx has no omega node pin" "$STATIC_NGINX" '"volume.kubernetes.io/selected-node"'
assert_not_contains "static-nginx has no S3Bucket" "$STATIC_NGINX" '"kind":"S3Bucket"'

DRAIN="$(eval_objects "$ROOT/test/fixtures/drain-deploy.nix")"
# A single-replica app with an RWO volume cannot roll: the second pod stays
# Pending on the volume, the old pod is never terminated, and the rollout times
# out. Derive Recreate instead of waiting for `maxSurge`.
assert_contains "single-replica storage app recreates" "$DRAIN" '"type":"Recreate"'
assert_contains "termination grace period is applied" "$DRAIN" '"terminationGracePeriodSeconds":120'
assert_contains "readiness is asked as the app says" "$DRAIN" '"readinessProbe":{"failureThreshold":6,"httpGet":{"path":"/healthz","port":80},"initialDelaySeconds":2,"periodSeconds":5,"timeoutSeconds":5}'
assert_contains "liveness budget is 10s" "$DRAIN" '"livenessProbe":{"failureThreshold":6,"httpGet":{"path":"/healthz","port":80},"initialDelaySeconds":10,"periodSeconds":30,"timeoutSeconds":10}'

STORAGE_CLASS="$(eval_objects "$ROOT/test/fixtures/storage-class-deploy.nix")"
assert_contains "dockerfile storage class override" "$STORAGE_CLASS" '"storageClassName":"custom-ssd"'

STATIC_NGINX_CLASS="$(eval_objects "$ROOT/test/fixtures/static-nginx-storage-class.nix")"
assert_contains "static-nginx storage class override" "$STATIC_NGINX_CLASS" '"storageClassName":"fast-essential-immediate"'

DEPLOY_OUT="$(nix build --impure --no-link --print-out-paths --expr "
  let
    push = builtins.getFlake \"${ROOT}\";
  in push.lib.x86_64-linux.mkDeployNixWithRootDomain {
    deployNix = /. + \"${ROOT#/}/apps/example-static/deploy.nix\";
    rootDomain = \"techtailors.net\";
  }
")"
if [ ! -f "$DEPLOY_OUT" ]; then
  echo "FAIL: deploy output should be the kubenix JSON file, not a wrapped directory" >&2
  exit 1
fi
assert_contains "deploy output is kubenix JSON" "$(cat "$DEPLOY_OUT")" '"kind":"S3Bucket"'

eval_preview_objects() {
  local deploy_nix="$1" preview_name="$2" root_domain="$3"
  nix eval --impure --json --expr "
    let
      push = builtins.getFlake \"${ROOT}\";
      eval = push.lib.x86_64-linux.mkAppEval {
        deployNix = /. + \"${deploy_nix#/}\";
        extraModules = [
          ({ lib, ... }: {
            app.name = lib.mkForce \"${preview_name}\";
            app.domain = lib.mkForce null;
            app.extraDomains = lib.mkForce [];
            app.rootDomain = \"${root_domain}\";
            app.preview = true;
            app.sso.enable = lib.mkForce false;
          })
        ];
      };
    in map (o: {
      kind = o.kind;
      name = o.metadata.name or \"\";
      namespace = o.metadata.namespace or \"\";
      annotations = o.metadata.annotations or {};
      spec = o.spec or {};
    }) eval.config.kubernetes.objects
  "
}

ALIASES="$(eval_objects "$ROOT/test/fixtures/static-extra-domains.nix")"
assert_contains "static alias ingress references the app-namespace middleware" "$ALIASES" '"traefik.ingress.kubernetes.io/router.middlewares":"site-redirect-primary@kubernetescrd"'
assert_contains "static alias redirect targets primary" "$ALIASES" '"replacement":"https://prod.example.com$1"'
assert_contains "static alias redirect Middleware is in the app namespace" "$ALIASES" '"kind":"Middleware"'
assert_not_contains "static alias writes nothing in garage" "$ALIASES" '"namespace":"garage"'

PREVIEW="$(eval_preview_objects "$ROOT/test/fixtures/static-extra-domains.nix" "site-rev-feature" "review.example.com")"
assert_contains "preview bucket is not deletion-protected" "$PREVIEW" '"deletionProtected":false'
assert_contains "preview uses suffixed name" "$PREVIEW" '"name":"site-rev-feature"'
assert_contains "preview host uses rootDomain" "$PREVIEW" '"host":"site-rev-feature.review.example.com"'
assert_not_contains "preview drops production domain" "$PREVIEW" "prod.example.com"
assert_not_contains "preview drops extraDomains" "$PREVIEW" "alias.example.com"
assert_not_contains "static preview requests no certificate" "$PREVIEW" "cert-manager.io/cluster-issuer"
assert_not_contains "static preview has no TLS secret" "$PREVIEW" '"secretName":"site-rev-feature-tls"'
assert_contains "static production requests a certificate" "$ALIASES" '"cert-manager.io/cluster-issuer":"default"'
assert_contains "static production has a TLS secret" "$ALIASES" '"secretName":"site-tls"'

WEB_PREVIEW="$(eval_preview_objects "$ROOT/apps/example-web/deploy.nix" "example-web-rev-feature" "review.example.com")"
assert_contains "dockerfile preview host uses rootDomain" "$WEB_PREVIEW" '"host":"example-web-rev-feature.review.example.com"'
assert_not_contains "dockerfile preview requests no certificate" "$WEB_PREVIEW" "cert-manager.io/cluster-issuer"
assert_not_contains "dockerfile preview has no TLS block" "$WEB_PREVIEW" '"tls":[{'
assert_contains "dockerfile production requests a certificate" "$MULTI" '"cert-manager.io/cluster-issuer":"default"'
assert_contains "dockerfile production has a TLS block" "$MULTI" '"tls":[{'

CORS="$(eval_objects "$ROOT/test/fixtures/static-cors.nix")"
assert_contains "cors middleware lives in the app namespace" "$CORS" '"kind":"Middleware","name":"cors","namespace":"catalog"'
assert_contains "cors allows any origin by default" "$CORS" '"accessControlAllowOriginList":["*"]'
assert_contains "cors default methods" "$CORS" '"accessControlAllowMethods":["GET","HEAD","OPTIONS"]'
assert_contains "cors default max age" "$CORS" '"accessControlMaxAge":3600'
assert_contains "cors varies on Origin" "$CORS" '"addVaryHeader":true'
assert_not_contains "cors default sends no allow-headers" "$CORS" 'accessControlAllowHeaders'
assert_contains "cors ingress references the middleware" "$CORS" '"traefik.ingress.kubernetes.io/router.middlewares":"catalog-cors@kubernetescrd,catalog-compress@kubernetescrd"'
assert_contains "static apps are compressed" "$CORS" '"kind":"Middleware","name":"compress","namespace":"catalog"'
assert_contains "staticUpload=false still owns the bucket" "$CORS" '"bucket":"repo.example.com"'

CORS_SSO="$(eval_objects "$ROOT/test/fixtures/static-cors-headers.nix")"
assert_contains "cors origin list" "$CORS_SSO" '"accessControlAllowOriginList":["https://app.example.com"]'
assert_contains "cors allow-headers" "$CORS_SSO" '"accessControlAllowHeaders":["Range"]'
assert_contains "cors max age override" "$CORS_SSO" '"accessControlMaxAge":600'
assert_contains "cors runs before SSO" "$CORS_SSO" '"assets-cors@kubernetescrd,authelia-authelia@kubernetescrd,assets-compress@kubernetescrd"'

NO_CORS="$(eval_objects "$ROOT/apps/example-static/deploy.nix")"
assert_not_contains "static without cors has no cors middleware" "$NO_CORS" '-cors'

PUBLIC="$(eval_objects "$ROOT/test/fixtures/sso-public-paths.nix")"
PUBLIC_INGRESS="$(jq -c '.[] | select(.kind == "Ingress" and .name == "panel.example.com-public")' <<<"$PUBLIC")"
MAIN_INGRESS="$(jq -c '.[] | select(.kind == "Ingress" and .name == "panel.example.com")' <<<"$PUBLIC")"
assert_contains "public paths get their own ingress" "$PUBLIC_INGRESS" '"path":"/public"'
assert_contains "public ingress routes to the covering component" "$PUBLIC_INGRESS" '"service":{"name":"panel","port":{"number":80}}'
assert_not_contains "public ingress has no SSO" "$PUBLIC_INGRESS" "authelia"
assert_not_contains "public ingress requests no second certificate" "$PUBLIC_INGRESS" "cert-manager.io/cluster-issuer"
assert_contains "public ingress reuses the main TLS secret" "$PUBLIC_INGRESS" '"secretName":"panel.example.com-tls"'
assert_contains "main ingress keeps SSO" "$MAIN_INGRESS" "authelia-authelia@kubernetescrd"
assert_not_contains "main ingress does not list the public path" "$MAIN_INGRESS" '"path":"/public"'
assert_not_contains "no public ingress without publicPaths" "$EXAMPLE" '-public'

COPIED="$(mktemp --suffix=.nix)"
trap 'rm -f "$COPIED"' EXIT
echo '{ app = { name = "example-data"; type = "dockerfile"; postgres.enable = true; previewData = "copy"; }; }' >"$COPIED"
assert_contains "an app allows copies of its data in its own namespace" "$(eval_objects "$COPIED")" '"kind":"ConfigMap","name":"push-preview-data","namespace":"example-data"'
assert_not_contains "an app that says nothing allows none" "$EXTRA_PORTS" 'push-preview-data'
DATA_PREVIEW="$(eval_preview_objects "$COPIED" "example-data-rev-feature" "review.example.com")"
assert_not_contains "a preview allows nothing" "$DATA_PREVIEW" 'push-preview-data'

allowed_copies() {
  nix eval --impure --raw --expr "
    let
      push = builtins.getFlake \"${ROOT}\";
      eval = push.lib.x86_64-linux.mkAppEval { deployNix = { app = { name = \"shop\"; type = \"$1\"; previewData = \"copy\"; } // ($2); }; };
    in (builtins.head (builtins.filter (o: o.kind == \"ConfigMap\") eval.config.kubernetes.objects)).data.\"copy.json\"
  " 2>&1
}
assert_contains "the volume of an app without components is named after it" "$(allowed_copies dockerfile '{ storage.enable = true; }')" \
  '{"postgres":false,"volumes":[{"claim":"shop-data","perApp":true}]}'
assert_contains "volumes of components keep their name" \
  "$(allowed_copies dockerfile '{ postgres.enable = true; components.web.storage.enable = true; components.shop.storage.enable = true; components.job = { }; }')" \
  '{"postgres":true,"volumes":[{"claim":"shop-data","perApp":false},{"claim":"web-data","perApp":false}]}'
assert_contains "nothing to copy is an error" "$(allowed_copies dockerfile '{ }' || true)" "neither postgres nor storage"
assert_contains "copies are for dockerfile apps" "$(allowed_copies static '{ }' || true)" 'requires app.type = "dockerfile"'

# An app of a Personal Organisation says what its namespace insists on
# (server-vm/provisioner/personal-app.sh).
personal_app() {
  nix eval --impure --json --expr "
    let
      push = builtins.getFlake \"${ROOT}\";
      eval = push.lib.x86_64-linux.mkAppEval { deployNix = { app = { name = \"p-shop\"; personal = true; } // { type = \"dockerfile\"; domain = \"shop.example.app\"; } // ($1); }; };
    in eval.config.kubernetes.objects
  " 2>&1
}
PERSONAL="$(personal_app '{ storage.enable = true; }')"
assert_contains "root of a personal app is nobody on the node" "$PERSONAL" '"hostUsers":false'
assert_contains "its containers gain no rights" "$PERSONAL" '"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["NET_RAW"]}}'
assert_contains "the node watches over their network" "$PERSONAL" '"runtimeClassName":"push-personal"'
assert_contains "its seccomp profile" "$PERSONAL" '"securityContext":{"seccompProfile":{"type":"RuntimeDefault"}}'
assert_not_contains "it asks for no certificate" "$PERSONAL" "cert-manager"
assert_not_contains "its Ingress has no tls" "$PERSONAL" '"secretName":"shop.example.app-tls"'
for word in '"hostUsers"' '"capabilities"' '"runtimeClassName"'; do
  assert_not_contains "other apps stay as they are" "$EXAMPLE$DATA" "$word"
done
assert_contains "no shared database" "$(personal_app '{ postgres.enable = true; }' || true)" "no app.postgres"
assert_contains "its name says so" "$(personal_app '{ name = "shop"; }' || true)" 'has to begin with'
assert_contains "no static sites" "$(personal_app '{ type = "static"; }' || true)" 'app.type has to be'
assert_contains "no images of others" "$(personal_app '{ components.web.image = "docker.io/library/nginx"; }' || true)" "needs a dockerfile"

# The server of such apps, with this k3s. Says what is wrong, and what of it is on the node.
personal_host() {
  nix eval --impure --json --expr "
    let
      push = builtins.getFlake \"${ROOT}\";
      inherit (push.inputs.nixpkgs) lib;
      about = lib.filter (lib.hasInfix \"personal\");
      host = (lib.nixosSystem { system = \"x86_64-linux\"; modules = [ \"\${push}/server-vm/provisioner.nix\" ({ pkgs, ... }: {
        system.stateVersion = \"26.05\";
        services.k3s = { enable = true; package = pkgs.k3s // { version = \"$1\"; }; };
        push.provision = { enable = true; newApps.personal = { enable = $2; registry = \"code.example.com\"; domains = [ \"example.app\" ]; backup.enable = false; }; };
      }) ]; }).config;
    in {
      wrong = about (map (a: a.message) (lib.filter (a: !a.assertion) host.assertions));
      here = about (lib.attrNames host.systemd.services ++ lib.attrNames host.environment.etc);
      k3s = host.systemd.services.k3s.restartTriggers != [ ];
    }
  " 2>&1
}
assert_contains "no personal apps where Pod Security lets probes ask any address" "$(personal_host 1.33.4+k3s1 true)" '"wrong":["push.provision.newApps.personal needs k3s 1.34 or newer."]'
assert_contains "a new k3s will do" "$(personal_host 1.34.0+k3s1 true)" '"here":["push-personal","push-personal/runc"],"k3s":true,"wrong":[]'
assert_contains "without personal apps there is nothing of them on the node" "$(personal_host 1.34.0+k3s1 false)" '"here":[],"k3s":false,"wrong":[]'

# Every object carries the label a deploy prunes by, with its namespace as the
# value, and no pod template or selector gains a label (a rollout would restart
# and a selector is immutable). ci/apply-manifests.sh names the label and the
# kinds it deletes; a kind the modules emit must be on one list or the other.
# shellcheck source=ci/apply-manifests.sh
. "$ROOT/ci/apply-manifests.sh"
NEVER_PRUNED=" PersistentVolumeClaim S3Bucket Database "
PRUNED=" $(printf '%s ' "${PUSH_PRUNE_KINDS[@]%%:*}")"
EMITTED=""
for deploy_nix in \
  "$ROOT/apps/example/deploy.nix" "$ROOT/apps/example-static/deploy.nix" \
  "$ROOT/apps/example-web/deploy.nix" "$ROOT/apps/example-data/deploy.nix" \
  "$ROOT/test/fixtures/sso-public-paths.nix" "$ROOT/test/fixtures/static-nginx-deploy.nix" \
  "$ROOT/test/fixtures/static-extra-domains.nix" "$ROOT/test/fixtures/static-cors.nix" \
  "$ROOT/test/fixtures/static-cors-headers.nix" "$ROOT/test/fixtures/extra-ports-deploy.nix" \
  "$ROOT/test/fixtures/drain-deploy.nix" "$ROOT/test/fixtures/remote-image-deploy.nix"; do
  LABELLED="$(nix eval --impure --json --expr "
    let
      push = builtins.getFlake \"${ROOT}\";
      eval = push.lib.x86_64-linux.mkAppEval { deployNix = /. + \"${deploy_nix#/}\"; };
    in map (o: {
      kind = o.kind;
      name = o.metadata.name;
      namespace = o.metadata.namespace or \"\";
      labels = o.metadata.labels or {};
      selector = o.spec.selector.matchLabels or {};
      templateLabels = o.spec.template.metadata.labels or {};
    }) eval.config.kubernetes.objects
  ")"
  name="${deploy_nix##*/}"
  [ "$(jq 'length' <<<"$LABELLED")" -gt 0 ] || { echo "FAIL: $name has no objects" >&2; exit 1; }
  BAD="$(jq -c --arg l "$PUSH_APP_LABEL" '.[] | select(.namespace == "" or .labels[$l] != .namespace) | {kind, name}' <<<"$LABELLED")"
  [ -z "$BAD" ] || { echo "FAIL: $name: objects without $PUSH_APP_LABEL=<namespace>: $BAD" >&2; exit 1; }
  BAD="$(jq -c '.[] | select(.kind == "Deployment") | select(.selector != {app: .name} or .templateLabels != {app: .name}) | {name, selector, templateLabels}' <<<"$LABELLED")"
  [ -z "$BAD" ] || { echo "FAIL: $name: the label reached a selector or pod template: $BAD" >&2; exit 1; }
  EMITTED+=" $(jq -r '[.[].kind] | unique | join(" ")' <<<"$LABELLED")"
  echo "ok: $name: every object carries $PUSH_APP_LABEL, selectors and pod templates are as before"
done
for kind in $EMITTED; do
  case "$PRUNED$NEVER_PRUNED" in
    *" $kind "*) ;;
    *) echo "FAIL: the modules emit a $kind: add it to PUSH_PRUNE_KINDS (ci/apply-manifests.sh) if a deploy can make it again, or to NEVER_PRUNED here if it holds data" >&2; exit 1 ;;
  esac
done
echo "ok: every kind the modules emit is either pruned or never pruned"

echo "All manifest eval tests passed."
