#!/usr/bin/env bash
# Operator entry point for the privileged Push provisioner helper.
# The canonical helper lives in server-vm/provisioner/ so the server VM flake
# can install it; this wrapper lets an operator run it from a Push checkout.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec bash "$ROOT/server-vm/provisioner/provision-app.sh" "$@"
