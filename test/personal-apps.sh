#!/usr/bin/env bash
# No CI job runs this. Run it by hand after a change to server-vm/personal-*.nix or
# server-vm/provisioner/.
# Apps of Personal Organisations on a real k3s in a VM of its own, which needs
# /dev/kvm and nothing of ./test/e2e.sh. Takes about 15 minutes.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[ -w /dev/kvm ] || { echo "skip: no /dev/kvm"; exit 0; }
nix --extra-experimental-features 'nix-command flakes' build --no-link --print-build-logs --impure --expr "
  import $ROOT/test/personal-apps-vm.nix { push = builtins.getFlake \"git+file://$ROOT\"; }"
echo "Personal apps test passed."
