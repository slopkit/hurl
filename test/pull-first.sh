#!/usr/bin/env bash
# Unit tests: an app whose old pod stops first gets its image while that pod
# still runs, and a download that fails stops nothing.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=ci/apply-manifests.sh
. "$ROOT/ci/apply-manifests.sh"
# shellcheck source=ci/lib/pull-first.sh
. "$ROOT/ci/lib/pull-first.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
mkdir -p "$WORKDIR/bin"
# Every `get pod` prints the next line of $WORKDIR/states; the last one stays.
cat >"$WORKDIR/bin/kubectl" <<EOF
#!/usr/bin/env bash
echo "kubectl \$*" >>"$WORKDIR/log"
case "\$1 \$2" in
  "get pods") cat "$WORKDIR/pods" ;;
  "get pod")
    head -n 1 "$WORKDIR/states"
    [ "\$(wc -l <"$WORKDIR/states")" -le 1 ] || sed -i 1d "$WORKDIR/states"
    ;;
  "create -f")
    if [ -e "$WORKDIR/forbidden" ]; then echo "pods is forbidden" >&2; exit 1; fi
    cp "\$3" "$WORKDIR/created"
    ;;
  "delete pod") ;;
  *) echo "unexpected kubectl \$*" >&2; exit 1 ;;
esac
EOF
chmod +x "$WORKDIR/bin/kubectl"
export PATH="$WORKDIR/bin:$PATH"
# No test waits for a second that it does not need.
sleep() { command sleep 0.05; }

waiting() { printf '{"status":{"containerStatuses":[{"imageID":"","state":{"waiting":{"reason":"%s","message":"said so"}}}]}}\n' "$1"; }
ended() { printf '{"status":{"containerStatuses":[{"imageID":"sha","state":{"terminated":{"reason":"%s"}}}]}}\n' "$1"; }

# manifest <strategy> <replicas>
manifest() {
  jq -n --arg s "$1" --argjson r "$2" '{kind: "List", items: [
    {kind: "Service", metadata: {name: "shop", namespace: "shop"}},
    {kind: "Deployment", metadata: {name: "web", namespace: "shop"}, spec: {replicas: $r, strategy: {type: $s},
      template: {spec: {imagePullSecrets: [{name: "gitlab-registry"}], containers: [{name: "web", image: "shop:new"}]}}}}]}' >"$WORKDIR/manifest.json"
}

reset() {
  rm -f "$WORKDIR/created" "$WORKDIR/forbidden"
  : >"$WORKDIR/log"
  printf '{"items":[{"metadata":{},"spec":{"nodeName":"one","containers":[{"image":"%s"}]},"status":{"phase":"Running"}}]}' "${1:-shop:old}" >"$WORKDIR/pods"
  manifest Recreate 1
  { echo '{"status":{}}'; waiting ContainerCreating; ended Completed; } >"$WORKDIR/states"
}

run() { RC=0; OUT="$(pull_images_first "$WORKDIR/manifest.json" 2>&1)" || RC=$?; }

reset
run
[ "$RC" = 0 ] || fail "the download should succeed: $OUT"
jq -e '.spec.nodeName == "one" and .spec.containers[0].image == "shop:new" and .spec.imagePullSecrets[0].name == "gitlab-registry"
  and .spec.restartPolicy == "Never" and .spec.automountServiceAccountToken == false and .metadata.namespace == "shop"' "$WORKDIR/created" >/dev/null \
  || fail "the pod is wrong: $(cat "$WORKDIR/created")"
jq -e '.metadata.labels | has("app") | not' "$WORKDIR/created" >/dev/null || fail "a Service would send visitors to it"
[ "$(grep -c 'kubectl get pod pull-first-web' "$WORKDIR/log")" = 3 ] || fail "it should wait until the image is there: $(cat "$WORKDIR/log")"
[ "$(tail -n 1 "$WORKDIR/log")" = "kubectl delete pod pull-first-web -n shop --ignore-not-found --wait=false" ] || fail "its pod should go"
echo "ok: the image comes while the old pod runs"

jq -e '.spec | has("hostUsers") or has("securityContext") or has("runtimeClassName") | not' "$WORKDIR/created" >/dev/null || fail "an ordinary app has no such rules"
reset
jq '(.. | objects | select(has("containers"))) += {hostUsers: false, runtimeClassName: "push-personal", securityContext: {seccompProfile: {type: "RuntimeDefault"}}}' \
  "$WORKDIR/manifest.json" >"$WORKDIR/closed.json" && mv "$WORKDIR/closed.json" "$WORKDIR/manifest.json"
run
jq -e '.spec.hostUsers == false and .spec.securityContext.seccompProfile.type == "RuntimeDefault"
  and .spec.runtimeClassName == "push-personal"
  and .spec.containers[0].securityContext == {allowPrivilegeEscalation: false, capabilities: {drop: ["NET_RAW"]}}' "$WORKDIR/created" >/dev/null \
  || fail "the cluster would refuse the pod of a personal app: $(cat "$WORKDIR/created") $OUT"
echo "ok: a personal app's pod keeps the rules of its namespace"

reset
{ waiting ErrImagePull; waiting ContainerCreating; ended StartError; } >"$WORKDIR/states"
run
[ "$RC" = 0 ] || fail "a registry that answers at the second try, and an image without \`true\`, are fine: $OUT"
echo "ok: a second try, and an image without \`true\`"

reset
waiting ImagePullBackOff >"$WORKDIR/states"
PUSH_PULL_REFUSED=0 run
[ "$RC" = 1 ] || fail "an image that cannot be had should end the deploy"
[[ "$OUT" == *"Nothing was stopped"* && "$OUT" == *"said so"* ]] || fail "it should say why: $OUT"
grep -q 'delete pod pull-first-web -n shop --ignore-not-found --wait=false' "$WORKDIR/log" || fail "its pod should go after a failure, too"
echo "ok: a download that fails ends the deploy"

reset
waiting ContainerCreating >"$WORKDIR/states"
PUSH_PULL_TIMEOUT=0 run
[ "$RC" = 1 ] || fail "a download without an end should end the deploy"
echo "ok: a download that does not end"

reset
touch "$WORKDIR/forbidden"
run
[ "$RC" = 0 ] || fail "without the right to make a pod the deploy goes on as before: $OUT"
echo "ok: no right to make a pod"

nothing() {
  run
  [ "$RC" = 0 ] && [ ! -e "$WORKDIR/created" ] || fail "$1: $OUT"
  echo "ok: $1"
}
reset shop:new
nothing "the same image needs no download"
reset
manifest RollingUpdate 1
nothing "a rolling update stops nothing before the new pod answers"
reset
manifest Recreate 0
nothing "an app that is switched off"
reset
echo '{"items":[]}' >"$WORKDIR/pods"
nothing "the first deploy has nothing to keep up"
