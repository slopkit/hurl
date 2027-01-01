#!/usr/bin/env bash
# `previewFiles`: what the cluster is told, and sending files into a preview
# that runs. kubectl is a stand-in that runs the pod's scripts on this computer,
# with each kind of `sh` that images have.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKDIR="$(mktemp -d)"
holds=()
trap 'kill "${holds[@]}" 2>/dev/null || true; wait 2>/dev/null; rm -rf "$WORKDIR"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() { [ "$2" = "$3" ] || fail "$1: got $(printf %q "$2") want $(printf %q "$3")"; echo "ok: $1"; }
tool() { nix --extra-experimental-features 'nix-command flakes' build --no-link --print-out-paths --inputs-from "$ROOT" "nixpkgs#$1"; }
PATH="$(tool python3)/bin:$(tool zstd^bin)/bin:$PATH"
dash="$(tool dash)/bin/dash" busybox="$(tool busybox)/bin"

# --- What the cluster is told ---
mkdir "$WORKDIR/app"
cat >"$WORKDIR/app/deploy.nix" <<'N'
{ variables, ... }: { app = {
  name = "shop";
  type = "dockerfile";
  components.web = {
    dockerfile = "Dockerfile"; port = 3000; healthPath = "/health";
    env.COLOUR = variables.COLOUR;
    previewFiles = { image = "docker.io/library/node:26"; from = "dist"; run = "exec node server.js"; user = 1000; };
  };
}; }
N
objects() {
  COLOUR=red nix eval --impure --json --expr "
    let push = builtins.getFlake \"$ROOT\"; in
    (push.lib.x86_64-linux.mkAppEval {
      deployNix = /. + \"${WORKDIR#/}/app/deploy.nix\";
      extraModules = [ (_: { app.preview = $1; app.components.web.image = \"registry/built:1\"; }) ];
    }).config.kubernetes.objects"
}
preview="$(objects true)" live="$(objects false)"
web() { jq -c ".[] | select(.kind == \"Deployment\") | .spec.template.spec.containers[0] | $1"; }
assert_eq "a preview runs the image that is there" "$(web .image <<<"$preview")" '"docker.io/library/node:26"'
assert_eq "and the app's command in it" "$(web .command <<<"$preview")" '["sh","/push/hold.sh","exec node server.js"]'
assert_eq "as the user it names" "$(web .securityContext.runAsUser <<<"$preview")" 1000
assert_eq "with Push's scripts" "$(jq -c '.[] | select(.kind == "ConfigMap") | .data | keys' <<<"$preview")" '["hold.sh","take.sh"]'
assert_eq "production runs what was built" "$(web '[.image, .command, .volumeMounts // []]' <<<"$live")" '["registry/built:1",null,[]]'
assert_eq "and has no scripts" "$(jq '[.[] | select(.kind == "ConfigMap")] | length' <<<"$live")" 0

# --- When only files are new ---
. "$ROOT/ci/lib/ci-env.sh"
. "$ROOT/ci/preview.sh"
. "$ROOT/ci/lib/preview-files.sh"
export PUSH_PREVIEW=1 APP_NAME=shop-rev-fix DEPLOY_ROOT_DOMAIN=example.com PUSH_FLAKE="$ROOT" APP_DIR="$WORKDIR/app" DEPLOY_NIX_ABS="$WORKDIR/app/deploy.nix"
listed() { COLOUR="$1" nix eval --impure --json --expr "(import \"$ROOT/lib/normalize-deploy.nix\" { lib = (builtins.getFlake \"$ROOT\").inputs.nixpkgs.lib; }).listDeployApp \"$WORKDIR/app/deploy.nix\""; }
app="$(listed red)"
COMPONENTS_JSON="$(jq -c .components <<<"$app")" FILES_SETUP="$(jq -r .filesSetup <<<"$app")"
red="$(push_files_setup)"
[ -n "$red" ] || fail "the setup has no name"
assert_eq "the same deploy.nix is the same setup" "$(push_files_setup)" "$red"
FILES_SETUP="$(listed blue | jq -r .filesSetup)"
[ "$(push_files_setup)" != "$red" ] || fail "another variable is another setup"
echo "ok: another variable is another setup"
FILES_SETUP="$(listed red | jq -r .filesSetup)"
cp "$DEPLOY_NIX_ABS" "$WORKDIR/deploy.nix.was"
echo "# only for a preview's name" >>"$DEPLOY_NIX_ABS"
[ "$(push_files_setup)" != "$red" ] || fail "another deploy.nix is another setup"
echo "ok: another deploy.nix is another setup, whatever Push read from it"
mv "$WORKDIR/deploy.nix.was" "$DEPLOY_NIX_ABS"
assert_eq "a component that is built has no setup" "$(COMPONENTS_JSON='{"web":{"previewFiles":{}},"api":{"dockerfile":"Dockerfile"}}' push_files_setup)" ""
assert_eq "production gets no files" "$(PUSH_PREVIEW='' push_files_components)" ""

# --- What is sent ---
mkdir -p "$WORKDIR/whole/.git" "$WORKDIR/whole/src"
touch "$WORKDIR/whole/"{.git/HEAD,.gitignore,src/a}
_push_files_tar "$WORKDIR/whole" "$WORKDIR/whole.tar"
assert_eq "a repository is sent without git's files" "$(tar -tf "$WORKDIR/whole.tar" | tr '\n' ' ')" "./ ./.gitignore ./src/ ./src/a "

# --- Sending them ---
# One pod per Deployment; $WORKDIR/pod is its /push-files.
cat >"$WORKDIR/kubectl" <<'K'
#!/usr/bin/env bash
state="$FAKE/deployment.json"
case "$1 $2" in
  "get deployment") cat "$state" ;;
  "get replicasets") echo '{"items":[{"metadata":{"annotations":{"deployment.kubernetes.io/revision":"1"},"labels":{"pod-template-hash":"old"}}},{"metadata":{"annotations":{"deployment.kubernetes.io/revision":"2"},"labels":{"pod-template-hash":"new"}}}]}' ;;
  "get pods") case "$*" in *pod-template-hash=new*) echo '{"items":[{"metadata":{"name":"web-new"},"status":{"containerStatuses":[{"state":{"running":{}}}]}}]}' ;; *) echo '{"items":[{"metadata":{"name":"web-old"},"status":{}}]}' ;; esac ;;
  "patch deployment") echo "patch $*" >>"$FAKE/calls" ;;
  "annotate deployment") jq --arg a "${*: -1}" '.metadata.annotations[$a | split("=")[0]] = ($a | split("=")[1])' "$state" >"$state.new" && mv "$state.new" "$state" ;;
  exec*)
    while [ "$1" != -- ]; do [ "$1" != web-old ] || exit 9; shift; done
    shift 3
    echo "$1" >>"$FAKE/calls"
    PATH="$POD_PATH" exec $POD_SH "$ROOT/modules/backends/kubernetes/in-pod/take.sh" "$@" ;;
esac
K
chmod +x "$WORKDIR/kubectl"
PATH="$WORKDIR:$PATH"
export FAKE="$WORKDIR" ROOT PUSH_FILES_GRACE=1 PUSH_FILES_POD_TIMEOUT=5
mkdir "$WORKDIR/app/dist"
cat >"$WORKDIR/server.py" <<'P'
import http.server, os
said = open("says").read().encode()
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.end_headers(); self.wfile.write(said)
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(("127.0.0.1", int(os.environ["PORT"])), H).serve_forever()
P
says() { python3 -c 'import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=5).read().decode(), end="")' "http://127.0.0.1:$PORT/health"; }
calls() { sort "$WORKDIR/calls" | uniq -c | awk '{ printf "%s%s %s", s, $2, $1; s = ", " }'; : >"$WORKDIR/calls"; }

try() {
  local kind="$1" path="${2:-/health}"
  echo "-- $kind, ${path:-without a health path} --"
  export PUSH_FILES_DIR="$WORKDIR/pod-$RANDOM"
  PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
  export PORT
  [ "$2" != none ] || path=''
  # The server is a child of the command, as with `npm start`: it has to end too.
  COMPONENTS_JSON="$(jq -nc --argjson port "$PORT" --arg path "$path" '{web: {port: $port, healthPath: $path, previewFiles: {image: "x", from: "dist", run: "echo starts; python3 server.py & wait"}}}')"
  echo '{"metadata":{"generation":3,"annotations":{"deployment.kubernetes.io/revision":"2"}},"spec":{"replicas":1},"status":{"observedGeneration":3}}' >"$WORKDIR/deployment.json"
  : >"$WORKDIR/calls"
  # shellcheck disable=SC2086
  PATH="$POD_PATH" $POD_SH "$ROOT/modules/backends/kubernetes/in-pod/hold.sh" "$(jq -r .web.previewFiles.run <<<"$COMPONENTS_JSON")" >"$WORKDIR/out" 2>&1 &
  local hold=$!
  holds+=("$hold")
  cp "$WORKDIR/server.py" "$WORKDIR/app/dist/"

  ! push_files_ready one || fail "ready before it was ever deployed"
  printf first >"$WORKDIR/app/dist/says"
  push_files_send >/dev/null && push_files_done one
  assert_eq "the first files run" "$(says)" first
  push_files_ready one || fail "not ready after a deploy"
  ! push_files_ready two || fail "ready for another setup"
  local pod="$WORKDIR/deployment.json"; cp "$pod" "$pod.was"
  jq '.spec.replicas = 0 | .metadata.generation = 4' "$pod.was" >"$pod"
  push_files_ready one || fail "not ready after sleep"
  # A commit that deploys an image, or an older Push, leaves the mark.
  jq '.spec.template.spec.containers = [{image: "built:1"}]' "$pod.was" >"$pod"
  ! push_files_ready one || fail "ready although the pod is another one"
  mv "$pod.was" "$pod"
  echo "ok: ready for as long as the pod is the one that was set up"
  calls >/dev/null

  printf second >"$WORKDIR/app/dist/says"
  push_files_send >/dev/null
  assert_eq "the next files run in the same pod" "$(says)" second
  assert_eq "with one transfer" "$(calls)" "get 1, has 1, show 1"
  assert_eq "and the old ones are gone" "$(find "$PUSH_FILES_DIR/versions" -mindepth 1 -maxdepth 1 | wc -l)" 1

  touch "$WORKDIR/app/dist/says"
  local before; before="$(cat "$PUSH_FILES_DIR/state/pid")"
  push_files_send >/dev/null
  assert_eq "the same files are not sent again" "$(calls)" "has 1, show 1"
  assert_eq "and nothing starts again" "$(cat "$PUSH_FILES_DIR/state/pid")" "$before"

  printf 'raise SystemExit("this is broken")' >"$WORKDIR/app/dist/server.py"
  if push_files_send >"$WORKDIR/said" 2>&1; then
    # Without a path to ask, being there for a moment is all there is to see.
    fail "a broken version counts as up"
  fi
  grep -q "this is broken" "$WORKDIR/said" || fail "the reason is not shown: $(cat "$WORKDIR/said")"
  echo "ok: a broken version fails and says why"
  cp "$WORKDIR/server.py" "$WORKDIR/app/dist/"
  push_files_send >/dev/null
  assert_eq "a good one after it runs" "$(says)" second

  # Half of a transfer.
  if tar -C "$WORKDIR/app/dist" -cf - . | head -c 2000 | PATH="$POD_PATH" $POD_SH "$ROOT/modules/backends/kubernetes/in-pod/take.sh" get abc 2 2>/dev/null; then fail "half of a file counts as all"; fi
  if tar -C "$WORKDIR/app/dist" -cf - says | PATH="$POD_PATH" $POD_SH "$ROOT/modules/backends/kubernetes/in-pod/take.sh" get abc 2 2>/dev/null; then fail "one of two files counts as all"; fi
  [ ! -e "$PUSH_FILES_DIR/versions/abc" ] || fail "half of the files stay"
  echo "ok: a broken transfer leaves nothing"
  # As the cluster ends a pod. Its files stay for the container that comes after.
  kill "$hold"
  wait "$hold" || true
  ! says >/dev/null 2>&1 || fail "the app outlives its pod"
  echo "ok: the app ends with its pod"
}
python="$(dirname "$(command -v python3)")"
POD_SH=bash POD_PATH="$PATH"; export POD_SH POD_PATH
try Bash /health
POD_SH="$dash" try dash /health
# As in Alpine: every tool is BusyBox's.
POD_SH="$busybox/sh" POD_PATH="$busybox:$python" try BusyBox /health
POD_SH="$busybox/sh" POD_PATH="$busybox:$python" try BusyBox none

# --- What `from` can be ---
tar -C "$WORKDIR/app/dist" -cf "$WORKDIR/plain" .
for end in tar tar.gz tar.zst; do
  case "$end" in tar) cat "$WORKDIR/plain" ;; tar.gz) gzip -c "$WORKDIR/plain" ;; tar.zst) zstd -qc "$WORKDIR/plain" ;; esac >"$WORKDIR/files.$end"
  _push_files_tar "$WORKDIR/files.$end" "$WORKDIR/got"
  assert_eq "from a .$end file" "$(sha256sum <"$WORKDIR/got")" "$(sha256sum <"$WORKDIR/plain")"
done
mkdir -p "$WORKDIR/deep/a/b c" && touch "$WORKDIR/deep/a/b c/file" "$WORKDIR/deep/x"
tar -C "$WORKDIR/deep" -cf "$WORKDIR/deep.tar" "a/b c/file" x x
assert_eq "files are counted with their folders, and once" "$(_push_files_count "$WORKDIR/deep.tar")" 4
if _push_files_tar "$WORKDIR/nowhere" "$WORKDIR/got" 2>"$WORKDIR/said"; then fail "missing files are no mistake"; fi
grep -q "made before the deploy" "$WORKDIR/said"
echo "ok: files that are missing are a mistake"
