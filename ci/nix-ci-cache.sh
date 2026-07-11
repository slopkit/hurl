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
  mkdir -p "${NIX_CI_STORE_ROOT:?/mnt/nix-ci-store}"
  export NIX_CI_RESULT="${NIX_CI_STORE_ROOT}/result"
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
  done < <(nix_ci show-config 2>/dev/null)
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
  local root="${NIX_CI_STORE_ROOT:?/mnt/nix-ci-store}"
  rm -f "${root}/result" "${root}/artifact"
  echo "==> nix build --out-link ${root}/result $*"
  nix_ci build --out-link "${root}/result" "$@" --accept-flake-config --print-build-logs -L
  echo "==> nix build finished: $(readlink "${root}/result")"
  nix_ci_materialize_artifact || return 1
  if [ -f "${NIX_CI_ARTIFACT}" ]; then
    echo "==> artifact ready: ${NIX_CI_ARTIFACT} ($(wc -c <"${NIX_CI_ARTIFACT}" | tr -d ' ') bytes)"
  else
    echo "==> artifact ready: ${NIX_CI_ARTIFACT} (directory)"
  fi
}

# Out-links on the PVC point at logical /nix/store paths.
nix_ci_result_path() {
  local link="${1:-${NIX_CI_RESULT:?}}"
  local root="${NIX_CI_STORE_ROOT:?}"
  local store_path base physical

  store_path="$(readlink "$link")" || return 1
  case "$store_path" in
    /nix/store/*) base="${store_path#/nix/store/}" ;;
    *)
      echo "ERROR: unexpected store path $store_path" >&2
      return 1
      ;;
  esac

  for physical in \
    "${root}/nix/store/${base}" \
    "${root}/store/${base}"; do
    if [ -e "$physical" ]; then
      printf '%s' "$physical"
      return 0
    fi
  done

  if [ -e "$store_path" ]; then
    printf '%s' "$store_path"
    return 0
  fi

  echo "ERROR: cannot resolve build output $link ($store_path)" >&2
  return 1
}

# Copy or link the store output to ${NIX_CI_STORE_ROOT}/artifact for push scripts.
nix_ci_materialize_artifact() {
  local root="${NIX_CI_STORE_ROOT:?}"
  local artifact="${root}/artifact"
  local physical

  rm -f "$artifact"
  if ! physical="$(nix_ci_result_path)"; then
    return 1
  fi
  if [ -f "$physical" ]; then
    cp -f "$physical" "$artifact"
  elif [ -d "$physical" ]; then
    ln -sfn "$physical" "$artifact"
  else
    echo "ERROR: build output is not a file or directory: $physical" >&2
    return 1
  fi
  export NIX_CI_ARTIFACT="$artifact"
}
