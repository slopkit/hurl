#!/usr/bin/env bash
# Unit tests for static S3 upload: direct from the runner, pod fallback.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=ci/populate-static-s3.sh
. "$ROOT/ci/populate-static-s3.sh"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_eq() {
  local label="$1" got="$2" want="$3"
  if [ "$got" != "$want" ]; then
    fail "$label: got $(printf %q "$got") want $(printf %q "$want")"
  fi
  echo "ok: $label"
}

assert_eq "cluster DNS rewrites to ClusterIP" \
  "$(static_s3_rewrite_cluster_dns "http://garage.garage.svc:3900" "10.43.0.10")" \
  "http://10.43.0.10:3900"

assert_eq "cluster.local DNS rewrites to ClusterIP" \
  "$(static_s3_rewrite_cluster_dns "http://garage.garage.svc.cluster.local:3900" "10.43.0.10")" \
  "http://10.43.0.10:3900"

assert_eq "public endpoint is unchanged" \
  "$(static_s3_rewrite_cluster_dns "https://static.techtailors.net" "10.43.0.10")" \
  "https://static.techtailors.net"

got="$(PUSH_S3_ENDPOINT="https://static.techtailors.net" static_s3_runner_endpoint "http://garage.garage.svc:3900")"
assert_eq "PUSH_S3_ENDPOINT wins over cluster DNS" "$got" "https://static.techtailors.net"

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT
mkdir -p "$WORKDIR/app" "$WORKDIR/bin" "$WORKDIR/logs"
printf 'hello\n' >"$WORKDIR/app/index.html"
: >"$WORKDIR/logs/kubectl"
: >"$WORKDIR/logs/rclone"

: >"$WORKDIR/logs/nix"
cat >"$WORKDIR/bin/nix" <<EOF
#!/usr/bin/env bash
echo "nix \$*" >>"$WORKDIR/logs/nix"
echo "unexpected nix \$*" >&2
exit 1
EOF

cat >"$WORKDIR/bin/kubectl" <<EOF
#!/usr/bin/env bash
echo "kubectl \$*" >>"$WORKDIR/logs/kubectl"
args=" \$* "
if [[ "\$args" == *" wait "* ]]; then
  exit 0
fi
if [[ "\$args" == *" port-forward "* ]]; then
  [ "\${NO_FORWARD:-}" != 1 ] || { echo "error: no pod" >&2; exit 1; }
  echo "Forwarding from 127.0.0.1:45678 -> 3900"
  echo \$\$ >"$WORKDIR/forward.pid"
  exec sleep 60
fi
if [[ "\$args" == *" get secret "* ]]; then
  # data values are base64("gk"), base64("sk"), base64(endpoint), base64("garage"), base64("bucket")
  cat <<'JSON'
{"data":{
  "AWS_ACCESS_KEY_ID":"Z2s=",
  "AWS_SECRET_ACCESS_KEY":"c2s=",
  "AWS_ENDPOINT_URL":"aHR0cDovL2dhcmFnZS5nYXJhZ2Uuc3ZjOjM5MDA=",
  "AWS_DEFAULT_REGION":"Z2FyYWdl",
  "BUCKET":"YnVja2V0"
}}
JSON
  exit 0
fi
if [[ "\$args" == *" get svc "* ]] || [[ "\$args" == *" get service "* ]]; then
  printf '%s\n' "10.43.0.10"
  exit 0
fi
if [[ "\$args" == *" run "* ]]; then
  echo run >>"$WORKDIR/logs/kubectl-run"
  exit 0
fi
# The loader pod's /tmp/content is $WORKDIR/pod here.
if [ "\$1" = exec ]; then
  while [ "\$1" != "--" ]; do shift; done
  shift
  args=()
  for arg in "\$@"; do args+=("\${arg//\/tmp\/content/$WORKDIR/pod}"); done
  RCLONE_FAIL= BUCKET=bucket AWS_ENDPOINT_URL=http://garage AWS_ACCESS_KEY_ID=gk AWS_SECRET_ACCESS_KEY=sk \
    PATH="$WORKDIR/bin:\$PATH" exec "\${args[@]}"
fi
if [ "\$1" = cp ]; then
  cp "\$2" "$WORKDIR/pod/\${3#*:/tmp/content/}"
fi
exit 0
EOF

cat >"$WORKDIR/bin/rclone" <<EOF
#!/usr/bin/env bash
echo "rclone \$*" >>"$WORKDIR/logs/rclone"
if [ "\${RCLONE_FAIL:-}" = 1 ]; then
  echo "rclone simulated failure" >&2
  exit 1
fi
exit 0
EOF
# The probe of the cluster's inside: reached, unless a test says otherwise. And
# the request that sets the error page, which the key may make unless NO_OWNER.
cat >"$WORKDIR/bin/curl" <<EOF
#!/usr/bin/env bash
if [[ " \$* " == *"?website"* ]]; then
  echo "curl \$* stdin=\$(cat)" >>"$WORKDIR/logs/website"
  if [ "\${NO_OWNER:-}" = 1 ]; then printf 403; else printf 200; fi
  exit 0
fi
if [[ " \$* " == *"https://s3."* ]]; then
  [ "\${PUBLIC:-}" = 1 ] || exit 6
  echo '<Error><Code>AccessDenied</Code></Error>'
  exit 0
fi
[ "\${UNREACHED:-}" != 1 ]
EOF
chmod +x "$WORKDIR/bin/nix" "$WORKDIR/bin/kubectl" "$WORKDIR/bin/rclone" "$WORKDIR/bin/curl"

export PATH="$WORKDIR/bin:$PATH"
export PUSH_S3_ENDPOINT=""

PATHS_JSON='["index.html"]'
rm -f "$WORKDIR/logs/kubectl-run"
: >"$WORKDIR/logs/nix"
populate_static_s3 "example-static" "example-static" "$WORKDIR/app" "$PATHS_JSON"
if [ -s "$WORKDIR/logs/nix" ]; then
  fail "populate_static_s3 should not nix eval staticPaths"
fi
if [ -f "$WORKDIR/logs/kubectl-run" ]; then
  fail "direct upload should not start an in-cluster rclone pod"
fi
if ! grep -q 'copy' "$WORKDIR/logs/rclone"; then
  fail "direct upload should run rclone copy"
fi
if ! grep -q '10.43.0.10' "$WORKDIR/logs/rclone"; then
  fail "direct upload should target the ClusterIP rewrite of garage.garage.svc"
fi
echo "ok: direct upload uses rclone and skips the loader pod"

rm -f "$WORKDIR/logs/kubectl-run"
: >"$WORKDIR/logs/rclone"
RCLONE_FAIL=1 populate_static_s3 "example-static" "example-static" "$WORKDIR/app" "$PATHS_JSON" \
  || fail "pod fallback should succeed after rclone fails"
if [ ! -f "$WORKDIR/logs/kubectl-run" ]; then
  fail "failed direct upload should fall back to kubectl run (in-cluster rclone)"
fi
echo "ok: rclone failure falls back to in-cluster pod"

# Away from the node (a Check in Pile): through the cluster's API.
rm -f "$WORKDIR/logs/kubectl-run"
: >"$WORKDIR/logs/rclone"
UNREACHED=1 populate_static_s3 "example-static" "example-static" "$WORKDIR/app" "$PATHS_JSON" || fail "upload through the API"
grep -q 'copy .*127.0.0.1:45678' "$WORKDIR/logs/rclone" || fail "the upload did not use the forwarded port"
grep -q 'port-forward -n garage svc/garage :3900' "$WORKDIR/logs/kubectl" || fail "forwarded something else"
[ ! -f "$WORKDIR/logs/kubectl-run" ] || fail "a loader pod started although the API is a way"
if kill -0 "$(cat "$WORKDIR/forward.pid")" 2>/dev/null; then fail "the port-forward still runs"; fi
rm "$WORKDIR/forward.pid"
UNREACHED=1 static_s3_purge_bucket example-static example-static-s3 >/dev/null || fail "purge through the API"
grep -q 'delete dst:bucket .*127.0.0.1:45678' "$WORKDIR/logs/rclone" || fail "the purge did not use the forwarded port"
if kill -0 "$(cat "$WORKDIR/forward.pid")" 2>/dev/null; then fail "the port-forward of the purge still runs"; fi
if UNREACHED=1 RCLONE_FAIL=1 static_s3_purge_bucket example-static example-static-s3 >/dev/null 2>&1; then
  fail "a purge that failed looks fine"
fi
echo "ok: an unreachable ClusterIP is reached through the cluster's API"
rm -f "$WORKDIR/forward.pid"
: >"$WORKDIR/logs/rclone"
UNREACHED=1 PUBLIC=1 PUSH_ROOT_DOMAIN=example.com populate_static_s3 "example-static" "example-static" "$WORKDIR/app" "$PATHS_JSON" >/dev/null \
  || fail "upload at the public address"
UNREACHED=1 PUBLIC=1 PUSH_ROOT_DOMAIN=example.com static_s3_purge_bucket example-static example-static-s3 >/dev/null || fail "purge at the public address"
[ "$(grep -c 'https://s3.example.com' "$WORKDIR/logs/rclone")" = 2 ] || fail "the public address of the storage was not used"
[ ! -e "$WORKDIR/forward.pid" ] || fail "a port-forward started although the public address answers"
echo "ok: a public address of the storage comes first"
: >"$WORKDIR/logs/rclone"
UNREACHED=1 NO_FORWARD=1 populate_static_s3 "example-static" "example-static" "$WORKDIR/app" "$PATHS_JSON" 2>/dev/null \
  || fail "without a port-forward the pod should still upload"
[ "$(grep -c '^rclone copy' "$WORKDIR/logs/rclone")" = 1 ] || fail "rclone tried an address that does not answer"
[ -f "$WORKDIR/logs/kubectl-run" ] || fail "without a port-forward the pod should upload"
echo "ok: without that way the in-cluster pod uploads"

rm -f "$WORKDIR/logs/kubectl-run"
: >"$WORKDIR/logs/rclone"
mkdir -p "$WORKDIR/bin-no-rclone"
ln -sf "$WORKDIR/bin/nix" "$WORKDIR/bin-no-rclone/nix"
ln -sf "$WORKDIR/bin/kubectl" "$WORKDIR/bin-no-rclone/kubectl"
PATH="$WORKDIR/bin-no-rclone:${PATH#"$WORKDIR/bin:"}" \
  populate_static_s3 "example-static" "example-static" "$WORKDIR/app" "$PATHS_JSON" \
  || fail "missing rclone should fall back to the in-cluster pod"
if [ ! -f "$WORKDIR/logs/kubectl-run" ]; then
  fail "missing rclone should fall back to kubectl run"
fi
echo "ok: missing rclone falls back to in-cluster pod"

# rclone's copy commands with the source directory and endpoint cut out.
copies() {
  grep '^rclone copy' "$WORKDIR/logs/rclone" \
    | sed -E "s#$WORKDIR/pod|/[^ ]*/tmp\.[^/ ]+#SRC#; s# --s3-endpoint [^ ]+##"
}
assets_copy='rclone copy SRC/_astro dst:bucket/_astro --ignore-times --header-upload Cache-Control: public, max-age=31536000, immutable'
rest_copy='rclone copy SRC dst:bucket --exclude /_astro/**'

mkdir -p "$WORKDIR/app/_astro"
printf 'body{}\n' >"$WORKDIR/app/_astro/Layout.DXsN-8Ur.css"
ASTRO_PATHS_JSON='["_astro/Layout.DXsN-8Ur.css","index.html"]'

: >"$WORKDIR/logs/rclone"
populate_static_s3 "example-static" "example-static" "$WORKDIR/app" "$ASTRO_PATHS_JSON"
assert_eq "direct upload sends /_astro first, with a long cache" \
  "$(copies)" "$assets_copy"$'\n'"$rest_copy"

rm -rf "$WORKDIR/pod" "$WORKDIR/logs/kubectl-run"
: >"$WORKDIR/logs/rclone"
RCLONE_FAIL=1 populate_static_s3 "example-static" "example-static" "$WORKDIR/app" "$ASTRO_PATHS_JSON"
# The first line is the direct attempt: its failure must not go on to the pages.
assert_eq "failed /_astro upload stops the direct path; the pod uploads /_astro first" \
  "$(copies)" "$assets_copy"$'\n'"$assets_copy"$'\n'"$rest_copy"

rm -rf "$WORKDIR/pod"
: >"$WORKDIR/logs/rclone"
RCLONE_FAIL=1 populate_static_s3 "example-static" "example-static" "$WORKDIR/app" "$PATHS_JSON"
assert_eq "a site without /_astro is one copy on both paths" \
  "$(copies)" "$rest_copy"$'\n'"$rest_copy"

[ ! -f "$WORKDIR/logs/website" ] || fail "a site without 404.html changed the bucket's website"
printf 'not here\n' >"$WORKDIR/app/404.html"
populate_static_s3 "example-static" "example-static" "$WORKDIR/app" '["404.html","index.html"]' >/dev/null
grep -q '<ErrorDocument><Key>404.html</Key></ErrorDocument>.* http://10.43.0.10:3900/bucket?website stdin=user = "gk:sk"$' "$WORKDIR/logs/website" \
  || fail "404.html did not become the error page: $(cat "$WORKDIR/logs/website")"
if sed 's/ stdin=.*//' "$WORKDIR/logs/website" | grep -q 'gk:sk'; then fail "the key is in curl's arguments"; fi
echo "ok: 404.html becomes the error page"
rm "$WORKDIR/logs/website"
said="$(NO_OWNER=1 PUSH_ERROR_PAGE_TRIES=1 populate_static_s3 "example-static" "example-static" "$WORKDIR/app" '["404.html","index.html"]' 2>&1)" \
  || fail "a key without owner must not fail the deploy"
[[ "$said" == *"WARNING: could not make /404.html the error page (HTTP 403)"* ]] || fail "a refused error page is not named"
echo "ok: a refused error page is a warning"

echo "All static S3 upload tests passed."
