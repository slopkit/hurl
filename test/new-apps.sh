#!/usr/bin/env bash
# New apps for a server that signs its requests (POST /v1/apps): the real service
# and the real helper, with real keys and tokens. Only kubectl is a stand-in.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# The nixpkgs that Push is locked to. A runner has no Python packages.
PYTHON="$(nix --extra-experimental-features 'nix-command flakes' build --no-link --print-out-paths --impure --expr "
  with (builtins.getFlake \"git+file://$ROOT\").inputs.nixpkgs.legacyPackages.\${builtins.currentSystem};
  python3.withPackages (ps: [ ps.pyyaml ps.pyjwt ] ++ ps.pyjwt.optional-dependencies.crypto)")"
export PATH="$PYTHON/bin:$PATH" PYTHONDONTWRITEBYTECODE=1
exec python3 "$ROOT/test/lib/${1:-new_apps_test}.py" "${@:2}"
