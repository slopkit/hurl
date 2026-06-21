#!/usr/bin/env bash
set -euo pipefail

launch_e2e_zellij() {
  local repo_root="$1"
  shift
  local session="deployer-e2e"
  local layout="$repo_root/test/e2e-layout.kdl"
  local args_file="$repo_root/test/state/e2e-args"

  mkdir -p "$repo_root/test/state"
  if [ $# -gt 0 ]; then
    printf '%s' "$*" > "$args_file"
  else
    : >"$args_file"
  fi

  zellij kill-session "$session" 2>/dev/null || true
  cd "$repo_root"
  zellij -s "$session" -l "$layout"
}
