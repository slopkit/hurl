#!/usr/bin/env bash
# Unit tests: resolve Push from an existing tree or nix flake prefetch.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=ci/lib/push-clone.sh
. "$ROOT/ci/lib/push-clone.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
mkdir -p "$WORKDIR/bin" "$WORKDIR/app" "$WORKDIR/store/ci"
REAL_PATH="$PATH"

cat >"$WORKDIR/store/flake.nix" <<'EOF'
{ }
EOF
cp "$ROOT/ci/gitlab-ci-before.sh" "$WORKDIR/store/ci/gitlab-ci-before.sh"

: >"$WORKDIR/nix-log"
cat >"$WORKDIR/bin/nix" <<EOF
#!/usr/bin/env bash
echo "nix \$*" >>"$WORKDIR/nix-log"
if [ "\$1" = flake ] && [ "\$2" = prefetch ]; then
  printf '%s\n' '{"storePath":"$WORKDIR/store"}'
  exit 0
fi
echo "unexpected nix \$*" >&2
exit 1
EOF
chmod +x "$WORKDIR/bin/nix"
export PATH="$WORKDIR/bin:$PATH"

unset PUSH_FLAKE PUSH_CLONE_DIR PUSH_CLONE_URL PUSH_SHA PUSH_REF PUSH_PROJECT_PATH
unset CI_SERVER_HOST CI_JOB_TOKEN

tree="$(resolve_push_tree "$ROOT")"
[ "$tree" = "$(realpath "$ROOT")" ] || fail "monorepo should resolve to repo root, got $tree"
if [ -s "$WORKDIR/nix-log" ]; then
  fail "monorepo resolve should not prefetch: $(cat "$WORKDIR/nix-log")"
fi
echo "ok: monorepo uses local tree"

unset PUSH_FLAKE PUSH_CLONE_DIR
export PUSH_FLAKE="$WORKDIR/store"
tree="$(resolve_push_tree "$WORKDIR/app")"
[ "$tree" = "$(realpath "$WORKDIR/store")" ] || fail "PUSH_FLAKE should win, got $tree"
if [ -s "$WORKDIR/nix-log" ]; then
  fail "PUSH_FLAKE should not prefetch: $(cat "$WORKDIR/nix-log")"
fi
echo "ok: PUSH_FLAKE skips prefetch"

unset PUSH_FLAKE PUSH_CLONE_DIR
export PUSH_CLONE_URL="$WORKDIR/store"
tree="$(resolve_push_tree "$WORKDIR/app")"
[ "$tree" = "$(realpath "$WORKDIR/store")" ] || fail "local PUSH_CLONE_URL should win, got $tree"
if [ -s "$WORKDIR/nix-log" ]; then
  fail "local PUSH_CLONE_URL should not prefetch: $(cat "$WORKDIR/nix-log")"
fi
echo "ok: local PUSH_CLONE_URL skips prefetch"

unset PUSH_FLAKE PUSH_CLONE_DIR PUSH_CLONE_URL
export CI_SERVER_HOST="gitlab.example.com"
export PUSH_SHA="abc123def"
export PUSH_PROJECT_PATH="slopkit/push"
: >"$WORKDIR/nix-log"
tree="$(resolve_push_tree "$WORKDIR/app")"
[ "$tree" = "$(realpath "$WORKDIR/store")" ] || fail "prefetch should return store path, got $tree"
grep -Fq 'git+https://gitlab.example.com/slopkit/push?rev=abc123def' "$WORKDIR/nix-log" \
  || fail "prefetch URL should use component SHA: $(cat "$WORKDIR/nix-log")"
echo "ok: prefetch uses component SHA"

unset PUSH_FLAKE PUSH_CLONE_DIR PUSH_SHA
export PUSH_REF="main"
: >"$WORKDIR/nix-log"
tree="$(resolve_push_tree "$WORKDIR/app")"
grep -Fq 'git+https://gitlab.example.com/slopkit/push?ref=main' "$WORKDIR/nix-log" \
  || fail "prefetch URL should fall back to ref: $(cat "$WORKDIR/nix-log")"
echo "ok: prefetch falls back to ref when SHA is empty"

url="$(
  unset PUSH_SHA PUSH_REF
  export PUSH_CLONE_URL="https://gitlab.example.com/slopkit/push.git"
  export PUSH_SHA="deadbeef"
  push_flake_installable
)"
[ "$url" = "git+https://gitlab.example.com/slopkit/push.git?rev=deadbeef" ] \
  || fail "https PUSH_CLONE_URL should become git+ URL with rev, got $url"
echo "ok: https PUSH_CLONE_URL becomes git+ installable"

# Consumer tree with only deploy.nix (no flake.nix) still evaluates via PUSH_FLAKE.
mkdir -p "$WORKDIR/static"
cp "$ROOT/apps/example-static/deploy.nix" "$WORKDIR/static/deploy.nix"
name="$(
  PATH="$REAL_PATH"
  nix eval --impure --raw --expr "
    let
      deployLib = import \"${ROOT}/lib/normalize-deploy.nix\" {};
    in (deployLib.listDeployApp (/. + \"${WORKDIR#/}/static/deploy.nix\")).name
  "
)"
[ "$name" = "example-static" ] || fail "flake-less static deploy.nix should evaluate, got $name"
echo "ok: static deploy.nix works without a consumer flake"

echo "All push-clone tests passed."
