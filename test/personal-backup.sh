#!/usr/bin/env bash
# Backups of personal apps, as far as they go without a cluster and a store: what
# is refused, what happens when time runs out, and when old ones are erased. The
# rest is in personal-apps.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PYTHON="$(nix --extra-experimental-features 'nix-command flakes' build --no-link --print-out-paths --inputs-from "$ROOT" nixpkgs#python3)"
export PATH="$PYTHON/bin:$PATH" PYTHONDONTWRITEBYTECODE=1
exec python3 "$ROOT/test/lib/personal_backup.py"
