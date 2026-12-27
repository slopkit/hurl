#!/usr/bin/env bash
# Publish new versions of the Debian package to a VM and check that the daily
# security updates install them, restart only what changed, refuse a repository
# signed with another key, and survive a setup that fails. Boots
# test/fixtures/vm-container.nix with test/vm-install.sh first; needs KVM and
# network access.
# Usage: test/vm-package.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
state="${XDG_CACHE_HOME:-$HOME/.cache}/push-vm-install"
work="$(mktemp -d)"
trap 'kill "$(cat "$state/qemu.pid")" "$(cat "$state/http.pid")"; rm -rf "$state"/*.pid "$work"' EXIT

KEEP_VM=1 VM_ANSWERS="SMTP_PASSWORD=x" bash "$ROOT/test/vm-install.sh" "$ROOT/test/fixtures/vm-container.nix" /api

vm() {
  ssh -q -i "$state/key" -p "${VM_SSH_PORT:-2298}" -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null "${VM_USER:-ubuntu}@127.0.0.1" "$@"
}
fail() {
  echo "FAIL: $*" >&2
  vm 'sudo tail -n 30 /var/log/unattended-upgrades/unattended-upgrades.log /var/log/unattended-upgrades/unattended-upgrades-dpkg.log' >&2 || true
  exit 1
}
started() { vm "systemctl show -P ActiveEnterTimestampMonotonic $1"; }
version() { vm "dpkg-query -W -f '\${Version} \${db:Status-Abbrev}' slopkit-notes"; }
# publish VERSION SED: the fixture with one change, signed with $state's key.
publish() {
  sed "$2" "$ROOT/test/fixtures/vm-container.nix" >"$work/vm.nix"
  [ "$(cat "$work/vm.nix")" != "$(cat "$ROOT/test/fixtures/vm-container.nix")" ] || fail "'$2' changes nothing"
  cp "$state/vm-keyring.gpg" "$work/"
  SLOPKIT_VM_VERSION="$1" SLOPKIT_RELEASE_KEY="${KEY:-$state/apt.sec}" SLOPKIT_VM_BASE_URL="$(cat "$state/base-url")" \
    bash "$ROOT/ci/vm-files.sh" "$work/vm.nix" "$state/files" >/dev/null 2>&1
}
upgrade() { vm 'sudo apt-get update -qq 2>&1; sudo unattended-upgrade 2>&1' || true; }

# Ubuntu restarts services itself after a fix in a library: get that over with.
upgrade >/dev/null
api="$(started slopkit-api)" web="$(started slopkit-web)" secret="$(vm sudo cat /etc/slopkit/secrets/API_TOKEN)"
publish 30000101.1 "s/QUOTE = \"it's\"/QUOTE = \"changed\"/"
upgrade
[ "$(version)" = "30000101.1 ii " ] || fail "not upgraded: $(version)"
vm 'sudo podman inspect slopkit-api' | grep -q 'QUOTE=changed' || fail "the new env value is not used"
[ "$(started slopkit-api)" != "$api" ] || fail "the changed service was not restarted"
[ "$(started slopkit-web)" = "$web" ] || fail "an unchanged service was restarted"
[ "$(vm sudo cat /etc/slopkit/secrets/API_TOKEN)" = "$secret" ] || fail "the secret changed"
echo "ok: security updates install a new setup and restart only what changed"

bash "$ROOT/test/vm-key.sh" "$work/foreign.sec" "$work/foreign.gpg"
mv "$state/vm-keyring.gpg" "$work/real.gpg"
cp "$work/foreign.gpg" "$state/vm-keyring.gpg"
KEY="$work/foreign.sec" publish 30000101.2 "s/QUOTE = \"it's\"/QUOTE = \"foreign\"/"
mv "$work/real.gpg" "$state/vm-keyring.gpg"
upgrade >/dev/null
[ "$(version)" = "30000101.1 ii " ] || fail "installed a package signed with another key"
echo "ok: refuses a repository signed with another key"

# A new version can need an answer nobody gave yet.
publish 30000101.3 's/ API_TOKEN = {/ NEW_KEY = { from = "ask"; description = "A new key"; };&/; s/QUOTE = "it.s"/QUOTE = variables.NEW_KEY/'
upgrade >/dev/null
[ "$(version)" = "30000101.3 ii " ] || fail "a failed setup blocks dpkg: $(version)"
vm sudo /etc/update-motd.d/99-slopkit | grep -q 'sudo slopkit-install' || fail "the failed setup is not shown at login"
[ "$(vm systemctl is-active slopkit-api)" = active ] || fail "the failed setup stopped the app"
vm 'sudo env NEW_KEY=n slopkit-install' >/dev/null || fail "setup with the answer"
if vm sudo /etc/update-motd.d/99-slopkit | grep -q 'did not finish'; then fail "the old problem is still shown"; fi
echo "ok: a setup that fails keeps the app running, is shown at login and can be finished"

vm 'sudo apt-get remove -y -qq slopkit-notes' >/dev/null 2>&1 || fail "removing the package"
[ -z "$(vm 'sudo podman ps -q')" ] || fail "containers still run after the removal"
vm 'sudo podman volume inspect slopkit-api' >/dev/null || fail "the removal deleted data"
vm 'sudo apt-get install -y -qq slopkit-notes' >/dev/null 2>&1 || fail "installing it again"
[ "$(vm systemctl is-active slopkit-api)" = active ] || fail "not running after installing it again"
[ "$(vm sudo cat /etc/slopkit/secrets/API_TOKEN)" = "$secret" ] || fail "the secret is gone"
echo "ok: removing the package keeps data and secrets"
