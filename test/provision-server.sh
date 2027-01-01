#!/usr/bin/env bash
# Unit tests for the provisioner HTTP service: token auth, app scoping, preview
# validation, preview lifecycle and image upload ownership checks.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERVER="$ROOT/server-vm/provisioner/provision-server.py"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

workdir="$(mktemp -d)"
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf "$workdir"
}
trap cleanup EXIT

cat >"$workdir/tokens.json" <<'EOF'
{
  "example": {"token": "token-example-123456", "registry": "registry.example/push"},
  "other": {"token": "token-other-123456", "registry": "registry.example/other"},
  "root": {"token": "token-root-123456", "registry": "registry.example/root"}
}
EOF
cat >"$workdir/helper.sh" <<'EOF'
#!/usr/bin/env bash
echo "helper $*" >>"$HELPER_LOG"
case "$1" in
  ensure-preview)
    [ "${HELPER_FAIL_ENSURE:-0}" = 1 ] && { echo "invalid preview" >&2; exit 2; }
    exit 0
    ;;
  preview-credential)
    case "$3" in
      *-rev-missing) echo "preview not found" >&2; exit 3 ;;
    esac
    printf 'apiVersion: v1\nkind: Config\nclusters: []\n'
    exit 0
    ;;
  remove-preview)
    exit 0
    ;;
  copy-data)
    case "$3" in
      *-rev-refused) echo "ERROR: does not allow copies" >&2; exit 3 ;;
      *-rev-broken) echo "ERROR: disk full" >&2; exit 1 ;;
    esac
    echo '{"copied_at":"2026-12-30T10:00:00Z","kept":false}'
    exit 0
    ;;
  image-import)
    cat >/dev/null
    exit 0
    ;;
  image-pull)
    exit 0
    ;;
  welcome-refresh)
    printf 'Deployed apps:\n'
    exit 0
    ;;
esac
exit 1
EOF
: >"$workdir/helper.log"

# The check:unit shell runner has no system python3; build one from nixpkgs.
if command -v python3 >/dev/null 2>&1; then
  PYTHON="python3"
else
  PYTHON="$(nix --extra-experimental-features 'nix-command flakes' build --impure --no-link --print-out-paths nixpkgs#python3 2>/dev/null)/bin/python3"
fi
[ -x "$PYTHON" ] || [ -n "$(command -v "$PYTHON" 2>/dev/null || true)" ] || fail "python3 is required (or nixpkgs#python3 via nix)"

# Pick two free ports.
read -r port previews_port < <("$PYTHON" - <<'PY'
import socket
a, b = socket.socket(), socket.socket()
for s in (a, b):
    s.bind(("127.0.0.1", 0))
print(a.getsockname()[1], b.getsockname()[1])
PY
)

HELPER_LOG="$workdir/helper.log"
export HELPER_LOG

PUSH_PROVISION_TOKENS_FILE="$workdir/tokens.json" \
PUSH_PROVISION_HELPER="$workdir/helper.sh" \
PUSH_PROVISION_HOST=127.0.0.1 \
PUSH_PROVISION_PORT="$port" \
PUSH_PROVISION_PREVIEWS_PORT="$previews_port" \
PUSH_PRIVILEGED_APPS="root more" \
PUSH_PROVISION_MAX_UPLOAD=1048576 \
"$PYTHON" "$SERVER" >"$workdir/server.out" 2>"$workdir/server.err" &
server_pid=$!

for _ in $(seq 1 50); do
  if curl -fsS "http://127.0.0.1:${port}/healthz" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done
curl -fsS "http://127.0.0.1:${port}/healthz" >/dev/null || fail "server did not start: $(cat "$workdir/server.err")"
echo "ok: health endpoint responds"

api() {
  local token="$1" path="$2" body="${3:-}"
  curl -sS -o "$workdir/body" -w '%{http_code}' -X POST \
    -H "Authorization: Bearer ${token}" -H 'Content-Type: application/json' \
    ${body:+--data "$body"} "http://127.0.0.1:${port}${path}"
}

code="$(api wrong-token /v1/preview/ensure '{"app":"example","preview":"example-rev-a"}')"
[ "$code" = "401" ] || fail "invalid token should be 401, got $code"
echo "ok: invalid token is rejected"

code="$(api token-example-123456 /v1/preview/ensure '{"app":"other","preview":"other-rev-a"}')"
[ "$code" = "403" ] || fail "token for another app should be 403, got $code"
echo "ok: a token cannot act for another app"

code="$(api token-example-123456 /v1/preview/ensure '{"app":"example","preview":"other-rev-a"}')"
[ "$code" = "400" ] || fail "foreign preview name should be 400, got $code"
echo "ok: preview names are scoped to the token's app"

code="$(api token-example-123456 /v1/preview/ensure '{"app":"example","preview":"example-rev-feature"}')"
[ "$code" = "200" ] || fail "ensure should succeed, got $code: $(cat "$workdir/body")"
jq -e '.kubeconfig | contains("kind: Config")' "$workdir/body" >/dev/null || fail "ensure should return a kubeconfig"
grep -q 'helper ensure-preview example example-rev-feature' "$workdir/helper.log" || fail "ensure-preview helper not called"
grep -q 'helper preview-credential example example-rev-feature' "$workdir/helper.log" || fail "preview-credential helper not called"
echo "ok: ensure provisions the preview and returns a scoped kubeconfig"

code="$(api token-example-123456 /v1/preview/credential '{"app":"example","preview":"example-rev-missing"}')"
[ "$code" = "404" ] || fail "missing preview credential should be 404, got $code"
echo "ok: credential for a missing preview is 404"

code="$(api token-example-123456 /v1/preview/data '{"app":"example","preview":"example-rev-feature"}')"
[ "$code" = "200" ] && [ "$(jq -r .copied_at "$workdir/body")" = "2026-12-30T10:00:00Z" ] || fail "a copy should succeed, got $code"
code="$(api token-example-123456 /v1/preview/data '{"app":"example","preview":"example-rev-feature","fresh":true}')"
[ "$code" = "200" ] || fail "a fresh copy should succeed, got $code"
[ "$(grep copy-data "$workdir/helper.log")" = $'helper copy-data example example-rev-feature\nhelper copy-data example example-rev-feature --fresh' ] \
  || fail "copy-data helper not called as asked: $(cat "$workdir/helper.log")"
[ "$(api token-example-123456 /v1/preview/data '{"app":"example","preview":"other-rev-a"}')" = "400" ] || fail "data for another app's preview should be 400"
[ "$(api token-example-123456 /v1/preview/data '{"app":"example","preview":"example-rev-a","fresh":"--fresh"}')" = "400" ] || fail "fresh should be a boolean"
[ "$(api token-example-123456 /v1/preview/data '{"app":"example","preview":"example-rev-refused"}')" = "409" ] || fail "an app without copies should be 409"
[ "$(api token-example-123456 /v1/preview/data '{"app":"example","preview":"example-rev-broken"}')" = "500" ] || fail "a failed copy should be 500"
echo "ok: a preview gets a copy of its own app's data only"

code="$(api token-example-123456 /v1/preview/remove '{"app":"example","preview":"example-rev-feature"}')"
[ "$code" = "200" ] || fail "remove should succeed, got $code"
grep -q 'helper remove-preview example example-rev-feature' "$workdir/helper.log" || fail "remove-preview helper not called"
echo "ok: preview removal goes through the helper"

code="$(api token-example-123456 /v1/images/pull '{"app":"example","image":"docker.io/library/nginx:latest","platform":"linux/amd64"}')"
[ "$code" = "200" ] || fail "allowed image pull should succeed, got $code"
grep -q 'helper image-pull docker.io/library/nginx:latest linux/amd64' "$workdir/helper.log" || fail "image-pull helper not called"
echo "ok: privileged image pull works for allowlisted images"

code="$(api token-example-123456 /v1/welcome/refresh '{"app":"example"}')"
[ "$code" = "200" ] || fail "welcome refresh should succeed, got $code"
jq -e '.issue | contains("Deployed apps")' "$workdir/body" >/dev/null || fail "welcome refresh should return the issue"
echo "ok: welcome refresh returns the banner"

# The port for a proxy on the internet knows previews and nothing else.
public() {
  local token="$1" path="$2" body="$3"
  curl -sS -D "$workdir/headers" -o "$workdir/body" -w '%{http_code}' -X POST \
    -H "Authorization: Bearer ${token}" -H 'Content-Type: application/json' \
    --data "$body" "http://127.0.0.1:${previews_port}${path}"
}

: >"$workdir/helper.log"
for path in /v1/images/pull /v1/images/import /v1/welcome/refresh /v1/apps /v1/preview/other /; do
  code="$(public token-example-123456 "$path" '{"app":"example","image":"x","platform":"linux/amd64"}')"
  [ "$code" = "404" ] || fail "$path should be 404 on the port for previews, got $code"
done
[ "$(public wrong-token /v1/preview/ensure '{"app":"example","preview":"example-rev-a"}')" = "401" ] || fail "an invalid token should be 401 on the port for previews"
grep -qi '^connection: close' "$workdir/headers" || fail "a refused request should end its connection: its body is not read"
[ "$(public 'tökén' /v1/preview/ensure '{"app":"example","preview":"example-rev-a"}')" = "401" ] || fail "a token that is not ASCII should be 401"
[ "$(public token-example-123456 /v1/preview/ensure '{"app":"example","preview":"other-rev-a"}')" = "400" ] || fail "another app's preview should be 400 on the port for previews"
[ "$(public token-root-123456 /v1/preview/ensure '{"app":"root","preview":"root-rev-a"}')" = "403" ] || fail "a privileged app should be 403 on the port for previews"
[ ! -s "$workdir/helper.log" ] || fail "a refused request reached the helper: $(cat "$workdir/helper.log")"
[ "$(api token-root-123456 /v1/preview/ensure '{"app":"root","preview":"root-rev-a"}')" = "200" ] || fail "a privileged app should still work on the first port"
for path in ensure credential data remove; do
  code="$(public token-example-123456 "/v1/preview/$path" '{"app":"example","preview":"example-rev-a"}')"
  [ "$code" = "200" ] || fail "$path should succeed on the port for previews, got $code: $(cat "$workdir/body")"
done
echo "ok: the port for previews answers only those, and never for a privileged app"

# Image uploads are checked against the token's app before reaching k3s.
mkdir -p "$workdir/tar/example" "$workdir/tar/other"
printf 'FROM scratch\n' >"$workdir/tar/example/Dockerfile"
printf 'FROM scratch\n' >"$workdir/tar/other/Dockerfile"
"$PYTHON" - "$workdir" <<'PY'
import io, json, sys, tarfile, os
root = sys.argv[1]
def make(path, tag, files):
    with tarfile.open(path, "w") as tar:
        manifest = [{"Config": "config.json", "RepoTags": [tag], "Layers": []}]
        for name, data in [("manifest.json", json.dumps(manifest).encode()), *files]:
            info = tarfile.TarInfo(name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
make(os.path.join(root, "own.tar"), "registry.example/push/example:abc123", [])
make(os.path.join(root, "prev.tar"), "registry.example/push/example-rev-feature/frontend:abc123", [])
make(os.path.join(root, "foreign.tar"), "registry.example/other/other:abc123", [])
make(os.path.join(root, "foreign-segment.tar"), "registry.example/push/other/example:abc123", [])
PY

upload() {
  local file="$1"
  curl -sS -o "$workdir/body" -w '%{http_code}' -X POST \
    -H "Authorization: Bearer token-example-123456" \
    -H 'Content-Type: application/octet-stream' \
    --data-binary "@${file}" "http://127.0.0.1:${port}/v1/images/import"
}

: >"$workdir/helper.log"
code="$(upload "$workdir/own.tar")"
[ "$code" = "200" ] || fail "app's own image import should succeed, got $code: $(cat "$workdir/body")"
grep -q 'helper image-import' "$workdir/helper.log" || fail "image-import helper not called"
echo "ok: app-owned image tar is imported"

code="$(upload "$workdir/prev.tar")"
[ "$code" = "200" ] || fail "preview component image import should succeed, got $code: $(cat "$workdir/body")"
echo "ok: preview component image tar is imported"

: >"$workdir/helper.log"
code="$(upload "$workdir/foreign.tar")"
[ "$code" = "400" ] || fail "foreign image tar should be rejected, got $code"
grep -q 'does not belong to app' "$workdir/body" || fail "rejection should explain ownership"
if grep -q 'helper image-import' "$workdir/helper.log"; then
  fail "foreign image must not reach image-import"
fi
echo "ok: another app's image tar is rejected before import"

: >"$workdir/helper.log"
code="$(upload "$workdir/foreign-segment.tar")"
[ "$code" = "400" ] || fail "foreign repository ending in the app name should be rejected, got $code"
grep -q 'does not belong to app' "$workdir/body" || fail "rejection should explain ownership"
if grep -q 'helper image-import' "$workdir/helper.log"; then
  fail "foreign repository path must not reach image-import"
fi
echo "ok: repository path outside the app's registry prefix is rejected"

echo "All provision-server tests passed."
