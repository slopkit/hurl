#!/usr/bin/env bash
# Sourced by GitLab CI before deploy. Resolves deploy.sh and deploy credentials.
set -euo pipefail

resolve_deploy_script() {
  if [ -n "${DEPLOYER_SCRIPT:-}" ] && [ -x "$DEPLOYER_SCRIPT" ]; then
    return 0
  fi
  if [ -x ./ci/deploy.sh ]; then
    DEPLOYER_SCRIPT=./ci/deploy.sh
    return 0
  fi

  if [ -x ./.deployer/ci/deploy.sh ]; then
    DEPLOYER_SCRIPT=./.deployer/ci/deploy.sh
    return 0
  fi

  local project_path="${DEPLOYER_PROJECT_PATH:-dev-agency/deployer}"
  local ref="${DEPLOYER_REF:-main}"
  local clone_dir="${DEPLOYER_CLONE_DIR:-.deployer}"

  if [ -n "${DEPLOYER_CLONE_URL:-}" ]; then
    clone_url="$DEPLOYER_CLONE_URL"
  elif [ -n "${CI_JOB_TOKEN:-}" ] && [ -n "${CI_SERVER_HOST:-}" ]; then
    clone_url="https://gitlab-ci-token:${CI_JOB_TOKEN}@${CI_SERVER_HOST}/${project_path}.git"
  else
    echo "ERROR: Cannot clone deployer (set DEPLOYER_CLONE_URL or run in GitLab CI)" >&2
    return 1
  fi

  rm -rf "$clone_dir"
  git clone --depth 1 --branch "$ref" "$clone_url" "$clone_dir"
  DEPLOYER_SCRIPT="$clone_dir/ci/deploy.sh"
  [ -x "$DEPLOYER_SCRIPT" ] || chmod +x "$DEPLOYER_SCRIPT"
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

setup_kubeconfig() {
  if [ -n "${KUBECONFIG:-}" ] && [ -f "${KUBECONFIG}" ]; then
    return 0
  fi

  if [ -n "${DEPLOY_KUBECONFIG:-}" ] && [ -f "${DEPLOY_KUBECONFIG}" ]; then
    export KUBECONFIG="$DEPLOY_KUBECONFIG"
    return 0
  fi

  # Omega runner mounts host k3s config (see nixos-home-server gitlab runner config).
  if [ -f /etc/rancher/k3s/k3s.yaml ]; then
    export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
    return 0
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
    SSH_KEY="${HOME}/.ssh/deployer_ci_key"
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
export DEPLOYER_SCRIPT

if setup_kubeconfig; then
  echo "Using kubeconfig: ${KUBECONFIG}"
elif setup_ssh_key; then
  require_remote_config
else
  echo "ERROR: No deploy target (kubeconfig or DEPLOY_HOST + SSH key)" >&2
  exit 1
fi

export DEPLOY_NIX="${DEPLOY_NIX:-deploy.nix}"
export CONTAINER_RUNTIME="${CONTAINER_RUNTIME:-podman}"
export CONTAINER_PLATFORM="${CONTAINER_PLATFORM:-linux/amd64}"
export GIT_COMMIT="${GIT_COMMIT:-${CI_COMMIT_SHA:-}}"
