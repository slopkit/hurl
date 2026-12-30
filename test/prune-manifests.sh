#!/usr/bin/env bash
# Unit tests: after a good rollout a deploy deletes what left deploy.nix, and
# nothing else. A fake kubectl keeps a cluster in a directory; the manifests are
# the real ones the modules emit.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=ci/apply-manifests.sh
. "$ROOT/ci/apply-manifests.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
CLUSTER="$WORKDIR/cluster"
mkdir -p "$WORKDIR/bin" "$CLUSTER"

# The cluster: one JSON file per object, $CLUSTER/<namespace>/<Kind>~<name>.json.
# `touch $CLUSTER/_fail_get` makes a list fail; `echo NAME >$CLUSTER/_fail_delete`
# makes the delete of that object fail.
cat >"$WORKDIR/bin/kubectl" <<EOF
#!/usr/bin/env bash
echo "kubectl \$*" >>"$WORKDIR/logs"
CLUSTER="$CLUSTER"
kind_of() {
  case "\$1" in
    deployments.apps) echo Deployment ;;
    services) echo Service ;;
    configmaps) echo ConfigMap ;;
    secrets) echo Secret ;;
    ingresses.networking.k8s.io) echo Ingress ;;
    middlewares.traefik.io) echo Middleware ;;
    persistentvolumeclaims) echo PersistentVolumeClaim ;;
    *) return 1 ;;
  esac
}
cmd="\$1"
shift
case "\$cmd" in
  apply)
    file=""
    while [ "\$#" -gt 0 ]; do
      if [ "\$1" = -f ]; then file="\$2"; break; fi
      shift
    done
    kind="\$(jq -r '.kind' "\$file")"
    ns="\$(jq -r '.metadata.namespace' "\$file")"
    name="\$(jq -r '.metadata.name' "\$file")"
    mkdir -p "\$CLUSTER/\$ns"
    jq '.metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"] = "{}"' "\$file" >"\$CLUSTER/\$ns/\$kind~\$name.json"
    echo "\$kind/\$name configured"
    ;;
  get)
    resources="\$1"
    shift
    ns="" selector=""
    while [ "\$#" -gt 0 ]; do
      case "\$1" in
        -n) ns="\$2"; shift ;;
        -l) selector="\$2"; shift ;;
      esac
      shift
    done
    if [ -e "\$CLUSTER/_fail_get" ]; then
      echo 'Error from server (Forbidden): secrets is forbidden' >&2
      exit 1
    fi
    kinds=()
    IFS=, read -ra list <<<"\$resources"
    for r in "\${list[@]}"; do
      kinds+=("\$(kind_of "\$r")") || { echo "error: the server doesn't have a resource type \"\$r\"" >&2; exit 1; }
    done
    files=()
    for f in "\$CLUSTER/\$ns"/*.json; do
      [ -f "\$f" ] || continue
      for k in "\${kinds[@]}"; do
        case "\$(basename "\$f")" in "\$k"~*) files+=("\$f") ;; esac
      done
    done
    if [ "\${#files[@]}" -eq 0 ]; then
      echo '{"apiVersion":"v1","kind":"List","items":[]}'
    else
      jq -s --arg sel "\$selector" '
        {apiVersion: "v1", kind: "List", items: map(select(
          (\$sel == "")
          or (if (\$sel | contains("!=")) then (\$sel | split("!=")) as \$kv | .metadata.labels[\$kv[0]] != \$kv[1]
              else (\$sel | split("=")) as \$kv | .metadata.labels[\$kv[0]] == \$kv[1] end)))}' "\${files[@]}"
    fi
    ;;
  delete)
    resource="\$1" name="\$2"
    shift 2
    ns=""
    while [ "\$#" -gt 0 ]; do
      if [ "\$1" = -n ]; then ns="\$2"; shift; fi
      shift
    done
    if [ -e "\$CLUSTER/_fail_delete" ] && [ "\$name" = "\$(cat "\$CLUSTER/_fail_delete")" ]; then
      echo "Error from server (Forbidden): cannot delete \$name" >&2
      exit 1
    fi
    kind="\$(kind_of "\$resource")" || exit 1
    rm -f "\$CLUSTER/\$ns/\$kind~\$name.json"
    ;;
  *)
    echo "unexpected kubectl \$cmd \$*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "$WORKDIR/bin/kubectl"
export PATH="$WORKDIR/bin:$PATH"
: >"$WORKDIR/logs"

# The wait of wait-rollout.sh is not under test here. ROLLOUT_RC is its verdict.
ROLLOUT_RC=0
wait_rollout_loaded() {
  echo "rollout wait" >>"$WORKDIR/logs"
  return "$ROLLOUT_RC"
}

# put <namespace> <Kind> <name> [jq filter on the object]
put() {
  mkdir -p "$CLUSTER/$1"
  jq -n --arg k "$2" --arg n "$3" --arg ns "$1" \
    '{apiVersion: "v1", kind: $k, metadata: {name: $n, namespace: $ns}}' \
    | jq "${4:-.}" >"$CLUSTER/$1/$2~$3.json"
}

here() { [ -f "$CLUSTER/$1/$2~$3.json" ]; }
assert_here() { here "$@" || fail "$1: $2/$3 should still be there"; }
assert_gone() { ! here "$@" || fail "$1: $2/$3 should be deleted"; }

LABEL="$PUSH_APP_LABEL"
APPLIED='.metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"] = "{}"'
PUSHMADE='.metadata.annotations["kubenix/project-name"] = "kubenix"'

build_manifest() {
  nix build --impure --no-link --print-out-paths --expr "
    let push = builtins.getFlake \"${ROOT}\";
    in push.lib.x86_64-linux.mkDeployNixWithRootDomain {
      deployNix = /. + \"${1#/}\";
      rootDomain = \"example.com\";
      ${2:-}
    }"
}

# A dockerfile app behind SSO with a public path, then the same app without it.
mkdir -p "$WORKDIR/v1" "$WORKDIR/v2"
cp "$ROOT/test/fixtures/sso-public-paths.nix" "$WORKDIR/v1/deploy.nix"
grep -v 'publicPaths' "$WORKDIR/v1/deploy.nix" >"$WORKDIR/v2/deploy.nix"
V1="$(build_manifest "$WORKDIR/v1/deploy.nix")"
V2="$(build_manifest "$WORKDIR/v2/deploy.nix")"
jq -e '.items[] | select(.kind == "Ingress" and .metadata.name == "panel.example.com-public")' "$V1" >/dev/null \
  || fail "the fixture should make a public Ingress"
if jq -e '.items[] | select(.metadata.name == "panel.example.com-public")' "$V2" >/dev/null; then
  fail "the second manifest should not have the public Ingress"
fi

# --- the deploy that removes a public path -------------------------------------

apply_k8s_manifests "$V1" >/dev/null
assert_here panel Ingress panel.example.com-public

# What lives in the namespace besides the app, and must come out of the deploy
# untouched. None carries our label, or none was made by `kubectl apply`, or an
# operator owns it.
put panel Secret gitlab-registry "$APPLIED | .type = \"kubernetes.io/dockerconfigjson\""
put panel Secret panel-deploy-token "$APPLIED | .type = \"kubernetes.io/service-account-token\""
put panel Secret panel.example.com-tls ".metadata.labels[\"$LABEL\"] = \"panel\" | .type = \"kubernetes.io/tls\""
put panel Secret panel-objects "$APPLIED | .metadata.labels[\"$LABEL\"] = \"panel\" | .metadata.ownerReferences = [{kind: \"S3Bucket\", name: \"panel-objects\"}]"
put panel Secret by-hand-env "$APPLIED"
put panel Secret other-app-env "$APPLIED | .metadata.labels[\"$LABEL\"] = \"other\""
put panel ConfigMap kube-root-ca.crt
# The kinds that hold data or that a deploy cannot make again, labelled and
# applied like the rest and absent from the manifest.
put panel PersistentVolumeClaim old-data "$APPLIED | .metadata.labels[\"$LABEL\"] = \"panel\""
put panel S3Bucket old-bucket "$APPLIED | .metadata.labels[\"$LABEL\"] = \"panel\""
put panel Database old-db "$APPLIED | .metadata.labels[\"$LABEL\"] = \"panel\""
put panel ServiceAccount panel-deploy "$APPLIED | .metadata.labels[\"$LABEL\"] = \"panel\""
# Another namespace with the same label value.
put elsewhere Ingress panel.example.com-public "$APPLIED | .metadata.labels[\"$LABEL\"] = \"panel\""
# Made before deploys labelled their objects: by a Push deploy, not in deploy.nix.
put panel Ingress old.example.com "$APPLIED | $PUSHMADE"
put panel Secret old-env "$APPLIED | $PUSHMADE | .type = \"Opaque\""
# A component that left deploy.nix.
put panel Deployment worker "$APPLIED | .metadata.labels[\"$LABEL\"] = \"panel\""
put panel Service worker "$APPLIED | .metadata.labels[\"$LABEL\"] = \"panel\""
put panel Secret panel-worker-env "$APPLIED | .metadata.labels[\"$LABEL\"] = \"panel\""

apply_k8s_manifests "$V2" >/dev/null
: >"$WORKDIR/logs"
OUT="$(prune_after_rollout "$V2" panel 2>&1)" || fail "prune_after_rollout should succeed: $OUT"

assert_gone panel Ingress panel.example.com-public
assert_gone panel Deployment worker
assert_gone panel Service worker
assert_gone panel Secret panel-worker-env
echo "ok: the public Ingress, and the Deployment, Service and Secret of a removed component, are deleted"
for name in "Ingress/panel.example.com-public" "Deployment/worker" "Service/worker" "Secret/panel-worker-env"; do
  grep -Fq "pruned $name" <<<"$OUT" || fail "the log should name $name: $OUT"
done
if [ "$(grep -c '^pruned ' <<<"$OUT")" -ne 4 ]; then
  fail "the log should name exactly the four deleted objects: $OUT"
fi
echo "ok: the log names every deleted object"

assert_here panel Ingress panel.example.com
assert_here panel Deployment panel
assert_here panel Service panel
echo "ok: what is still in deploy.nix stays"

for obj in "Secret gitlab-registry" "Secret panel-deploy-token" "Secret panel.example.com-tls" \
  "Secret panel-objects" "Secret by-hand-env" "Secret other-app-env" "ConfigMap kube-root-ca.crt"; do
  # shellcheck disable=SC2086
  assert_here panel $obj
done
echo "ok: Secrets made outside the manifest stay: no label, no apply, or an owner"
for obj in "PersistentVolumeClaim old-data" "S3Bucket old-bucket" "Database old-db" "ServiceAccount panel-deploy"; do
  # shellcheck disable=SC2086
  assert_here panel $obj
done
echo "ok: PVC, S3Bucket, Database and ServiceAccount are never deleted"
assert_here elsewhere Ingress panel.example.com-public
echo "ok: another namespace is not touched"

assert_here panel Ingress old.example.com
assert_here panel Secret old-env
grep -Fq "  Ingress/old.example.com" <<<"$OUT" || fail "leftovers should list the unlabelled Ingress: $OUT"
grep -Fq "  Secret/old-env" <<<"$OUT" || fail "leftovers should list the unlabelled Secret: $OUT"
if grep -Fq "gitlab-registry" <<<"$OUT" || grep -Fq "kube-root-ca" <<<"$OUT" || grep -Fq "by-hand-env" <<<"$OUT"; then
  fail "leftovers should list only what a Push deploy made: $OUT"
fi
echo "ok: objects from before the label stay and are listed as leftovers"

# The rollout is awaited before anything is listed or deleted, and only
# deployment kinds the manifest can make again are asked for.
first_wait="$(grep -n '^rollout wait$' "$WORKDIR/logs" | head -1 | cut -d: -f1)"
first_get="$(grep -n '^kubectl get' "$WORKDIR/logs" | head -1 | cut -d: -f1)"
first_delete="$(grep -n '^kubectl delete' "$WORKDIR/logs" | head -1 | cut -d: -f1)"
[ -n "$first_wait" ] && [ "$first_wait" -lt "$first_get" ] && [ "$first_get" -lt "$first_delete" ] \
  || fail "the wait must come before the list and the delete: $(tr '\n' ';' <"$WORKDIR/logs")"
echo "ok: the rollout is awaited before anything is listed or deleted"
grep -Fxq "kubectl get deployments.apps,services,configmaps,secrets,ingresses.networking.k8s.io,middlewares.traefik.io -n panel -l push.slopkit.dev/app-name=panel -o json" "$WORKDIR/logs" \
  || fail "the list should be of the allowlisted kinds, by label, in the namespace: $(cat "$WORKDIR/logs")"
if grep -E '^kubectl (delete|get) .*(namespace|persistentvolumeclaim|pvc|s3bucket|database|serviceaccount)' "$WORKDIR/logs"; then
  fail "a deploy must not list or delete a Namespace, PVC, S3Bucket, Database or ServiceAccount"
fi
echo "ok: only Deployment, Service, ConfigMap, Secret, Ingress and Middleware are asked for"

# A second deploy has nothing left to remove and says so.
: >"$WORKDIR/logs"
OUT="$(prune_after_rollout "$V2" panel 2>&1)"
grep -Fq "Nothing to prune" <<<"$OUT" || fail "a deploy with nothing to prune should say so: $OUT"
if grep -q '^kubectl delete' "$WORKDIR/logs"; then
  fail "nothing left deploy.nix, so nothing may be deleted"
fi
echo "ok: a deploy with nothing to prune deletes nothing"

# Where the labelled-and-applied filters are the last line: even if a list names
# a PVC, a Secret that an operator owns or a Secret not applied, none is chosen.
KEEP='["Deployment/panel"]'
KINDS="$(prune_kinds_json)"
LIVE="$(jq -n --arg l "$LABEL" '
  def obj($k; $n): {kind: $k, metadata: {name: $n, namespace: "panel", labels: {($l): "panel"},
    annotations: {"kubectl.kubernetes.io/last-applied-configuration": "{}"}}};
  {items: [
    obj("PersistentVolumeClaim"; "data"),
    obj("S3Bucket"; "bucket"),
    obj("Namespace"; "panel"),
    (obj("Secret"; "owned") | .metadata.ownerReferences = [{name: "x"}]),
    (obj("Secret"; "not-applied") | del(.metadata.annotations)),
    (obj("Secret"; "deleting") | .metadata.deletionTimestamp = "2026-12-30T00:00:00Z"),
    (obj("Secret"; "other-ns") | .metadata.namespace = "x"),
    obj("Ingress"; "gone")]}')"
CHOSEN="$(prune_stale_objects "$KEEP" "$KINDS" panel <<<"$LIVE")"
[ "$CHOSEN" = "$(printf 'Ingress\tgone\tingresses.networking.k8s.io')" ] \
  || fail "only the Ingress should be chosen from that list, got: $CHOSEN"
echo "ok: a list that names a PVC, an owned or unapplied Secret still deletes only the Ingress"

# --- a manifest that cannot be trusted deletes nothing -------------------------

reset_cluster() {
  rm -rf "$CLUSTER"
  mkdir -p "$CLUSTER"
  : >"$WORKDIR/logs"
  put panel Ingress stale "$APPLIED | .metadata.labels[\"$LABEL\"] = \"panel\""
}

expect_refused() {
  local label="$1" manifest="$2" ns="${3-panel}"
  reset_cluster
  if OUT="$(prune_removed_objects "$manifest" "$ns" 2>&1)"; then
    fail "$label: should be refused"
  fi
  assert_here panel Ingress stale
  if grep -q '^kubectl' "$WORKDIR/logs"; then
    fail "$label: kubectl must not be called: $(cat "$WORKDIR/logs")"
  fi
  echo "ok: $label: nothing is deleted"
}

echo '{"apiVersion":"v1","kind":"List","items":[]}' >"$WORKDIR/empty-list.json"
expect_refused "an empty list" "$WORKDIR/empty-list.json"
: >"$WORKDIR/empty-file.json"
expect_refused "an empty file" "$WORKDIR/empty-file.json"
echo '{not json' >"$WORKDIR/broken.json"
expect_refused "a file that is not JSON" "$WORKDIR/broken.json"
expect_refused "a missing file" "$WORKDIR/missing.json"
echo '{"apiVersion":"v1","kind":"List","items":[{"apiVersion":"v1","kind":"Namespace","metadata":{"name":"panel"}}]}' >"$WORKDIR/ns-only.json"
expect_refused "a list of a Namespace only" "$WORKDIR/ns-only.json"
jq '.items |= map(select(.kind != "Deployment"))' "$V2" >"$WORKDIR/no-workload.json"
expect_refused "a manifest without a Deployment or S3Bucket" "$WORKDIR/no-workload.json"
jq --arg l "$LABEL" '.items |= map(del(.metadata.labels[$l]))' "$V2" >"$WORKDIR/unlabelled.json"
expect_refused "a manifest whose objects lack the label" "$WORKDIR/unlabelled.json"
jq --arg l "$LABEL" '.items[0].metadata.labels[$l] = "someone-else"' "$V2" >"$WORKDIR/mislabelled.json"
expect_refused "a manifest with one object of another app" "$WORKDIR/mislabelled.json"
jq '.items[0].metadata.namespace = "kube-system"' "$V2" >"$WORKDIR/other-ns.json"
expect_refused "a manifest with one object in another namespace" "$WORKDIR/other-ns.json"
expect_refused "no namespace" "$V2" ""
echo "ok: refused manifests print why"
reset_cluster
OUT="$(prune_removed_objects "$WORKDIR/empty-list.json" panel 2>&1)" || true
grep -Fq "nothing is pruned" <<<"$OUT" || fail "a refusal should say that nothing is pruned: $OUT"

# --- a cluster that cannot be read, a delete that fails ------------------------

reset_cluster
touch "$CLUSTER/_fail_get"
if OUT="$(prune_removed_objects "$V2" panel 2>&1)"; then
  fail "a list that fails should fail the prune"
fi
assert_here panel Ingress stale
if grep -q '^kubectl delete' "$WORKDIR/logs"; then
  fail "nothing may be deleted when the list failed"
fi
grep -Fq "nothing is pruned" <<<"$OUT" || fail "a failed list should say that nothing is pruned: $OUT"
echo "ok: a list that fails deletes nothing"

reset_cluster
put panel Ingress stale-2 "$APPLIED | .metadata.labels[\"$LABEL\"] = \"panel\""
echo stale >"$CLUSTER/_fail_delete"
if OUT="$(prune_removed_objects "$V2" panel 2>&1)"; then
  fail "a delete that fails should fail the prune"
fi
assert_here panel Ingress stale
assert_gone panel Ingress stale-2
grep -Fq "could not delete Ingress/stale" <<<"$OUT" || fail "the failed delete should be named: $OUT"
grep -Fq "pruned Ingress/stale-2" <<<"$OUT" || fail "the others are still deleted and named: $OUT"
echo "ok: a delete that fails is named, and the others still go"

# --- the prune never fails the deploy -----------------------------------------

reset_cluster
ROLLOUT_RC=1
OUT="$(prune_after_rollout "$V2" panel 2>&1)" || fail "a rollout that is not ready must not fail the deploy: $OUT"
assert_here panel Ingress stale
if grep -qE '^kubectl (get|delete)' "$WORKDIR/logs"; then
  fail "nothing may be listed or deleted before the rollout is ready: $(cat "$WORKDIR/logs")"
fi
grep -Fq "NOT PRUNING" <<<"$OUT" || fail "a rollout that is not ready should say that nothing is pruned: $OUT"
echo "ok: a rollout that is not ready prunes nothing and says so"
ROLLOUT_RC=0

reset_cluster
touch "$CLUSTER/_fail_get"
OUT="$(prune_after_rollout "$V2" panel 2>&1)" || fail "a failed prune must not fail the deploy: $OUT"
grep -Fq "PRUNE FAILED in panel" <<<"$OUT" || fail "a failed prune should be loud: $OUT"
grep -Fq "The rollout is ready" <<<"$OUT" || fail "a failed prune should say that the rollout is good: $OUT"
echo "ok: a failed prune is loud and leaves the deploy green"

OUT="$(prune_after_rollout "$WORKDIR/missing.json" panel 2>&1)" || fail "a missing manifest must not fail the deploy: $OUT"
grep -Fq "PRUNE FAILED" <<<"$OUT" || fail "a missing manifest should be loud: $OUT"
echo "ok: a missing manifest is loud and leaves the deploy green"

# --- the switches --------------------------------------------------------------

reset_cluster
OUT="$(PUSH_PRUNE=off prune_after_rollout "$V2" panel 2>&1)" || fail "PUSH_PRUNE=off must not fail the deploy: $OUT"
assert_here panel Ingress stale
if grep -qE '^(kubectl|rollout wait)' "$WORKDIR/logs"; then
  fail "PUSH_PRUNE=off must not wait, list or delete: $(cat "$WORKDIR/logs")"
fi
grep -Fq "PUSH_PRUNE=off" <<<"$OUT" || fail "PUSH_PRUNE=off should say so: $OUT"
echo "ok: PUSH_PRUNE=off removes nothing and says so"

reset_cluster
OUT="$(PUSH_PRUNE=dry-run prune_after_rollout "$V2" panel 2>&1)" || fail "PUSH_PRUNE=dry-run must not fail the deploy: $OUT"
assert_here panel Ingress stale
if grep -q '^kubectl delete' "$WORKDIR/logs"; then
  fail "PUSH_PRUNE=dry-run must not delete"
fi
grep -Fq "would prune Ingress/stale" <<<"$OUT" || fail "PUSH_PRUNE=dry-run should name what it would remove: $OUT"
echo "ok: PUSH_PRUNE=dry-run names what it would remove and removes nothing"

# --- a preview is its own namespace -------------------------------------------

mkdir -p "$WORKDIR/preview"
cp "$ROOT/apps/example-web/deploy.nix" "$WORKDIR/preview/deploy.nix"
P1="$(build_manifest "$WORKDIR/preview/deploy.nix" 'preview = true; previewName = "example-web-rev-feature";')"
[ "$(jq -r --arg l "$LABEL" '[.items[].metadata.labels[$l]] | unique | join(",")' "$P1")" = "example-web-rev-feature" ] \
  || fail "a preview labels its objects with the preview's name"
rm -rf "$CLUSTER"
mkdir -p "$CLUSTER"
apply_k8s_manifests "$P1" >/dev/null
put example-web-rev-feature Ingress old-route "$APPLIED | .metadata.labels[\"$LABEL\"] = \"example-web-rev-feature\""
put example-web Ingress old-route "$APPLIED | .metadata.labels[\"$LABEL\"] = \"example-web\""
OUT="$(prune_after_rollout "$P1" example-web-rev-feature 2>&1)"
assert_gone example-web-rev-feature Ingress old-route
assert_here example-web Ingress old-route
echo "ok: a preview prunes its own namespace and not the app's"

# --- the allowlist ------------------------------------------------------------

[ "${PUSH_PRUNE_KINDS[*]}" = "Deployment:deployments.apps Service:services ConfigMap:configmaps Secret:secrets Ingress:ingresses.networking.k8s.io Middleware:middlewares.traefik.io" ] \
  || fail "the prune allowlist changed: ${PUSH_PRUNE_KINDS[*]}"
echo "ok: the allowlist is Deployment, Service, ConfigMap, Secret, Ingress and Middleware"

echo "All prune-manifests tests passed."
