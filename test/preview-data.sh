#!/usr/bin/env bash
# Copies of live data for previews, against a real Postgres 18 and SQLite files
# that are written to meanwhile. Only kubectl is a stand-in.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tool() { nix --extra-experimental-features 'nix-command flakes' build --no-link --print-out-paths --inputs-from "$ROOT" "nixpkgs#$1"; }

# The runner has neither.
PATH="$(tool 'postgresql_18^out')/bin:$(tool python3)/bin:$PATH"
export PATH PYTHONDONTWRITEBYTECODE=1
exec python3 "$ROOT/test/lib/preview_data.py"
