# Nix CI helpers for the omega shell runner (native /nix/store).
# Build jobs use tags: [nix]. Deploy jobs use tags: [nix, k8s].

NIX_CI_SUBSTITUTERS="${NIX_CI_SUBSTITUTERS:-https://cache.nixos.org}"

nix_ci_setup() {
  mkdir -p "${HOME}/.config/nix" "${HOME}/.cache/nix"
  cat > "${HOME}/.config/nix/nix.conf" <<EOF
experimental-features = nix-command flakes
substituters = ${NIX_CI_SUBSTITUTERS}
EOF
  if [ -n "${CI_JOB_TOKEN:-}" ] && [ -n "${CI_SERVER_HOST:-}" ]; then
    printf 'access-tokens = %s=%s\n' "$CI_SERVER_HOST" "$CI_JOB_TOKEN" >> "${HOME}/.config/nix/nix.conf"
  fi
  unset NIX_CONFIG
  export NIX_CI_RESULT="${CI_PROJECT_DIR:-$PWD}/result"
  export NIX_CI_ARTIFACT="${CI_PROJECT_DIR:-$PWD}/artifact"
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
