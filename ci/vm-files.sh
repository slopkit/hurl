#!/usr/bin/env bash
# Write the files that run an app on one VM: the install script, cloud-init
# user data and cloud templates.
# Usage: vm-files.sh <vm.nix> <output directory>
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "Usage: vm-files.sh <vm.nix> <output directory>" >&2
  exit 2
fi

vm_nix="$(realpath "$1")"
out="$2"
flake="${PUSH_FLAKE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

# A checkout goes in as its git tree: `path:` would copy untracked VM images.
if [ -e "$flake/.git" ]; then
  flake="git+file://${flake}?shallow=1"
fi

files="$(PUSH_VM_NIX="$vm_nix" nix --extra-experimental-features 'nix-command flakes' \
  eval --impure --json --expr \
  "(builtins.getFlake \"${flake}\").lib.x86_64-linux.mkVmFiles (builtins.getEnv \"PUSH_VM_NIX\")")"

mkdir -p "$out"
while IFS= read -r name; do
  jq -jr --arg name "$name" '.[$name]' <<<"$files" >"$out/$name"
  echo "wrote $out/$name"
done < <(jq -r 'keys[]' <<<"$files")
