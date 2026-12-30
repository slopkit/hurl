#!/usr/bin/env bash
# Resolve the scoped credential a Push deploy, wait or stop-preview job uses.
#
# The job never falls back to a host, user, in-cluster or SSH admin kubeconfig:
# production reads the app's kubeconfig from CI configuration, previews ask the
# privileged provisioner for a short-lived credential bound to the preview
# namespace.

# shellcheck source=provision-client.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/provision-client.sh"

push_deploy_credential_docs() {
  echo "  Provision the app and issue its credential first: docs/guide.md#deploy-credentials-and-provisioning" >&2
}

# Print the path of the production kubeconfig for app $1.
push_production_kubeconfig_path() {
  local app="${1:?app required}" slug var
  slug="$(push_provision_slug "$app")"
  for var in "PUSH_DEPLOY_KUBECONFIG_${slug}" "PUSH_DEPLOY_KUBECONFIG"; do
    if [ -n "${!var:-}" ]; then
      if [ -r "${!var}" ]; then
        printf '%s\n' "${!var}"
        return 0
      fi
      echo "ERROR: $var does not point at a readable kubeconfig: ${!var}" >&2
      push_deploy_credential_docs
      return 1
    fi
  done
  echo "ERROR: no scoped deploy credential for app '$app'." >&2
  echo "  Set PUSH_DEPLOY_KUBECONFIG_${slug} (or PUSH_DEPLOY_KUBECONFIG) to the app's kubeconfig file." >&2
  push_deploy_credential_docs
  return 1
}

# push_resolve_deploy_kubeconfig <app> <production|preview> <base-app> [outfile]
# Prints the kubeconfig path to use. A preview credential is written to outfile
# (a new temp file when omitted); the caller owns removing it.
push_resolve_deploy_kubeconfig() {
  local app="${1:?app required}" kind="${2:?production or preview required}" base="${3:?base app required}"
  local out="${4:-}"

  case "$kind" in
    production)
      push_production_kubeconfig_path "$app"
      ;;
    preview)
      if [ -z "$out" ]; then
        out="$(mktemp "${TMPDIR:-/tmp}/push-kubeconfig.XXXXXX")"
      fi
      if ! push_fetch_preview_kubeconfig "$base" "$app" ensure "$out"; then
        rm -f "$out"
        push_deploy_credential_docs
        return 1
      fi
      printf '%s\n' "$out"
      ;;
    *)
      echo "ERROR: unknown credential kind '$kind' (expected production or preview)" >&2
      return 1
      ;;
  esac
}
