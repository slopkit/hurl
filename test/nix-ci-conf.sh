#!/usr/bin/env bash
# Unit tests: a CI job keeps its Nix settings in a file of its own, leaves the
# host's binary caches on, and cleans up the shared nix.conf Push used to write.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
export HOME="$WORKDIR/home" TMPDIR="$WORKDIR/tmp"
shared="$HOME/.config/nix/nix.conf"
mkdir -p "$(dirname "$shared")" "$TMPDIR"
export CI_JOB_TOKEN=job-token CI_SERVER_HOST=gitlab.example.com
unset NIX_USER_CONF_FILES NIX_CI_SUBSTITUTERS

# shellcheck source=ci/nix-ci-cache.sh
. "$ROOT/ci/nix-ci-cache.sh"
# shellcheck source=ci/lib/push-clone.sh
. "$ROOT/ci/lib/push-clone.sh"

nix_ci_setup
[ ! -e "$shared" ] || fail "the shared nix.conf was written"
grep -qx 'access-tokens = gitlab.example.com=job-token' "$NIX_USER_CONF_FILES" || fail "no job token"
if grep -q '^substituters' "$NIX_USER_CONF_FILES"; then fail "the host's caches were replaced"; fi
[ "$(stat -c %a "$NIX_USER_CONF_FILES")" = 600 ] || fail "the job token is readable by others"

NIX_CI_SUBSTITUTERS=https://cache.example.com
nix_ci_setup
grep -qx 'substituters = https://cache.example.com' "$NIX_USER_CONF_FILES" || fail "NIX_CI_SUBSTITUTERS was ignored"
unset NIX_CI_SUBSTITUTERS

# The file earlier versions left behind goes away.
printf '%s\n' 'experimental-features = nix-command flakes' 'substituters = https://cache.nixos.org' \
  'access-tokens = gitlab.example.com=old' > "$shared"
nix_ci_setup
[ ! -e "$shared" ] || fail "the file an earlier job left is still there"

# A file with anything else in it is not Push's.
printf '%s\n' 'substituters = https://cache.nixos.org' 'max-jobs = 2' > "$shared"
nix_ci_setup
grep -qx 'max-jobs = 2' "$shared" || fail "someone else's nix.conf was deleted"

# Outside CI nothing in the home directory is touched.
printf 'experimental-features = nix-command flakes\n' > "$shared"
(
  unset CI_JOB_TOKEN
  nix_ci_setup
)
[ -e "$shared" ] || fail "a local run deleted the user's nix.conf"
rm "$shared"

unset NIX_USER_CONF_FILES
push_ensure_nix_access
[ ! -e "$shared" ] || fail "push_ensure_nix_access wrote the shared nix.conf"
grep -qx 'access-tokens = gitlab.example.com=job-token' "$NIX_USER_CONF_FILES" || fail "push_ensure_nix_access gave no token"
before="$NIX_USER_CONF_FILES"
push_ensure_nix_access
[ "$NIX_USER_CONF_FILES" = "$before" ] || fail "an existing job file was replaced"

echo "All nix-ci-conf tests passed."
