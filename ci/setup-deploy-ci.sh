#!/usr/bin/env bash
# Sourced by GitLab CI before deploy. Resolves deploy.sh and deploy credentials.
set -euo pipefail

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/push-clone.sh
. "$_SCRIPT_DIR/lib/push-clone.sh"
# shellcheck source=lib/ci-env.sh
. "$_SCRIPT_DIR/lib/ci-env.sh"

resolve_deploy_script() {
  if [ -n "${PUSH_SCRIPT:-}" ] && [ -x "$PUSH_SCRIPT" ]; then
    return 0
  fi

  local ci_dir
  ci_dir="$(resolve_push_ci_dir "$(git rev-parse --show-toplevel 2>/dev/null || pwd)")"
  PUSH_SCRIPT="${ci_dir}/deploy.sh"
}

setup_in_cluster_kubeconfig() {
  local kubeconfig="${HOME}/.kube/config"
  local token_file="/var/run/secrets/kubernetes.io/serviceaccount/token"
  local ca_file="/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"

  [ -f "$token_file" ] && [ -f "$ca_file" ] || return 1
  command -v kubectl >/dev/null 2>&1 || return 1

  install -d -m 700 "${HOME}/.kube"
  kubectl config set-cluster ci \
    --server="https://kubernetes.default.svc" \
    --certificate-authority="$ca_file" \
    --embed-certs=true \
    --kubeconfig="$kubeconfig"
  kubectl config set-credentials ci \
    --token="$(cat "$token_file")" \
    --kubeconfig="$kubeconfig"
  kubectl config set-context ci \
    --cluster=ci \
    --user=ci \
    --kubeconfig="$kubeconfig"
  kubectl config use-context ci --kubeconfig="$kubeconfig"
  export KUBECONFIG="$kubeconfig"
}

setup_explicit_kubeconfig() {
  # When this shell runner is the k3s node, prefer the host kubeconfig over a
  # CI File variable (e.g. GitLab Agent ci_access injects KUBECONFIG and breaks
  # local kubectl unless KUBE_CONTEXT is set for the KAS tunnel).
  local src="/etc/rancher/k3s/k3s.yaml"
  local user_config="${HOME}/.kube/config"
  if [ -r "${user_config}" ] || [ -r "${src}" ]; then
    return 1
  fi

  if [ -n "${KUBECONFIG:-}" ] && [ -f "${KUBECONFIG}" ]; then
    return 0
  fi

  if [ -n "${DEPLOY_KUBECONFIG:-}" ] && [ -f "${DEPLOY_KUBECONFIG}" ]; then
    export KUBECONFIG="$DEPLOY_KUBECONFIG"
    return 0
  fi

  return 1
}

setup_host_kubeconfig() {
  # Default when the shell runner is the k3s host (e.g. omega).
  local src="/etc/rancher/k3s/k3s.yaml"
  local user_config="${HOME}/.kube/config"

  if [ -r "${user_config}" ]; then
    export KUBECONFIG="${user_config}"
    return 0
  fi

  if [ -r "${src}" ]; then
    export KUBECONFIG="${src}"
    return 0
  fi

  if [ -f "${src}" ] || [ -f "${user_config}" ]; then
    echo "ERROR: k3s kubeconfig exists but is not readable by $(id -un)." >&2
    echo "Install a copy under ${user_config} or grant read access to ${src}." >&2
    return 1
  fi

  setup_in_cluster_kubeconfig
}

setup_ssh_key() {
  if [ -n "${SSH_KEY:-}" ] && [ -f "$SSH_KEY" ]; then
    return 0
  fi

  if [ -n "${DEPLOY_SSH_KEY:-}" ] && [ -f "$DEPLOY_SSH_KEY" ]; then
    export SSH_KEY="$DEPLOY_SSH_KEY"
    return 0
  fi

  if [ -n "${DEPLOY_SSH_PRIVATE_KEY:-}" ]; then
    install -d -m 700 "${HOME}/.ssh"
    SSH_KEY="${HOME}/.ssh/push_deploy_key"
    printf '%s\n' "$DEPLOY_SSH_PRIVATE_KEY" >"$SSH_KEY"
    chmod 600 "$SSH_KEY"
    export SSH_KEY
    return 0
  fi

  # Local e2e / gitlab-ci-local: use the test VM key when present.
  local repo_root default_key
  repo_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
  default_key="$repo_root/test/state/ssh/id_ed25519"
  if [ -f "$default_key" ]; then
    export SSH_KEY="$default_key"
    return 0
  fi

  return 1
}

require_remote_config() {
  if [ -z "${DEPLOY_HOST:-}" ]; then
    echo "ERROR: Set DEPLOY_HOST CI variable (e.g. deploy@your-k3s-server)" >&2
    exit 1
  fi
}

resolve_deploy_script
export PUSH_SCRIPT

if setup_explicit_kubeconfig; then
  echo "Using kubeconfig: ${KUBECONFIG}"
elif [ -n "${DEPLOY_HOST:-}" ]; then
  setup_ssh_key || {
    echo "ERROR: DEPLOY_HOST is set but no SSH key (DEPLOY_SSH_PRIVATE_KEY / DEPLOY_SSH_KEY)" >&2
    exit 1
  }
  echo "Using SSH deploy target: ${DEPLOY_HOST}"
elif setup_host_kubeconfig; then
  echo "Using kubeconfig: ${KUBECONFIG}"
elif setup_ssh_key; then
  require_remote_config
  echo "Using SSH deploy target: ${DEPLOY_HOST}"
else
  echo "ERROR: No deploy target (kubeconfig or DEPLOY_HOST + SSH key)" >&2
  exit 1
fi

export DEPLOY_NIX="${DEPLOY_NIX:-deploy.nix}"
export CONTAINER_RUNTIME="${CONTAINER_RUNTIME:-podman}"
export CONTAINER_PLATFORM="${CONTAINER_PLATFORM:-linux/amd64}"
export GIT_COMMIT="${GIT_COMMIT:-$(ci_commit)}"
