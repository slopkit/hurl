#!/usr/bin/env bash
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"

KEEP_VM="${KEEP_VM:-1}"
SKIP_VERIFY="${SKIP_VERIFY:-0}"
USE_ZELLIJ="${USE_ZELLIJ:-1}"
E2E_INTERNAL="${E2E_INTERNAL:-0}"
FORCE_VM_REBUILD="${FORCE_VM_REBUILD:-0}"

usage() {
  cat <<'EOF'
Usage: ./test/e2e.sh [options]

End-to-end test:
  1. Build the NixOS k3s VM image when outdated (or with --rebuild-vm)
  2. Boot the VM
  3. Run the GitLab CI deploy and wait jobs via gitlab-ci-local (shell executor)
  4. Verify each deployed app responds over HTTP

By default deploys the example apps (single dockerfile, static S3, frontend+backend). Set DEPLOY_NIX to run one app only.

Options:
  --rebuild-vm      Force rebuild of the NixOS VM image before starting
  --stop-vm         Stop the VM when the test finishes (default: keep running)
  --skip-verify     Skip HTTP verification
  --no-zellij       Run in the current terminal (no split pane)
  --cleanup-only    Stop the VM and exit
  -h, --help        Show this help

By default runs in zellij when launched from a plain terminal: e2e output on top, VM logs and k9s (in the VM) on the bottom. Falls back to inline logs inside tmux/zellij.

Environment:
  SSH_KEY           Private key for VM access (default: test/state/ssh/id_ed25519)
  DEPLOY_NIX        Single app deploy.nix path (default: all example apps)
  APP_NAME          Derived from DEPLOY_NIX when unset
  VERIFY_GREP       Substring expected in HTTP response (default: per app)
  VM_SSH_PORT       VM forwarded SSH port (default: 2222)
  FORCE_VM_REBUILD=1  Same as --rebuild-vm
  USE_ZELLIJ=0      Same as --no-zellij
  Host ports: HTTP 18080, HTTPS 18443, Kubernetes 16443
  Local app URLs: http://<app>.127.0.0.1.nip.io:18080/ (nip.io resolves to 127.0.0.1)
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --stop-vm) KEEP_VM=0 ;;
    --rebuild-vm) FORCE_VM_REBUILD=1 ;;
    --skip-verify) SKIP_VERIFY=1 ;;
    --no-zellij) USE_ZELLIJ=0 ;;
    --internal) E2E_INTERNAL=1 ;;
    --cleanup-only)
      # shellcheck source=test/lib/common.sh
      source "$TEST_DIR/lib/common.sh"
      ensure_state_dir
      cleanup
      exit 0
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done

if [ "$E2E_INTERNAL" != "1" ] && [ "$USE_ZELLIJ" = "1" ]; then
  if [ -n "${TMUX:-}" ] || [ -n "${ZELLIJ:-}" ]; then
    echo "NOTE: Already inside tmux/zellij; running here with inline VM logs." >&2
    USE_ZELLIJ=0
  elif ! command -v zellij >/dev/null 2>&1; then
    echo "WARNING: zellij not found, running without split logs (use --no-zellij to silence)" >&2
    USE_ZELLIJ=0
  elif [ ! -t 1 ]; then
    USE_ZELLIJ=0
  else
    # shellcheck source=test/lib/zellij-run.sh
    source "$TEST_DIR/lib/zellij-run.sh"
    e2e_args=()
    [ "$KEEP_VM" = "0" ] && e2e_args+=(--stop-vm)
    [ "$SKIP_VERIFY" = "1" ] && e2e_args+=(--skip-verify)
    [ "$FORCE_VM_REBUILD" = "1" ] && e2e_args+=(--rebuild-vm)
    export KEEP_VM FORCE_VM_REBUILD
    [ -n "${DEPLOY_NIX:-}" ] && export DEPLOY_NIX
    launch_e2e_zellij "$REPO_ROOT" "${e2e_args[@]}"
    exit 0
  fi
fi

export DEPLOY_NIX="${DEPLOY_NIX:-}"

# shellcheck source=test/lib/common.sh
source "$TEST_DIR/lib/common.sh"

export PUSH_E2E_ZELLIJ="${PUSH_E2E_ZELLIJ:-$([ "$USE_ZELLIJ" = "1" ] && echo 1 || echo 0)}"

require_cmd nix
require_cmd podman
require_cmd gitlab-ci-local

ensure_state_dir
if [ "$KEEP_VM" = "1" ]; then
  trap cleanup_keep_vm EXIT
else
  trap cleanup EXIT
fi

log "Checking test VM image"
ensure_vm_built

start_vm
if [ "$PUSH_E2E_ZELLIJ" != "1" ]; then
  start_vm_log_tail
fi

wait_for_ssh deploy
wait_for_provisioner
wait_for_k3s
wait_for_garage

# Read the app list on fd 3: gitlab-ci-local and ssh drain stdin, which ran
# only the first app.
while IFS= read -r -u 3 deploy_nix; do
  export DEPLOY_NIX="$deploy_nix"
  resolve_app_from_deploy_nix "$DEPLOY_NIX"
  export APP_NAME

  log "Running GitLab deploy job ($DEPLOY_NIX)"
  bash "$TEST_DIR/run-ci-job.sh"

  if [ "$SKIP_VERIFY" != "1" ]; then
    verify_deployment
  fi

  if [ "${RUN_PREVIEW_E2E:-1}" = "1" ] && \
     { [ "$APP_NAME" = "example" ] || [ "$APP_NAME" = "example-static" ]; }; then
    bash "$TEST_DIR/run-preview-job.sh"
  fi
done 3< <(e2e_deploy_apps)

if [ -r "${STATE_DIR}/kubeconfig-example" ]; then
  bash "$TEST_DIR/boundary-checks.sh"
fi

log "E2E test passed"

if [ "$KEEP_VM" = "1" ]; then
  stop_vm_log_tail
  trap - EXIT
  log "VM left running (pid $(cat "$VM_PID_FILE" 2>/dev/null || echo unknown))"
  log "SSH: ssh -i $SSH_KEY -p $VM_SSH_PORT deploy@127.0.0.1"
  log "VM logs: tail -F $VM_LOG_FILE"
  log "Stop later with: ./test/e2e.sh --cleanup-only"
fi

if [ "$PUSH_E2E_ZELLIJ" = "1" ]; then
  log "Detach zellij with Ctrl-o d (VM log and k9s panes stay open)"
fi
