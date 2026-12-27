#!/usr/bin/env bash
# Make a gpg key for a test.
# Usage: test/vm-key.sh <secret key file> <public keyring file>
set -euo pipefail

if [ -z "${VM_KEY_SHELL:-}" ]; then
  exec env VM_KEY_SHELL=1 nix shell nixpkgs#gnupg -c bash "$0" "$@"
fi

GNUPGHOME="$(mktemp -d /tmp/vm-key.XXXXXX)"
export GNUPGHOME
trap 'gpgconf --kill gpg-agent; rm -rf "$GNUPGHOME"' EXIT
gpg --batch --quiet --passphrase '' --quick-generate-key vm-test ed25519 sign never
gpg --batch --armor --export-secret-keys >"$1"
gpg --batch --export >"$2"
