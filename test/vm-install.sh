#!/usr/bin/env bash
# Boot a stock Ubuntu cloud image with the user data generated from a vm.nix
# and a local copy of the apt repository, wait for the install, and check it over
# HTTPS before and after a reboot.
# Needs KVM and network access.
# Usage: test/vm-install.sh <vm.nix> [HTTPS path to check]
#   KEEP_VM=1       leave the VM running
#   VM_ANSWERS      lines of NAME=value for secrets the file asks for
#   VM_IMAGE_URL    another cloud image (default: Ubuntu 26.04 amd64)
#   VM_USER         the image's login user (default: ubuntu)
#   VM_MEMORY_MB    default 4096
set -euo pipefail

if [ -z "${VM_INSTALL_SHELL:-}" ]; then
  exec env VM_INSTALL_SHELL=1 nix shell nixpkgs#qemu nixpkgs#cloud-utils nixpkgs#jq nixpkgs#curl nixpkgs#openssh nixpkgs#python3 nixpkgs#gnupg \
    -c bash "$0" "$@"
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
vm_nix="$1"
path="${2:-/}"
image_url="${VM_IMAGE_URL:-https://cloud-images.ubuntu.com/releases/resolute/release/ubuntu-26.04-server-cloudimg-amd64.img}"
# Outside the repository: evaluating a flake by path copies the whole tree.
state="${XDG_CACHE_HOME:-$HOME/.cache}/push-vm-install"
ssh_port="${VM_SSH_PORT:-2298}"
https_port="${VM_HTTPS_PORT:-8453}"

mkdir -p "$state"
stop_vm() {
  for pid in qemu http; do
    [ -f "$state/$pid.pid" ] || continue
    kill "$(cat "$state/$pid.pid")" 2>/dev/null || true
    rm -f "$state/$pid.pid"
  done
  sleep 2
}
stop_vm
[ -n "${KEEP_VM:-}" ] || trap stop_vm EXIT

image="$state/$(basename "$image_url")"
[ -f "$image" ] || { curl -fL -o "$image.part" "$image_url" && mv "$image.part" "$image"; }
[ -f "$state/key" ] || ssh-keygen -q -t ed25519 -N '' -f "$state/key"

# The VM installs from this host, which it reaches as 10.0.2.2, with a key made
# for the test. vm-files.sh wants the keyring next to vm.nix.
http_port="${VM_HTTP_PORT:-8454}"
echo "http://10.0.2.2:$http_port" >"$state/base-url"
if [ ! -f "$state/apt.sec" ]; then
  bash "$ROOT/test/vm-key.sh" "$state/apt.sec" "$state/vm-keyring.gpg"
fi
cp "$vm_nix" "$state/vm.nix"
rm -rf "$state/files"
SLOPKIT_RELEASE_KEY="$state/apt.sec" SLOPKIT_VM_BASE_URL="$(cat "$state/base-url")" \
  bash "$ROOT/ci/vm-files.sh" "$state/vm.nix" "$state/files"
python3 -m http.server "$http_port" --bind 127.0.0.1 --directory "$state/files" >"$state/http.log" 2>&1 &
echo $! >"$state/http.pid"

# The VM has no public address, so it answers on loopback with its own CA.
{
  while IFS= read -r line; do
    printf '%s\n' "$line"
    if [ "$line" = "write_files:" ]; then
      printf "  - {path: /etc/slopkit/tls, permissions: '0600', content: internal}\n"
    fi
  done < <(VM_ANSWERS="${VM_ANSWERS:-}" awk '
    BEGIN {
      value["host"] = "127.0.0.1"
      n = split(ENVIRON["VM_ANSWERS"], lines, "\n")
      for (i = 1; i <= n; i++) { at = index(lines[i], "="); value[substr(lines[i], 1, at - 1)] = substr(lines[i], at + 1) }
    }
    /^  - path: \/etc\/slopkit\// { name = $3; sub(".*/", "", name) }
    /^    content: ""$/ { if (name in value) { gsub("\047", "\047\047", value[name]); $0 = "    content: \047" value[name] "\047" } }
    { print }' "$state/files/cloud-init.yaml")
  printf 'ssh_authorized_keys:\n  - %s\n' "$(cat "$state/key.pub")"
} >"$state/user-data"
printf 'instance-id: vm-install\n' >"$state/meta-data"
cloud-localds "$state/seed.img" "$state/user-data" "$state/meta-data"
rm -f "$state/disk.qcow2"
qemu-img create -q -f qcow2 -b "$image" -F qcow2 "$state/disk.qcow2" 30G

started=$SECONDS
qemu-system-x86_64 -enable-kvm -cpu host -smp 2 -m "${VM_MEMORY_MB:-4096}" \
  -drive "file=$state/disk.qcow2,if=virtio" -drive "file=$state/seed.img,if=virtio,format=raw" \
  -nic "user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:$ssh_port-:22,hostfwd=tcp:127.0.0.1:$https_port-:443" \
  -display none -serial "file:$state/serial.log" -daemonize -pidfile "$state/qemu.pid"

vm() {
  ssh -q -i "$state/key" -p "$ssh_port" -o ConnectTimeout=5 -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null "${VM_USER:-ubuntu}@127.0.0.1" "$@"
}
fail() {
  echo "FAIL: $*" >&2
  vm 'sudo tail -n 40 /var/log/cloud-init-output.log; systemctl --no-pager --failed; sudo journalctl --no-pager -n 40 -u "slopkit-*"' >&2 || true
  exit 1
}
# When each running service started. Not the update job: it comes and goes.
running() { vm 'systemctl show -P ActiveEnterTimestampMonotonic "slopkit-*.service" | grep "[1-9]" | sort'; }
answers_https() {
  for _ in $(seq 1 60); do
    curl -kfsS -o /dev/null --max-time 5 "https://127.0.0.1:$https_port$path" 2>/dev/null && return
    sleep 2
  done
  return 1
}

for _ in $(seq 1 60); do vm true && break; sleep 2; done
vm 'cloud-init status --wait >/dev/null' || true
status="$(vm cloud-init status || true)"
[ "$status" = "status: done" ] || fail "cloud-init: $status"
answers_https || fail "https $path does not answer"
echo "ok: installed and answering after $((SECONDS - started))s"
vm 'sudo cat /etc/slopkit/motd'

before="$(running)"
vm 'sudo slopkit-install' >/dev/null || fail "running the installer again"
after="$(running)"
[ "$after" = "$before" ] || fail "a second install restarted something: $before, then $after"
answers_https || fail "https $path does not answer after a second install"
echo "ok: a second install changes nothing"

vm 'sudo systemctl reboot' || true
sleep 10
answers_https || fail "https $path does not answer after a reboot"
echo "ok: back after a reboot"
[ -z "${KEEP_VM:-}" ] || echo "VM kept: ssh -i $state/key -p $ssh_port ${VM_USER:-ubuntu}@127.0.0.1"
