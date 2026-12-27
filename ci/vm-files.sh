#!/usr/bin/env bash
# Write the files that run an app on one VM: the install script, cloud-init
# user data, cloud templates, and under apt/ the signed repository with the
# package they install and update from.
# Usage: vm-files.sh <vm.nix> <output directory>
#   SLOPKIT_RELEASE_KEY      file with the gpg secret key that signs the repository,
#                        without a passphrase. Its public key must be in
#                        vm-keyring.gpg next to vm.nix. Without it a throwaway
#                        key signs, which is refused on the default branch in CI.
#   SLOPKIT_VM_VERSION   package version (default: the UTC time)
#   SLOPKIT_VM_BASE_URL  overrides app.vm.baseUrl, for tests
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "Usage: vm-files.sh <vm.nix> <output directory>" >&2
  exit 2
fi

if [ -z "${VM_FILES_SHELL:-}" ]; then
  exec env VM_FILES_SHELL=1 nix --extra-experimental-features 'nix-command flakes' \
    shell nixpkgs#apt nixpkgs#dpkg nixpkgs#gnupg nixpkgs#jq -c bash "$0" "$@"
fi

vm_nix="$(realpath "$1")"
out="$(realpath -m "$2")"
flake="${PUSH_FLAKE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
version="${SLOPKIT_VM_VERSION:-$(date -u +%Y%m%d.%H%M%S)}"
work="$(mktemp -d)"
# Not the caller's keyring. In /tmp, because gpg-agent needs a short path.
GNUPGHOME="$(mktemp -d /tmp/vm-files.XXXXXX)"
export GNUPGHOME
trap 'gpgconf --kill gpg-agent; rm -rf "$work" "$GNUPGHOME"' EXIT

# A checkout goes in as its git tree: `path:` would copy untracked VM images.
if [ -e "$flake/.git" ]; then
  flake="git+file://${flake}?shallow=1"
fi

PUSH_VM_NIX="$vm_nix" nix --extra-experimental-features 'nix-command flakes' \
  eval --impure --json --expr "
    let
      flake = builtins.getFlake \"${flake}\";
      url = builtins.getEnv \"SLOPKIT_VM_BASE_URL\";
      vm = flake.lib.x86_64-linux.mkVmFiles {
        deployNix = builtins.getEnv \"PUSH_VM_NIX\";
        extraModules = if url == \"\" then [ ] else [
          ({ lib, ... }: { app.vm.baseUrl = lib.mkForce url; })
        ];
      };
    in { inherit (vm) files package; }" >"$work/vm.json"

if [ -n "${SLOPKIT_RELEASE_KEY:-}" ]; then
  gpg --batch --quiet --import "$SLOPKIT_RELEASE_KEY"
  keyring="$(dirname "$vm_nix")/vm-keyring.gpg"
elif [ -n "${CI_DEFAULT_BRANCH:-}" ] && [ "${CI_COMMIT_BRANCH:-}" = "$CI_DEFAULT_BRANCH" ]; then
  echo "ERROR: SLOPKIT_RELEASE_KEY is not set: VMs refuse a package signed with another key" >&2
  exit 1
else
  echo "SLOPKIT_RELEASE_KEY is not set: signing with a throwaway key" >&2
  gpg --batch --quiet --passphrase '' --quick-generate-key throwaway ed25519 sign never
  keyring="$work/keyring.gpg"
  gpg --export >"$keyring"
fi

# write SET DIRECTORY: the files of one attribute set, with the markers filled.
write() {
  local name
  while IFS= read -r name; do
    mkdir -p "$2/$(dirname "$name")"
    jq -jr --arg name "$name" --arg set "$1" --arg version "$version" --arg keyring "$(base64 -w0 <"$keyring")" \
      '.[$set][$name] | gsub("@@VERSION@@"; $version) | gsub("@@KEYRING@@"; $keyring)' \
      "$work/vm.json" >"$2/$name"
    if [ "$(head -c 2 "$2/$name")" = "#!" ]; then chmod 0755 "$2/$name"; fi
  done < <(jq -r --arg set "$1" '.[$set] | keys[]' "$work/vm.json")
}

write package "$work/package"
write files "$out"

rm -rf "$out/apt"
mkdir "$out/apt"
dpkg-deb --root-owner-group --build "$work/package" "$out/apt" >/dev/null
cd "$out/apt"
apt-ftparchive packages . >Packages
apt-ftparchive -o APT::FTPArchive::Release::Origin=SlopKit release . >"$work/Release"
gpg --batch --quiet --clearsign -o InRelease "$work/Release"
gpgv --quiet --keyring "$keyring" InRelease 2>"$work/gpgv.log" || {
  cat "$work/gpgv.log" >&2
  echo "ERROR: $keyring does not have the public key of SLOPKIT_RELEASE_KEY" >&2
  exit 1
}
