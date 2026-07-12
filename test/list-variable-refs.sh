#!/usr/bin/env bash
# Unit tests for deploy.nix variables.* discovery.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="$ROOT/lib/normalize-deploy.nix"

run() {
  local expr="$1"
  nix eval --impure --json --expr "
    let
      lib = import <nixpkgs/lib>;
      deployLib = import \"$LIB\" { inherit lib; };
    in $expr
  "
}

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$expected" != "$actual" ]; then
    echo "FAIL: $label" >&2
    echo "  expected: $expected" >&2
    echo "  actual:   $actual" >&2
    exit 1
  fi
  echo "ok: $label"
}

GOOD="$ROOT/apps/example/deploy.nix"
assert_eq "example has no variable refs" "[]" "$(run "deployLib.listVariableRefs (/. + \"${GOOD#/}\")")"

GOOD_VARS="$ROOT/test/fixtures/good-deploy.nix"
assert_eq "discovers variable refs" '["MY_SECRET"]' "$(run "deployLib.listVariableRefs (/. + \"${GOOD_VARS#/}\")")"

STATIC="$ROOT/test/fixtures/static-deploy.nix"
assert_eq "plain attrset has no variable refs" "[]" "$(run "deployLib.listVariableRefs (/. + \"${STATIC#/}\")")"

echo "All listVariableRefs tests passed."
