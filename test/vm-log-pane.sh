#!/usr/bin/env bash
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VM_LOG_FILE="${TEST_DIR}/state/vm.log"

printf '\033]0;deployer VM logs\033\\'
echo "==> deployer e2e (VM log pane)"
echo "    log:  $VM_LOG_FILE"
echo "    waiting for VM output..."
echo ""

while [ ! -f "$VM_LOG_FILE" ]; do
  sleep 0.2
done

tail -n 0 -F "$VM_LOG_FILE" 2>/dev/null | stdbuf -oL awk '{ print "[vm] " $0; fflush() }' || true

echo ""
echo "VM log stream ended (VM stopped or log file removed)."
echo "Press Enter to close this pane."
read -r _
