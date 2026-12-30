#!/usr/bin/env bash
# Unit tests: a deploy logs in to the registry in a file of its own. Two deploys
# of one user at the same time each push with their own login, the logins that
# were there stay usable, and nothing is left behind.
set -euo pipefail

if [ -z "${REGISTRY_LOGIN_TEST_ALONE:-}" ]; then
  exec env -i REGISTRY_LOGIN_TEST_ALONE=1 PATH="$PATH" TMPDIR="${TMPDIR:-/tmp}" bash "${BASH_SOURCE[0]}"
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_eq() {
  [ "$2" = "$3" ] || fail "$1: got $(printf %q "$2") want $(printf %q "$3")"
  echo "ok: $1"
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
mkdir -p "$WORKDIR/bin"

# podman and docker, as far as logins go: they read the same variables, and a
# push is denied unless the login belongs to the project of the image.
cat >"$WORKDIR/bin/podman" <<'EOF_STUB'
#!/usr/bin/env bash
set -euo pipefail
name="$(basename "$0")"
if [ "$name" = docker ]; then
  config="${DOCKER_CONFIG:-$HOME/.docker}/config.json"
elif [ -n "${REGISTRY_AUTH_FILE:-}" ]; then
  config="$REGISTRY_AUTH_FILE"
elif [ -n "${DOCKER_CONFIG:-}" ]; then
  config="$DOCKER_CONFIG/config.json"
else
  config="$XDG_RUNTIME_DIR/containers/auth.json"
fi
case "$1" in
  --version) echo "$name version 1.0" ;;
  login) # login -u <user> --password-stdin <registry>
    cat >/dev/null
    mkdir -p "$(dirname "$config")"
    [ -s "$config" ] || echo '{}' >"$config"
    jq --arg user "$3" --arg registry "$5" '.auths[$registry].auth = $user' "$config" >"$config.$JOB"
    mv "$config.$JOB" "$config"
    # Go on when the other job has logged in as well.
    touch "$SYNC/$JOB"
    for _ in $(seq 100); do
      [ "$(ls "$SYNC" | wc -l)" -lt "$JOBS" ] || exit 0
      sleep 0.1
    done
    echo "the other job never logged in" >&2
    exit 1
    ;;
  build) echo "base images as: $(jq -r '.auths["docker.io"].auth // "nobody"' "$config")" ;;
  push)
    image="${!#}"
    project="${image#*/}"
    user="$(jq -r --arg registry "${image%%/*}" '.auths[$registry].auth // "nobody"' "$config")"
    if [ "$user" != "${project%%/*}" ]; then
      echo "requested access to the resource is denied" >&2
      exit 1
    fi
    echo "pushed $image as $user"
    ;;
esac
EOF_STUB
cp "$WORKDIR/bin/podman" "$WORKDIR/bin/docker"
cat >"$WORKDIR/bin/nix" <<'EOF_STUB'
#!/usr/bin/env bash
if [ "$1" = eval ]; then
  echo '{"name":"app","type":"dockerfile","components":{},"dockerfile":"Dockerfile","staticPaths":[],"staticRoot":"","buildCommand":"","buildPackages":[],"env":{}}'
else
  printf '%s' '{"kind":"List","items":[{"kind":"ConfigMap","metadata":{"name":"app","namespace":"app"}}]}' >"${!#}"
fi
EOF_STUB
# After a failed push deploy.sh tries to import the image: never into a real cluster.
for tool in k3s sudo ssh curl; do
  printf '#!/bin/sh\nexit 1\n' >"$WORKDIR/bin/$tool"
done
printf '#!/bin/sh\nexit 0\n' >"$WORKDIR/bin/kubectl"
chmod +x "$WORKDIR/bin/"*
: >"$WORKDIR/scoped.kubeconfig"

deploy() {
  local job="$1" runtime="$2"
  env PATH="$WORKDIR/bin:$PATH" HOME="$WORKDIR/home" XDG_RUNTIME_DIR="$WORKDIR/run" TMPDIR="$WORKDIR/tmp" \
    JOB="$job" JOBS=2 SYNC="$WORKDIR/sync" CONTAINER_RUNTIME="$runtime" PUSH_FLAKE="$ROOT" PUSH_DEPLOY_KUBECONFIG="$WORKDIR/scoped.kubeconfig" \
    CI_COMMIT_BRANCH=main CI_DEFAULT_BRANCH=main CI_COMMIT_SHA=c0ffee PUSH_PRUNE=off \
    CI_REGISTRY=reg.example.com CI_REGISTRY_IMAGE="reg.example.com/$job" CI_REGISTRY_USER="$job" CI_REGISTRY_PASSWORD=x \
    bash "$ROOT/ci/deploy.sh" "$ROOT/test/fixtures/static-deploy.nix" >"$WORKDIR/$job.log" 2>&1
}

for runtime in podman docker; do
  rm -rf "${WORKDIR:?}/sync" "${WORKDIR:?}/tmp" "${WORKDIR:?}/home" "${WORKDIR:?}/run"
  mkdir -p "$WORKDIR/sync" "$WORKDIR/tmp" "$WORKDIR/home/.docker" "$WORKDIR/run/containers"
  if [ "$runtime" = docker ]; then shared="$WORKDIR/home/.docker/config.json"; else shared="$WORKDIR/run/containers/auth.json"; fi
  echo '{"auths":{"docker.io":{"auth":"hub-user"}}}' >"$shared"
  before="$(cat "$shared")"

  deploy one "$runtime" &
  first=$!
  status=0
  deploy two "$runtime" || status=$?
  wait "$first" || status=$?
  for job in one two; do
    grep -Fqx "pushed reg.example.com/$job/app:c0ffee as $job" "$WORKDIR/$job.log" ||
      fail "$runtime: job $job did not push as itself: $(cat "$WORKDIR/$job.log")"
    grep -Fqx "base images as: hub-user" "$WORKDIR/$job.log" || fail "$runtime: job $job lost the login for Docker Hub"
  done
  [ "$status" = 0 ] || fail "$runtime: a deploy failed: $(cat "$WORKDIR/one.log" "$WORKDIR/two.log")"
  echo "ok: $runtime: two deploys at the same time push with their own logins"
  assert_eq "$runtime: the shared login file is not changed" "$(cat "$shared")" "$before"
  assert_eq "$runtime: no login is left behind" "$(find "$WORKDIR/tmp" -path '*push-registry*')" ""
done

# What the login file holds before the login itself.
config() {
  local runtime="$1" registry="$2"
  shift 2
  env HOME="$WORKDIR/home" TMPDIR="$WORKDIR/tmp" PATH="$WORKDIR/bin:$PATH" "$@" bash -c '
    . "$0"
    use_own_registry_config "$1" "$2"
    stat -c %a "$_REGISTRY_CONFIG_DIR" >&2
    jq -cS . "${REGISTRY_AUTH_FILE:-$DOCKER_CONFIG/config.json}"
    if [ "$1" = docker ]; then ls -A "$DOCKER_CONFIG" | xargs; fi
    remove_own_registry_config
  ' "$ROOT/ci/registry-login.sh" "$runtime" "$registry" 2>"$WORKDIR/err"
}
rm -rf "${WORKDIR:?}/home" "${WORKDIR:?}/run"
mkdir -p "$WORKDIR/home/.config/containers" "$WORKDIR/home/.docker/contexts" "$WORKDIR/run/containers"
echo '{"auths":{"a":{"auth":"runtime"},"empty":{}}}' >"$WORKDIR/run/containers/auth.json"
echo '{"auths":{"a":{"auth":"user"},"b":{"auth":"user"}},"credHelpers":{"a":"x","c":"x","reg":"x"}}' >"$WORKDIR/home/.config/containers/auth.json"
echo '{"auths":{"b":{"auth":"docker"},"d":{"auth":"docker"}},"credsStore":"desktop","currentContext":"far"}' >"$WORKDIR/home/.docker/config.json"
assert_eq "podman: the first file that knows a registry wins" "$(config podman reg XDG_RUNTIME_DIR="$WORKDIR/run")" \
  '{"auths":{"a":{"auth":"runtime"},"b":{"auth":"user"},"d":{"auth":"docker"}},"credHelpers":{"c":"x"}}'
assert_eq "only this user can read the logins" "$(cat "$WORKDIR/err")" 700
echo '{"auths":{"own":{"auth":"own"}}}' >"$WORKDIR/own.json"
assert_eq "podman: REGISTRY_AUTH_FILE is the only source when it is set" \
  "$(config podman reg XDG_RUNTIME_DIR="$WORKDIR/run" REGISTRY_AUTH_FILE="$WORKDIR/own.json")" \
  '{"auths":{"own":{"auth":"own"}},"credHelpers":{}}'
assert_eq "podman: no login file yet" "$(config podman reg REGISTRY_AUTH_FILE="$WORKDIR/none.json")" '{"auths":{},"credHelpers":{}}'
echo broken >"$WORKDIR/own.json"
assert_eq "podman: a broken file does not stop the deploy" "$(config podman reg REGISTRY_AUTH_FILE="$WORKDIR/own.json")" '{"auths":{},"credHelpers":{}}'
grep -Fq "is not a login file" "$WORKDIR/err" || fail "no warning about the broken file"
assert_eq "docker: settings, contexts and the credential store stay, but not for this registry" "$(config docker reg)" \
  '{"auths":{"b":{"auth":"docker"},"d":{"auth":"docker"}},"credHelpers":{"reg":""},"credsStore":"desktop","currentContext":"far"}
config.json contexts'
assert_eq "docker: Docker Hub under its own name" "$(config docker docker.io | head -n 1 | jq -c .credHelpers)" '{"https://index.docker.io/v1/":""}'
[ -d "$WORKDIR/home/.docker/contexts" ] || fail "the cleanup went through a link"
assert_eq "docker: no login file yet" "$(config docker reg DOCKER_CONFIG="$WORKDIR/none")" $'{}\nconfig.json'

echo "All registry-login tests passed."
