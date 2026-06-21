#!/usr/bin/env bash
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"

KEEP_VM="${KEEP_VM:-0}"
SKIP_VERIFY="${SKIP_VERIFY:-0}"
USE_ZELLIJ="${USE_ZELLIJ:-1}"
E2E_INTERNAL="${E2E_INTERNAL:-0}"

usage() {
  cat <<'EOF'
Usage: ./test/e2e.sh [options]

End-to-end test:
  1. Build and boot a NixOS VM with k3s
  2. Run the GitLab CI deploy job via gitlab-runner
  3. Verify the static app responds

By default runs in zellij: test output on top, VM logs on bottom.

Options:
  --keep-vm         Leave the VM running after the test
  --skip-verify     Skip HTTP verification
  --no-zellij       Run in the current terminal (no split pane)
  --cleanup-only    Stop the VM and exit
  -h, --help        Show this help

Environment:
  SSH_KEY           Private key for VM access (default: test/state/ssh/id_ed25519)
  VM_SSH_PORT       VM forwarded SSH port (default: 2222)
  USE_ZELLIJ=0      Same as --no-zellij
  Host ports: HTTP 18080, HTTPS 18443, Kubernetes 16443
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --keep-vm) KEEP_VM=1 ;;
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
  if ! command -v zellij >/dev/null 2>&1; then
    echo "WARNING: zellij not found, running without split logs (use --no-zellij to silence)" >&2
    USE_ZELLIJ=0
  elif [ ! -t 1 ]; then
    USE_ZELLIJ=0
  else
    # shellcheck source=test/lib/zellij-run.sh
    source "$TEST_DIR/lib/zellij-run.sh"
    e2e_args=()
    [ "$KEEP_VM" = "1" ] && e2e_args+=(--keep-vm)
    [ "$SKIP_VERIFY" = "1" ] && e2e_args+=(--skip-verify)
    launch_e2e_zellij "$REPO_ROOT" "${e2e_args[@]}"
    exit 0
  fi
fi

# shellcheck source=test/lib/common.sh
source "$TEST_DIR/lib/common.sh"

export DEPLOYER_E2E_ZELLIJ="${DEPLOYER_E2E_ZELLIJ:-$([ "$USE_ZELLIJ" = "1" ] && echo 1 || echo 0)}"

require_cmd nix
require_cmd gitlab-runner

ensure_state_dir
if [ "$KEEP_VM" = "1" ]; then
  trap cleanup_keep_vm EXIT
else
  trap cleanup EXIT
fi

start_vm
if [ "$DEPLOYER_E2E_ZELLIJ" != "1" ]; then
  start_vm_log_tail
fi

wait_for_ssh deploy
wait_for_k3s

log "Running GitLab deploy job"
bash "$TEST_DIR/run-ci-job.sh"

if [ "$SKIP_VERIFY" != "1" ]; then
  verify_deployment
fi

log "E2E test passed"

if [ "$KEEP_VM" = "1" ]; then
  log "VM left running. SSH: ssh -i $SSH_KEY -p $VM_SSH_PORT deploy@127.0.0.1"
  log "VM logs: tail -F $VM_LOG_FILE"
  log "Cleanup later with: ./test/e2e.sh --cleanup-only"
fi

if [ "$DEPLOYER_E2E_ZELLIJ" = "1" ]; then
  log "Detach zellij with Ctrl-o d (VM log pane stays open)"
fi
