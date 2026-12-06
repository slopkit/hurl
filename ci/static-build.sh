#!/usr/bin/env bash
# Build a static site and list what to upload.
# Requires: APP_DIR, STATIC_ROOT, STATIC_PATHS_JSON, BUILD_COMMAND,
# BUILD_PACKAGES_JSON (from validate-deploy-env.sh).

# Runs app.build.command in APP_DIR with app.build.packages on PATH.
static_build_run() {
  [ -n "${BUILD_COMMAND:-}" ] || return 0
  local installables=()
  local pkg
  while read -r pkg; do
    installables+=("nixpkgs#${pkg}")
  done < <(jq -r '.[]' <<<"${BUILD_PACKAGES_JSON:-[]}")

  echo "--- Building static site: ${BUILD_COMMAND} ---"
  if [ "${#installables[@]}" -eq 0 ]; then
    (cd "$APP_DIR" && bash -euo pipefail -c "$BUILD_COMMAND")
  else
    (cd "$APP_DIR" && nix --extra-experimental-features 'nix-command flakes' \
      shell "${installables[@]}" -c bash -euo pipefail -c "$BUILD_COMMAND")
  fi
}

# With app.staticRoot, points the upload at that directory: STATIC_UPLOAD_DIR
# becomes APP_DIR/STATIC_ROOT and STATIC_PATHS_JSON every file below it.
# Without it, uploads app.staticPaths from APP_DIR.
static_build_upload_set() {
  STATIC_UPLOAD_DIR="$APP_DIR"
  if [ -n "${STATIC_ROOT:-}" ]; then
    STATIC_UPLOAD_DIR="$APP_DIR/${STATIC_ROOT%/}"
    if [ ! -d "$STATIC_UPLOAD_DIR" ]; then
      echo "ERROR: app.staticRoot ${STATIC_ROOT} does not exist after the build" >&2
      return 1
    fi
    STATIC_PATHS_JSON="$(cd "$STATIC_UPLOAD_DIR" && find . -type f -printf '%P\n' | LC_ALL=C sort | jq -R . | jq -cs .)"
  fi
  export STATIC_UPLOAD_DIR STATIC_PATHS_JSON
}
