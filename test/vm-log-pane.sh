#!/usr/bin/env bash
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VM_LOG_FILE="${TEST_DIR}/state/vm.log"
VM_LOG_READY_FILE="${TEST_DIR}/state/vm-log.ready"

printf '\033]0;SlopKit Push VM logs\033\\'
echo "==> SlopKit Push e2e (VM log pane)"
echo "    log:  $VM_LOG_FILE"
echo "    waiting for VM output..."
echo ""

while [ ! -f "$VM_LOG_FILE" ]; do
  sleep 0.2
done

while [ ! -f "$VM_LOG_READY_FILE" ]; do
  # Back-compat when reusing a VM started before vm-log.ready existed.
  if [ -f "${TEST_DIR}/state/vm.pid" ] && kill -0 "$(cat "${TEST_DIR}/state/vm.pid")" 2>/dev/null; then
    break
  fi
  sleep 0.2
done

# Show recent history (reused VM) then follow new lines (fresh boot).
tail -n 100 -F "$VM_LOG_FILE" 2>/dev/null | stdbuf -oL awk '{ print "[vm] " $0; fflush() }' || true

echo ""
echo "VM log stream ended (VM stopped or log file removed)."
echo "Press Enter to close this pane."
read -r _
