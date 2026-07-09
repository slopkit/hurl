# Nix CI cache helpers for GitLab jobs (shared with determinante-nix-image).
# See determinante-nix-image/ci/nix-ci-cache.sh for documentation.

nix_ci_store_flag() {
  if [ -d "${NIX_CI_STORE_ROOT:?/mnt/nix-ci-store}/store" ] || mkdir -p "${NIX_CI_STORE_ROOT}/store"; then
    printf '%s' "--store local?root=${NIX_CI_STORE_ROOT}&store=${NIX_CI_STORE_ROOT}/store"
  fi
}

nix_ci_setup() {
  export NIX_CONFIG="${NIX_CONFIG:-}
experimental-features = nix-command flakes
sandbox = false
build-users-group =
substituters = https://cache.nixos.org https://install.determinate.systems${NIX_CI_CACHE_S3:+ ${NIX_CI_CACHE_S3}}
trusted-public-keys = cache.nixos.org-1:6NCHdD59Z1n63HJi2vW8H+Hxd/wHL9Kiz/EwoPqy1/k= cache.flakehub.com-3:hJuILl5sVK4iKm86JzgdXW12Y2Hwd5G07qKtHTOcDCM=${NIX_CI_CACHE_PUBLIC_KEY:+ ${NIX_CI_CACHE_PUBLIC_KEY}}
${NIX_CI_EXTRA_CONFIG:-}"
  mkdir -p "${HOME}/.cache/nix"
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

nix_ci_publish() {
  [ -n "${NIX_CI_CACHE_S3:-}" ] || return 0
  local out
  for out in "$@"; do
    [ -e "$out" ] || continue
    echo "Publishing store paths from $out to ${NIX_CI_CACHE_S3} ..."
    nix_ci copy --to "${NIX_CI_CACHE_S3}" "$out"
  done
}
