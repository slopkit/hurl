# Nix CI cache helpers for GitLab jobs (shared with determinante-nix-image).
# See determinante-nix-image/ci/nix-ci-cache.sh for documentation.

NIX_CI_SUBSTITUTERS="${NIX_CI_SUBSTITUTERS:-https://cache.nixos.org https://install.determinate.systems}"
NIX_CI_TRUSTED_PUBLIC_KEYS="${NIX_CI_TRUSTED_PUBLIC_KEYS:-cache.nixos.org-1:6NCHdD59Z1n63HJi2vW8H+Hxd/wHL9Kiz/EwoPqy1/k= cache.flakehub.com-3:hJuILl5sVK4iKm86JzgdXW12Y2Hwd5G07qKtHTOcDCM=}"

nix_ci_write_conf() {
  local conf_dir="$1"
  mkdir -p "$conf_dir"
  cat > "${conf_dir}/nix.conf" <<EOF
experimental-features = nix-command flakes
sandbox = false
build-users-group =
substitute = true
substituters = ${NIX_CI_SUBSTITUTERS}
extra-trusted-public-keys = ${NIX_CI_TRUSTED_PUBLIC_KEYS}
EOF
  if [ -n "${NIX_CI_EXTRA_CONFIG:-}" ]; then
    printf '%s\n' "$NIX_CI_EXTRA_CONFIG" >> "${conf_dir}/nix.conf"
  fi
}

nix_ci_store_flag() {
  local root="${NIX_CI_STORE_ROOT:?/mnt/nix-ci-store}"
  # Logical store must stay /nix/store (the default) so cache.nixos.org paths match.
  # Physical layout: ${root}/nix/store — do not set store= to a custom path.
  # Substituters/keys go in ${root}/etc/nix/nix.conf and via nix_ci_option_args;
  # they are not valid query params on the local store URI.
  if mkdir -p "${root}/nix/store" "${root}/etc/nix"; then
    nix_ci_write_conf "${root}/etc/nix"
    printf '%s' "--store local?root=${root}"
  fi
}

nix_ci_setup() {
  nix_ci_write_conf "${HOME}/.config/nix"
  unset NIX_CONFIG
  mkdir -p "${HOME}/.cache/nix"
}

nix_ci_verify_substituters() {
  echo "Checking binary cache connectivity..."
  local url
  for url in ${NIX_CI_SUBSTITUTERS}; do
    if nix store ping --store "$url" >/dev/null 2>&1; then
      echo "  OK  $url"
    else
      echo "  FAIL $url" >&2
      return 1
    fi
  done
  echo "Effective Nix config:"
  while IFS= read -r line; do
    case "$line" in
      substituters*|extra-trusted-public-keys*|trusted-public-keys*) printf '%s\n' "$line" ;;
    esac
  done < <(nix show-config 2>/dev/null)
}

nix_ci_option_args() {
  # Emit NUL-delimited args; caller must use: mapfile -d '' -t _opts < <(nix_ci_option_args)
  printf '%s\0' \
    --option substitute true \
    --option substituters "$NIX_CI_SUBSTITUTERS" \
    --option extra-trusted-public-keys "$NIX_CI_TRUSTED_PUBLIC_KEYS"
}

nix_ci() {
  local store
  local -a opts
  store="$(nix_ci_store_flag)" || true
  mapfile -d '' -t opts < <(nix_ci_option_args)
  if [ -n "$store" ]; then
    # shellcheck disable=SC2086
    nix ${store:+$store} "$@" "${opts[@]}"
  else
    nix "$@" "${opts[@]}"
  fi
}

nix_ci_build() {
  nix_ci build "$@" --accept-flake-config --print-build-logs
}

# Resolve a nix build result symlink to a filesystem path.
# Chroot PVC stores keep logical /nix/store paths under ${NIX_CI_STORE_ROOT}/nix/store.
nix_ci_result_path() {
  local ref="${1:-result}"
  local root="${NIX_CI_STORE_ROOT:-}"
  local store_path physical

  store_path="$(readlink "$ref")" || return 1
  case "$store_path" in
    /nix/store/*)
      if [ -n "$root" ]; then
        physical="${root}/nix${store_path}"
        if [ -e "$physical" ]; then
          printf '%s' "$physical"
          return 0
        fi
      fi
      if [ -e "$store_path" ]; then
        printf '%s' "$store_path"
        return 0
      fi
      ;;
  esac

  readlink -f "$ref"
}
