#!/usr/bin/env bash
# Boot an app with `postgres.enable` on a stock VM and check that its data
# outlives restarts, a reboot and updates, and that a setup for another major
# version of Postgres leaves it alone. Needs KVM and network access.
# Usage: test/vm-postgres.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
state="${XDG_CACHE_HOME:-$HOME/.cache}/push-vm-install"
trap 'kill "$(cat "$state/qemu.pid")" "$(cat "$state/http.pid")"; rm -f "$state"/*.pid' EXIT

# This alone covers a second setup and a reboot: the app answers only when it is
# connected to the database.
KEEP_VM=1 bash "$ROOT/test/vm-install.sh" "$ROOT/test/fixtures/vm-postgres.nix" /

ssh -q -i "$state/key" -p "${VM_SSH_PORT:-2298}" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  "${VM_USER:-ubuntu}@127.0.0.1" 'cat >/tmp/t && sudo bash /tmp/t' <<'VM'
set -euo pipefail
fail() { echo "FAIL: $*" >&2; journalctl --no-pager -n 30 -u slopkit-postgres -u slopkit-api >&2; exit 1; }
sql() { podman exec slopkit-postgres psql -qtA -U my_data -d my_data -c "$1"; }
app() { curl -fsS -m 3 http://127.0.0.1:20080/ >/dev/null 2>&1; }
answers() { for _ in $(seq 40); do app && return; sleep 1; done; return 1; }

if ss -Hltn 'sport = :5432' | grep -q .; then fail "the database has a port on the VM"; fi
sql "create table kept (word text); insert into kept values ('still here')"
systemctl restart slopkit-postgres
[ "$(sql 'select word from kept')" = "still here" ] || fail "a restart lost the data"
answers || fail "the app did not find the database again"
echo "ok: a restart of the database keeps the data, and the app comes back"

slopkit-update >/dev/null || fail "the update"
[ "$(sql 'select word from kept')" = "still here" ] || fail "the update lost the data"
echo "ok: updates keep the data"

sed -i 's|"$data/18"|"$data/19"|' /usr/sbin/slopkit-install
if slopkit-install >/tmp/out 2>&1; then fail "a setup for another major version went through"; fi
grep -q "move its data first" /tmp/out || fail "it does not say why: $(cat /tmp/out)"
answers || fail "the refused setup stopped the app"
echo "ok: a setup for another major version is refused and the app keeps running"
VM
