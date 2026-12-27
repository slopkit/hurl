#!/usr/bin/env bash
# Feed good and broken releases to a VM and check that slopkit-update installs
# the good ones and goes back from the rest. Boots test/fixtures/vm-container.nix
# with test/vm-install.sh first; needs KVM and network access.
# Usage: test/vm-update.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
state="${XDG_CACHE_HOME:-$HOME/.cache}/push-vm-install"
trap 'kill "$(cat "$state/qemu.pid")" "$(cat "$state/http.pid")"; rm -f "$state"/*.pid' EXIT

KEEP_VM=1 VM_ANSWERS="SMTP_PASSWORD=x" bash "$ROOT/test/vm-install.sh" "$ROOT/test/fixtures/vm-container.nix" /api

ssh -q -i "$state/key" -p "${VM_SSH_PORT:-2298}" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  "${VM_USER:-ubuntu}@127.0.0.1" 'cat >/tmp/t && sudo bash /tmp/t' <<'VM'
set -euo pipefail
fail() { echo "FAIL: $*" >&2; journalctl --no-pager -n 20 -u slopkit-web -u slopkit-cram >&2; exit 1; }
web() { curl -fsS -m 3 http://127.0.0.1:20081/ 2>/dev/null || echo down; }
motd() { /etc/update-motd.d/99-slopkit; }

# The nginx image the unit names now comes from a registry in the VM.
printf '[[registry]]\nprefix="docker.io/library/nginx"\nlocation="localhost:5000/nginx"\ninsecure=true\n[[registry]]\nlocation="localhost:5000"\ninsecure=true\n' \
  >/etc/containers/registries.conf.d/test.conf
podman run -d --name registry -p 127.0.0.1:5000:5000 docker.io/library/registry:2 >/dev/null 2>&1
sleep 2
release() {
  printf 'FROM docker.io/library/caddy:2\nLABEL release=%s\nCMD %s\n' "$1" "$2" \
    | podman build -q -t localhost:5000/nginx:alpine - >/dev/null
  podman push -q localhost:5000/nginx:alpine
  podman untag localhost:5000/nginx:alpine
}
respond() { release "$1" '["caddy","respond","--listen",":80","'"$1"'"]'; }

respond one
slopkit-update >/dev/null || fail "a good release was refused"
[ "$(web)" = one ] || fail "good release: got $(web)"
echo "ok: installs a good release"

for kind in crash hang nostart; do
  case $kind in
    crash) release crash '["sh","-c","sleep 1; exit 1"]' ;;
    hang) release hang '["sleep","infinity"]' ;;
    nostart) release nostart '["/nonexistent"]' ;;
  esac
  if slopkit-update 2>/dev/null; then fail "$kind: not reported"; fi
  [ "$(web)" = one ] || fail "$kind: got $(web)"
  motd | grep -q 'Update problem: slopkit-web: .*went back' || fail "$kind: not shown at login"
  started=$(systemctl show -P ActiveEnterTimestamp slopkit-web)
  slopkit-update 2>/dev/null || :
  [ "$started" = "$(systemctl show -P ActiveEnterTimestamp slopkit-web)" ] || fail "$kind: tried again"
  echo "ok: goes back from a release that does this: $kind"
done

respond two
slopkit-update >/dev/null || fail "the fixed release was refused"
[ "$(web)" = two ] || fail "fixed release: got $(web)"
if motd | grep -q 'Update problem'; then fail "the old problem is still shown"; fi
echo "ok: installs the fixed release"

podman stop registry >/dev/null
if slopkit-update 2>/dev/null; then fail "an unreachable registry was not reported"; fi
[ "$(web)" = two ] || fail "unreachable registry: got $(web)"
echo "ok: keeps running without the registry"

touch /run/reboot-required
motd | grep -q 'sudo reboot' || fail "waiting reboot not shown"
echo "ok: shows a waiting reboot"
VM
