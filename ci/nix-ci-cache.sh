# Nix CI cache helpers for GitLab jobs (shared with determinante-nix-image).
# See determinante-nix-image/ci/nix-ci-cache.sh for documentation.

NIX_CI_SUBSTITUTERS="${NIX_CI_SUBSTITUTERS:-https://cache.nixos.org https://install.determinate.systems}"
NIX_CI_TRUSTED_PUBLIC_KEYS="${NIX_CI_TRUSTED_PUBLIC_KEYS:-cache.nixos.org-1:6NCHdD59Z1n63HJi2vW8H+Hxd/wHL9Kiz/EwoPqy1/k= cache.flakehub.com-3:hJuILl5sVK4iKm86JzgdXW12Y2Hwd5G07qKtHTOcDCM=}"

nix_ci_store_flag() {
  local root="${NIX_CI_STORE_ROOT:?/mnt/nix-ci-store}"
  # Logical store must stay /nix/store (the default) so cache.nixos.org paths match.
  # Physical layout: ${root}/nix/store — do not set store= to a custom path.
  if mkdir -p "${root}/nix/store"; then
    printf '%s' "--store local?root=${root}"
  fi
}

nix_ci_setup() {
  export NIX_CONFIG="${NIX_CONFIG:-}
experimental-features = nix-command flakes
sandbox = false
build-users-group =
substitute = true
substituters = ${NIX_CI_SUBSTITUTERS}
trusted-public-keys = ${NIX_CI_TRUSTED_PUBLIC_KEYS}
${NIX_CI_EXTRA_CONFIG:-}"
  mkdir -p "${HOME}/.cache/nix"
}

nix_ci_verify_substituters() {
  echo "Checking binary cache connectivity..."
  local url
  for url in ${NIX_CI_SUBSTITUTERS}; do
    if curl --fail --silent --head --max-time 15 "$url/nix-cache-info" >/dev/null; then
      echo "  OK  $url"
    else
      echo "  FAIL $url" >&2
      return 1
    fi
  done
}

nix_ci() {
  local store
  store="$(nix_ci_store_flag)" || true
  # shellcheck disable=SC2086
  nix ${store:+$store} "$@"
}

nix_ci_build() {
  nix_ci build "$@" --accept-flake-config --print-build-logs
}
