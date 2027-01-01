#!/usr/bin/env bash
# Unit tests: crank/, the steps `deploy` and `preview` for Workflows of Crank,
# with a Push whose run-pile.sh only says what it was given. Needs crank, jq and Node.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
for t in crank jq node; do command -v "$t" >/dev/null || { echo "skip: $t not found"; exit 0; }; done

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

git_() { git -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false -c tag.gpgsign=false "$@"; }
push="$WORKDIR/pile/acme/push.git"
git init -q -b main "$push"
mkdir "$push/ci"
# shellcheck disable=SC2016
printf '%s\n' '#!/bin/sh' 'echo "$1 $PILE_ENVIRONMENT $DEPLOY_NIX $PUSH_ROOT_DOMAIN [$PUSH_PROVISION_URL] $PUSH_SECRET_FILES $(printf %s "$DEPLOY_KUBECONFIG" | wc -c) $(printf %s "$SESSION_KEY" | wc -c)"' \
  'echo url=https://shop-rev-fix.example.com >>"$PILE_OUTPUT"' \
  '[ "$DEPLOY_NIX" = deploy.nix ] || echo data_copied_at=never >>"$PILE_OUTPUT"' >"$push/ci/run-pile.sh"
git_ -C "$push" add -A
git_ -C "$push" commit -qm one
git_ -C "$push" tag v1
printf 'exit 1\n' >"$push/ci/run-pile.sh"
git_ -C "$push" commit -qam "Not this one"

mkdir -p "$WORKDIR/app/.crank"
crank pack "$ROOT/crank" --out "$WORKDIR/registry"
cd "$WORKDIR/app"
git init -q -b main .
cat >.crank/crank.json <<JSON
{ "registries": { "@slopkit": "$WORKDIR/registry" }, "imports": { "@slopkit/push": "jsr:@slopkit/push@^0.1.0" },
  "secrets": { "LIVE": "agreed code", "TRY": "any code", "SESSION_KEY": "any code" } }
JSON
cat >.crank/w.ts <<'TS'
import { workflow } from "@slopkit/crank";
import { deploy, preview } from "@slopkit/push";
import { secrets } from "./org.ts";

const env = [secrets.SESSION_KEY] as const, files = ["SESSION_KEY"], domain = "example.com", push = "v1";
export const live = workflow("Live").step({ live: deploy({ url: "https://shop.example.com", domain, push, files }, { use: { kubeconfig: secrets.LIVE }, env }) });
export const copy = workflow("Copy").step({ copy: preview({ domain, push, kubeconfig: secrets.TRY, manifest: "try.nix", env, files }) });
export const newest = workflow("Newest").step({ copy: preview({ domain, push: "main" }) });
export const theirs = workflow("Theirs").step({ live: deploy({ url: "https://shop.example.com", domain, push, from: "else/tools" }, { use: { kubeconfig: secrets.LIVE } }) });
export const usual = workflow("Usual").step({ copy: preview({ domain }) });
TS
crank sync
crank check

export PILE_ENVIRONMENT=preview-thread-fix-0a1b PILE_URL="file://$WORKDIR/pile" PILE_ORG=acme LIVE=four TRY=three SESSION_KEY=k
# run <workflow> <step>: what run-pile.sh was given, and what the step returns
run() {
  crank run "w.$1" >"$WORKDIR/said" 2>&1 || true
  crank log "$2" | grep -E '^(deploy|stop) ' || true
  crank status --json | jq -c '.attempts[-1] | if .state == "passed" then .out.url // "up" else .state end'
}
assert_eq "deploy" "$(run live live)" $'deploy preview-thread-fix-0a1b deploy.nix example.com [] SESSION_KEY 4 1\n"up"'
assert_eq "preview" "$(run copy copy)" $'deploy review/thread-fix-0a1b try.nix example.com [] SESSION_KEY 5 1\n"https://shop-rev-fix.example.com"'
assert_eq "when its data was copied" "$(crank status --json | jq -cS '.attempts[-1].out')" '{"dataCopiedAt":"never","url":"https://shop-rev-fix.example.com"}'
assert_eq "the scripts of the version that was named" "$(run newest copy)" '"no"'
# Push of somebody else, and none of one's own.
mkdir "$WORKDIR/pile/else" && mv "$push" "$WORKDIR/pile/else/tools.git"
assert_eq "deploy with the Push of another Organisation" "$(run theirs live)" $'deploy preview-thread-fix-0a1b deploy.nix example.com []  4 0\n"up"'
plan="$(crank show --json)"
assert_eq "which is none of the repositories that the step reads" "$(jq -c '[.. | .reads? // empty] | unique' <<<"$plan")" '[["push"]]'
for what in sleep stop; do
  assert_eq "a preview has run-pile.sh $what" "$(jq -r --arg what "$what" '[.. | .actions? // empty | .[$what] | [.. | .value? // empty] | index($what) != null] | unique | .[]' <<<"$plan")" true
  assert_eq "$what has the secrets of the app" "$(jq -c --arg what "$what" '[.. | .copy? // empty | .actions? // empty | .[$what] | [.. | .secret? // empty]] | max' <<<"$plan")" '["SESSION_KEY","TRY"]'
done

# Each version of the package deploys with a commit that exists.
version="$(sed -n 's/^const VERSION = "\(.*\)";$/\1/p' "$ROOT/crank/mod.ts")"
git -C "$ROOT" cat-file -e "$version:ci/run-pile.sh" 2>/dev/null || fail "Push has no commit $version with run-pile.sh"
echo "ok: the scripts of $version"

echo "All crank tests passed."
