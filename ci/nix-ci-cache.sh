# Nix CI helpers for the omega shell runner (native /nix/store).
# Build jobs use tags: [nix]. Deploy jobs use tags: [nix, k8s].
# shellcheck source=lib/ci-env.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/ci-env.sh"

# Write this job's Nix settings to a file of its own and point Nix at it. A shell
# runner's ~/.config/nix/nix.conf is shared by every job on the host and outlives
# them all.
#
# The binary caches stay the host's (/etc/nix/nix.conf) unless
# NIX_CI_SUBSTITUTERS names others: `substituters` replaces the host's list.
nix_ci_setup() {
  local conf token
  nix_ci_remove_shared_conf
  mkdir -p "${HOME}/.cache/nix"
  conf="$(mktemp)"
  echo "experimental-features = nix-command flakes" > "$conf"
  if [ -n "${NIX_CI_SUBSTITUTERS:-}" ]; then
    echo "substituters = ${NIX_CI_SUBSTITUTERS}" >> "$conf"
  fi
  token="$(ci_nix_access_token)"
  if [ -n "$token" ]; then
    printf 'access-tokens = %s\n' "$token" >> "$conf"
  fi
  export NIX_USER_CONF_FILES="$conf"
  unset NIX_CONFIG
  NIX_CI_RESULT="$(ci_project_dir)/result"
  NIX_CI_ARTIFACT="$(ci_project_dir)/artifact"
  export NIX_CI_RESULT NIX_CI_ARTIFACT
}

# Push used to write these settings to the shared nix.conf, which turned the
# host's other caches off for every later job. Delete that file, but only when
# Push wrote every line of it.
nix_ci_remove_shared_conf() {
  local conf="${HOME}/.config/nix/nix.conf"
  [ -n "$(ci_nix_access_token)" ] && [ -f "$conf" ] || return 0
  if ! grep -qvE '^(experimental-features = nix-command flakes|substituters = https://cache\.nixos\.org|access-tokens = [^ ]+)?$' "$conf"; then
    echo "==> removing ${conf}, left by an earlier Push job"
    rm -f "$conf"
  fi
}

nix_ci_ensure_tools() {
  command -v podman >/dev/null \
    && command -v kubectl >/dev/null \
    && command -v regctl >/dev/null \
    && command -v curl >/dev/null \
    && return 0

  local paths pkg
  paths="$(nix build --no-link --print-out-paths \
    nixpkgs#regctl \
    nixpkgs#curl \
    nixpkgs#podman \
    nixpkgs#kubectl \
    nixpkgs#openssh \
    nixpkgs#jq)"
  while IFS= read -r pkg; do
    PATH="${pkg}/bin:${PATH}"
  done <<< "$paths"
  export PATH
}

nix_ci_build() {
  rm -rf result artifact
  echo "==> nix build --out-link result $*"
  nix build --out-link result "$@" --accept-flake-config --print-build-logs -L
  echo "==> nix build finished: $(readlink result)"
  nix_ci_materialize_artifact || return 1
  if [ -f "${NIX_CI_ARTIFACT}" ]; then
    echo "==> artifact ready: ${NIX_CI_ARTIFACT} ($(wc -c <"${NIX_CI_ARTIFACT}" | tr -d ' ') bytes)"
  else
    echo "==> artifact ready: ${NIX_CI_ARTIFACT} (directory)"
  fi
}

nix_ci_result_path() {
  local link="${1:-${NIX_CI_RESULT:?}}"
  local store_path
  store_path="$(readlink "$link")" || return 1
  [ -e "$store_path" ] || {
    echo "ERROR: build output missing: $store_path" >&2
    return 1
  }
  printf '%s' "$store_path"
}

nix_ci_materialize_artifact() {
  local artifact="${NIX_CI_ARTIFACT:?}"
  local physical
  rm -f "$artifact"
  physical="$(nix_ci_result_path)" || return 1
  if [ -f "$physical" ]; then
    cp -f "$physical" "$artifact"
  elif [ -d "$physical" ]; then
    ln -sfn "$physical" "$artifact"
  else
    echo "ERROR: build output is not a file or directory: $physical" >&2
    return 1
  fi
}
