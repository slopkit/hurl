#!/usr/bin/env bash
# Unit tests: the files the VM backend generates, and what it refuses.
# test/vm-install.sh boots them in a real VM.
set -euo pipefail

if [ -z "${VM_TEST_SHELL:-}" ]; then
  exec env VM_TEST_SHELL=1 nix shell nixpkgs#dpkg nixpkgs#gnupg nixpkgs#jq -c bash "$0" "$@"
fi

# On the default branch, CI has the real key and refuses a throwaway one.
unset CRAM_RELEASE_KEY CI_DEFAULT_BRANCH CI_COMMIT_BRANCH

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURES="$ROOT/test/fixtures"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_contains() {
  local label="$1" file="$2" needle="$3"
  grep -Fq -- "$needle" "$file" || fail "$label: $file has no: $needle"
  echo "ok: $label"
}

assert_eq() {
  [ "$2" = "$3" ] || fail "$1: got $(printf %q "$2") want $(printf %q "$3")"
  echo "ok: $1"
}

bash "$ROOT/ci/vm-files.sh" "$FIXTURES/vm-container.nix" "$work/container" >/dev/null
bash "$ROOT/ci/vm-files.sh" "$FIXTURES/vm-cram.nix" "$work/cram" >/dev/null

for dir in container cram; do
  dpkg-deb --raw-extract "$work/$dir"/apt/*.deb "$work/$dir/package"
  for script in DEBIAN/postinst DEBIAN/prerm DEBIAN/postrm usr/sbin/slopkit-install usr/sbin/slopkit-update; do
    sh -n "$work/$dir/package/$script" || fail "$dir $script does not parse"
  done
  sh -n "$work/$dir/install.sh" || fail "$dir install.sh does not parse"
  bash -n "$work/$dir/linode.sh" || fail "$dir linode.sh does not parse"
  bash -n "$work/$dir/gcp.sh" || fail "$dir gcp.sh does not parse"
done
echo "ok: scripts parse"

units="$work/container/package/usr/share/containers/systemd"
install="$work/container/package/usr/sbin/slopkit-install"
assert_contains "privileged container" "$units/slopkit-api.container" "PodmanArgs=--stop-timeout=120 --privileged --network-alias=api"
assert_contains "container port stays on loopback" "$units/slopkit-api.container" "PublishPort=127.0.0.1:20080:80"
assert_contains "volume" "$units/slopkit-api.container" "Volume=slopkit-api:/data"
assert_contains "prefix route" "$install" "@route0 path /api /api/*"
assert_contains "generated secret" "$install" "generate API_TOKEN"
assert_contains "asked secret" "$install" "ask SMTP_PASSWORD 'Password of the mail account' required"
assert_contains "secret inside a value" "$install" 'env_raw SMTP smtp://notes:"$secret_SMTP_PASSWORD"@mail.example.com'
assert_contains "public address" "$install" 'env_raw PUBLIC_URL https://"$host"'

install="$work/cram/package/usr/sbin/slopkit-install"
assert_contains "cram channel" "$install" "https://reports.example.com/.well-known/cram/channels/stable"
assert_contains "cram arguments are escaped for systemd" "$work/cram/package/usr/lib/systemd/system/slopkit-reports.service" 'ExecStart=/usr/local/bin/reports "serve" "--title" "100%% of $$HOME"'
assert_contains "cram env is quoted for systemd" "$install" 'env_quoted TOKENS '\''main='\''"$secret_REPORTS_TOKEN"'
assert_contains "cram update" "$work/cram/package/usr/sbin/slopkit-update" "update_cram slopkit-reports reports ''"
assert_contains "container update" "$work/container/package/usr/sbin/slopkit-update" \
  "update_container slopkit-web docker.io/library/nginx:alpine http://127.0.0.1:20081/"

assert_contains "package dependencies" "$work/cram/package/DEBIAN/control" "unattended-upgrades, fonts-dejavu-core"
assert_contains "repository" "$work/cram/install.sh" "signed-by=/usr/share/keyrings/slopkit.gpg] https://reports.example.com/vm/apt ./"

# A machine that installed keeps trusting one key, so another one must fail here.
bash "$ROOT/test/vm-key.sh" "$work/ours.sec" "$work/vm-keyring.gpg"
bash "$ROOT/test/vm-key.sh" "$work/foreign.sec" "$work/foreign.gpg"
cp "$FIXTURES/vm-container.nix" "$work/vm.nix"
CRAM_RELEASE_KEY="$work/ours.sec" bash "$ROOT/ci/vm-files.sh" "$work/vm.nix" "$work/signed" >/dev/null
gpgv --quiet --keyring "$work/vm-keyring.gpg" "$work/signed/apt/InRelease" 2>/dev/null || fail "the index is not signed with CRAM_RELEASE_KEY"
assert_contains "the VM gets the keyring" "$work/signed/install.sh" "$(base64 -w0 <"$work/vm-keyring.gpg")"
if CRAM_RELEASE_KEY="$work/foreign.sec" bash "$ROOT/ci/vm-files.sh" "$work/vm.nix" "$work/signed" >/dev/null 2>&1; then
  fail "signed with a key that the keyring does not have"
fi
if CI_DEFAULT_BRANCH=main CI_COMMIT_BRANCH=main bash "$ROOT/ci/vm-files.sh" "$work/vm.nix" "$work/signed" >/dev/null 2>&1; then
  fail "signed with a throwaway key on the default branch"
fi
echo "ok: signs with the published key only"

# Values reach a systemd EnvironmentFile and a podman env file unchanged.
sed -n '/^env_raw()/p; /^env_quoted()/p' "$install" >"$work/env.sh"
value='a"b\c$d`e'
# shellcheck disable=SC2016
assert_eq "systemd quoting" "$(. "$work/env.sh"; env_quoted X "$value")" 'X="a\"b\\c\$d\`e"'
assert_eq "podman raw value" "$(. "$work/env.sh"; env_raw X "$value")" "X=$value"

# The Google Cloud script, with gcloud stubbed, sends the user data the other
# clouds build from their own template functions.
mkdir "$work/bin"
cat >"$work/bin/gcloud" <<'STUB'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in --metadata-from-file=user-data=*) cp "${arg#*user-data=}" "$GCLOUD_USER_DATA" ;; esac
done
STUB
chmod +x "$work/bin/gcloud"
GCLOUD_USER_DATA="$work/gcp-user-data" PATH="$work/bin:$PATH" ZONE=z SLOPKIT_HOST=notes.example.com SMTP_PASSWORD="it's" \
  bash "$work/container/gcp.sh" >/dev/null
aws_user_data() {
  jq -jr --arg host "$1" --arg password "$2" '
    .Resources.Vm.Properties.UserData["Fn::Base64"]["Fn::Join"][1][]
    | if type == "string" then .
      elif .["Fn::Base64"] == {"Ref": "SmtpPassword"} then $password | @base64
      else $host | @base64 end' "$work/container/aws.json"
}
aws_user_data notes.example.com "it's" >"$work/aws-user-data"
[ "$(cat "$work/gcp-user-data")" = "$(cat "$work/aws-user-data")" ] || fail "gcp.sh and aws.json build different user data"
echo "ok: clouds agree on the user data"
[ "$(wc -c <"$work/aws-user-data")" -lt 16384 ] || fail "user data is over the 16 KB AWS takes"
assert_eq "user data is cloud-config" "$(head -n 1 "$work/gcp-user-data")" "#cloud-config"
assert_eq "installer survives the YAML block" \
  "$(sed -n '/^    content: |$/,/^runcmd:$/p' "$work/gcp-user-data" | sed '1d;$d;s/^      //')" \
  "$(cat "$work/container/install.sh")"

jq -e '.Parameters.SmtpPassword.NoEcho and .Parameters.Domain.Default == ""' "$work/container/aws.json" >/dev/null || fail "aws parameters"
jq -e '.parameters.smtpPassword.type == "securestring"' "$work/container/azure.json" >/dev/null || fail "azure parameters"
jq -e '[.. | strings | select(startswith("[") and (endswith("]") | not))] == []' "$work/container/azure.json" >/dev/null || fail "azure literal read as an expression"
assert_eq "azure link" "$(jq -r .azure "$work/container/links.json")" \
  "https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fnotes.example.com%2Fvm%2Fazure.json"
assert_eq "no launch links that need an account" "$(jq -r '.aws, .linode' "$work/cram/links.json")" $'null\nnull'
assert_contains "stackscript field" "$work/container/linode.sh" '<UDF name="smtp_password" label="Password of the mail account" />'

expect_refusal() {
  local label="$1" body="$2" want="$3" output
  printf '{ variables, ... }: { app = { name = "x"; type = "dockerfile"; build.image = "i"; vm = { title = "X"; baseUrl = "https://x.example.com/vm"; }; } // (%s); }\n' "$body" >"$work/bad.nix"
  if output="$(bash "$ROOT/ci/vm-files.sh" "$work/bad.nix" "$work/bad" 2>&1)"; then
    fail "$label: should have been refused"
  fi
  grep -Fq -- "$want" <<<"$output" || fail "$label: missing '$want' in: $output"
  echo "ok: refuses $label"
}
expect_refusal "postgres" '{ postgres.enable = true; }' "app.postgres is not supported on a VM"
expect_refusal "object storage" '{ objectStorage.enable = true; }' "app.objectStorage is not supported on a VM"
expect_refusal "sso" '{ sso.enable = true; }' "app.sso is not supported on a VM"
expect_refusal "static apps" '{ type = "static"; }' 'app.type must be "dockerfile"'
expect_refusal "a fixed domain" '{ domain = "x.example.com"; }' "whoever deploys it picks the address"
expect_refusal "a missing image" '{ build = { }; }' "needs an image or a cram release"
expect_refusal "an undeclared secret" '{ env.A = variables.SOME_TOKEN; }' "variables.SOME_TOKEN has no app.vm.secrets.SOME_TOKEN"
expect_refusal "an unused secret" '{ vm = { title = "X"; baseUrl = "https://x.example.com/vm"; secrets.OLD = { from = "generate"; description = "d"; }; }; }' "app.vm.secrets.OLD is not used"
expect_refusal "a cram port Caddy needs" '{ components.a = { cram.domain = "x"; port = 443; }; }' "cannot use port 80 or 443"
expect_refusal "apt in setup" '{ vm = { title = "X"; baseUrl = "https://x.example.com/vm"; setup = "apt-get install -y jq"; }; }' "list packages in app.vm.packages"

# app.vm belongs to the VM backend: a cluster deploy.nix that sets it fails.
if nix eval --impure --raw --expr "((builtins.getFlake \"$ROOT\").lib.x86_64-linux.mkAppEval { deployNix = $FIXTURES/vm-cram.nix; }).config.kubernetes.result" >/dev/null 2>&1; then
  fail "the Kubernetes backend accepted app.vm"
fi
echo "ok: the Kubernetes backend refuses app.vm"
