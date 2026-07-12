#!/usr/bin/env bash
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=test/lib/common.sh
source "$TEST_DIR/lib/common.sh"

printf '\033]0;SlopKit Push k9s\033\\'
echo "==> SlopKit Push e2e (k9s pane)"
echo "    target: deploy@127.0.0.1:${VM_SSH_PORT}"
echo "    waiting for VM SSH and k9s..."
echo ""

ensure_state_dir

while true; do
  if ssh_cmd -o ConnectTimeout=2 deploy@127.0.0.1 "command -v k9s >/dev/null" >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

echo "==> Starting k9s in VM (quit with :q or Ctrl-d)"
echo ""

ssh_cmd -t deploy@127.0.0.1 "KUBECONFIG=$KUBECONFIG_PATH k9s" || true

echo ""
echo "k9s session ended (VM stopped or k9s exited)."
echo "Press Enter to close this pane."
read -r _
