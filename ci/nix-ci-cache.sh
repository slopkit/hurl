# Nix CI cache helpers for GitLab jobs (shared with determinante-nix-image).
# See determinante-nix-image/ci/nix-ci-cache.sh for documentation.

NIX_CI_SUBSTITUTERS="${NIX_CI_SUBSTITUTERS:-https://cache.nixos.org https://install.determinate.systems}"
NIX_CI_TRUSTED_PUBLIC_KEYS="${NIX_CI_TRUSTED_PUBLIC_KEYS:-cache.nixos.org-1:6NCHdD59Z1n63HJi2vW8H+Hxd/wHL9Kiz/EwoPqy1/k= cache.flakehub.com-3:hJuILl5sVK4iKm86JzgdXW12Y2Hwd5G07qKtHTOcDCM=}"

nix_ci_urlencode() {
  local s="$1" out="" i c hex
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in
      [a-zA-Z0-9.~_-]) out+="$c" ;;
      ' ') out+='%20' ;;
      *) hex=$(printf '%02X' "'$c"); out+="%${hex}" ;;
    esac
  done
  printf '%s' "$out"
}

nix_ci_write_conf() {
  local conf_dir="$1"
  mkdir -p "$conf_dir"
  cat > "${conf_dir}/nix.conf" <<EOF
experimental-features = nix-command flakes
sandbox = false
build-users-group =
substitute = true
substituters = ${NIX_CI_SUBSTITUTERS}
trusted-public-keys = ${NIX_CI_TRUSTED_PUBLIC_KEYS}
EOF
  if [ -n "${NIX_CI_EXTRA_CONFIG:-}" ]; then
    printf '%s\n' "$NIX_CI_EXTRA_CONFIG" >> "${conf_dir}/nix.conf"
  fi
}

nix_ci_store_flag() {
  local root="${NIX_CI_STORE_ROOT:?/mnt/nix-ci-store}"
  local subs keys
  # Logical store must stay /nix/store (the default) so cache.nixos.org paths match.
  # Physical layout: ${root}/nix/store — do not set store= to a custom path.
  # Embed substituters/keys in the store URL; chroot stores ignore NIX_CONFIG for sig checks.
  subs="$(nix_ci_urlencode "$NIX_CI_SUBSTITUTERS")"
  keys="$(nix_ci_urlencode "$NIX_CI_TRUSTED_PUBLIC_KEYS")"
  if mkdir -p "${root}/nix/store" "${root}/etc/nix"; then
    nix_ci_write_conf "${root}/etc/nix"
    printf '%s' "--store local?root=${root}&substitute=true&substituters=${subs}&trusted-public-keys=${keys}"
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
      substituters*|trusted-public-keys*) printf '%s\n' "$line" ;;
    esac
  done < <(nix show-config 2>/dev/null)
}

nix_ci_option_args() {
  printf '%s\n' \
    --option substitute true \
    --option substituters "$NIX_CI_SUBSTITUTERS" \
    --option trusted-public-keys "$NIX_CI_TRUSTED_PUBLIC_KEYS"
}

nix_ci() {
  local store
  store="$(nix_ci_store_flag)" || true
  # shellcheck disable=SC2086
  nix ${store:+$store} "$@" $(nix_ci_option_args)
}

nix_ci_build() {
  nix_ci build "$@" --accept-flake-config --print-build-logs
}
