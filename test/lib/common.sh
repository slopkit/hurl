#!/usr/bin/env bash
set -euo pipefail

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST_DIR="$(cd "$LIB_DIR/.." && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/.." && pwd)"
STATE_DIR="${TEST_DIR}/state"
SSH_DIR="${STATE_DIR}/ssh"
SSH_KEY="${SSH_KEY:-$SSH_DIR/id_ed25519}"
VM_SSH_PORT="${VM_SSH_PORT:-2222}"
VM_PID_FILE="${STATE_DIR}/vm.pid"
VM_LOG_FILE="${STATE_DIR}/vm.log"
VM_LOG_READY_FILE="${STATE_DIR}/vm-log.ready"
VM_LOG_TAIL_PID_FILE="${STATE_DIR}/vm-log-tail.pid"
VM_REUSED=0
VM_PUBKEY_FILE="${STATE_DIR}/vm-pubkey"
VM_BUILD_RECIPE="impure-7"
APP_NAME="${APP_NAME:-example}"
DEFAULT_DEPLOY_NIX="apps/example/deploy.nix"
DEFAULT_E2E_DEPLOY_NIX=(
  apps/example/deploy.nix
  apps/example-static/deploy.nix
  apps/example-web/deploy.nix
)
DEPLOY_HOST="${DEPLOY_HOST:-deploy@127.0.0.1}"
KUBECONFIG_PATH="${KUBECONFIG_PATH:-/etc/rancher/k3s/k3s.yaml}"

log() {
  printf '==> %s\n' "$*"
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

ensure_state_dir() {
  if [ -d "${TEST_DIR}/.state" ] && [ ! -e "$STATE_DIR" ]; then
    mv "${TEST_DIR}/.state" "$STATE_DIR"
  fi
  mkdir -p "$STATE_DIR" "$SSH_DIR"
  chmod 700 "$SSH_DIR"
  ensure_ssh_key
}

ensure_ssh_key() {
  if [ ! -f "$SSH_KEY" ]; then
    log "Generating SSH key for VM access ($SSH_KEY)"
    ssh-keygen -t ed25519 -N "" -f "$SSH_KEY" >/dev/null
  fi
  chmod 600 "$SSH_KEY"
}

ssh_cmd() {
  ssh \
    -i "$SSH_KEY" \
    -p "$VM_SSH_PORT" \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o LogLevel=ERROR \
    "$@"
}

remote_kubectl() {
  ssh_cmd deploy@127.0.0.1 "KUBECONFIG=$KUBECONFIG_PATH $*"
}

vm_pubkey_stamp() {
  printf '%s:%s' "$VM_BUILD_RECIPE" "$(cat "$SSH_KEY.pub")"
}

vm_needs_rebuild() {
  [ "${FORCE_VM_REBUILD:-0}" = "1" ] && return 0
  [ ! -e "$STATE_DIR/vm-result" ] && return 0
  [ ! -f "$VM_PUBKEY_FILE" ] && return 0
  [ "$(vm_pubkey_stamp)" != "$(cat "$VM_PUBKEY_FILE")" ]
}

build_vm() {
  require_cmd nix
  ensure_ssh_key

  export PUSH_SSH_PUBLIC_KEY
  PUSH_SSH_PUBLIC_KEY="$(cat "$SSH_KEY.pub")"

  log "Building NixOS k3s VM (this can take a while on first run)"
  nix build --impure "$REPO_ROOT/server-vm#server-vm-local" -o "$STATE_DIR/vm-result"
  vm_pubkey_stamp > "$VM_PUBKEY_FILE"
}

ensure_vm_built() {
  if ! vm_needs_rebuild; then
    log "VM image up to date ($STATE_DIR/vm-result)"
    return 0
  fi

  if [ -f "$VM_PID_FILE" ] && kill -0 "$(cat "$VM_PID_FILE")" 2>/dev/null; then
    log "VM image outdated; stopping running VM for rebuild"
    stop_vm
  fi

  build_vm
}

start_vm() {
  [ -e "$STATE_DIR/vm-result" ] || die "VM image missing; run ensure_vm_built first"

  rm -f "$VM_LOG_READY_FILE"

  if [ -f "$VM_PID_FILE" ] && kill -0 "$(cat "$VM_PID_FILE")" 2>/dev/null; then
    log "VM already running (pid $(cat "$VM_PID_FILE"))"
    VM_REUSED=1
    touch "$VM_LOG_READY_FILE"
    return
  fi

  VM_REUSED=0
  vm_bin="$(find "$STATE_DIR/vm-result/bin" -maxdepth 1 -name 'run-*-vm' | head -1)"
  [ -n "$vm_bin" ] || die "Could not find VM runner under $STATE_DIR/vm-result/bin"

  log "Starting k3s VM ($vm_bin)"
  : >"$VM_LOG_FILE"
  nohup setsid "$vm_bin" >>"$VM_LOG_FILE" 2>&1 &
  echo $! >"$VM_PID_FILE"
  disown -h "$!" 2>/dev/null || true
  touch "$VM_LOG_READY_FILE"

  if [ "${PUSH_E2E_ZELLIJ:-}" != "1" ]; then
    tail -n 0 -F "$VM_LOG_FILE" 2>/dev/null \
      | stdbuf -oL awk '{ print "[vm] " $0; fflush() }' &
    echo $! >"$VM_LOG_TAIL_PID_FILE"
  fi
}

start_vm_log_tail() {
  touch "$VM_LOG_FILE"

  if [ "$VM_REUSED" != "1" ]; then
    return 0
  fi

  if [ -f "$VM_LOG_TAIL_PID_FILE" ] && kill -0 "$(cat "$VM_LOG_TAIL_PID_FILE")" 2>/dev/null; then
    return 0
  fi

  log "Streaming VM logs from $VM_LOG_FILE"
  tail -n 0 -F "$VM_LOG_FILE" 2>/dev/null | stdbuf -oL awk '{ print "[vm] " $0; fflush() }' &
  echo $! > "$VM_LOG_TAIL_PID_FILE"
}

stop_vm_log_tail() {
  if [ ! -f "$VM_LOG_TAIL_PID_FILE" ]; then
    return 0
  fi

  local pid
  pid="$(cat "$VM_LOG_TAIL_PID_FILE")"
  rm -f "$VM_LOG_TAIL_PID_FILE"

  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
}

wait_for_ssh() {
  local user="${1:-deploy}"
  local attempts="${2:-120}"

  log "Waiting for SSH on 127.0.0.1:${VM_SSH_PORT} (${user}, key: $SSH_KEY)"
  for _ in $(seq 1 "$attempts"); do
    if ssh_cmd -o ConnectTimeout=2 "${user}@127.0.0.1" "echo ok" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  die "Timed out waiting for SSH. See $VM_LOG_FILE"
}

wait_for_k3s() {
  log "Waiting for k3s API"
  for i in $(seq 1 120); do
    if remote_kubectl kubectl get nodes --no-headers 2>/dev/null | grep -q Ready; then
      log "k3s is Ready"
      return 0
    fi
    if [ $((i % 6)) -eq 0 ]; then
      log "Still waiting for k3s... ($((i * 5))s)"
    fi
    sleep 5
  done
  die "Timed out waiting for k3s to become Ready. Check: ssh -i $SSH_KEY -p $VM_SSH_PORT deploy@127.0.0.1 'systemctl status k3s'"
}

wait_for_garage() {
  log "Waiting for Garage and S3 CRDs"
  local i
  for i in $(seq 1 60); do
    if remote_kubectl kubectl get crd s3buckets.s3.techtailors.net >/dev/null 2>&1 \
      && remote_kubectl kubectl get deploy garage -n garage >/dev/null 2>&1; then
      remote_kubectl kubectl rollout status deploy/garage -n garage --timeout=180s
      log "Garage is Ready"
      return 0
    fi
    if [ $((i % 6)) -eq 0 ]; then
      log "Still waiting for Garage... ($((i * 5))s)"
    fi
    sleep 5
  done
  die "Timed out waiting for Garage. Check: ssh -i $SSH_KEY -p $VM_SSH_PORT deploy@127.0.0.1 'kubectl get all -n garage; systemctl status s3-operator'"
}

stop_vm() {
  if [ -f "$VM_PID_FILE" ]; then
    local pid
    pid="$(cat "$VM_PID_FILE")"
    if kill -0 "$pid" 2>/dev/null; then
      log "Stopping VM (pid $pid)"
      kill "$pid" || true
      wait "$pid" 2>/dev/null || true
    fi
    rm -f "$VM_PID_FILE"
  fi
  rm -f "$VM_LOG_READY_FILE"
}

cleanup() {
  stop_vm_log_tail
  stop_vm
}

cleanup_keep_vm() {
  stop_vm_log_tail
}

resolve_app_from_deploy_nix() {
  local deploy_nix="${1:-${DEPLOY_NIX:-$DEFAULT_DEPLOY_NIX}}"
  if [ ! -f "$REPO_ROOT/$deploy_nix" ]; then
    die "Deploy nix not found: $deploy_nix"
  fi
  APP_NAME="$(grep -oP 'name\s*=\s*"\K[^"]+' "$REPO_ROOT/$deploy_nix" | head -1)"
  [ -n "$APP_NAME" ] || die "Could not read app name from $deploy_nix"
}

e2e_deploy_apps() {
  if [ -n "${DEPLOY_NIX:-}" ]; then
    printf '%s\n' "$DEPLOY_NIX"
    return 0
  fi
  printf '%s\n' "${DEFAULT_E2E_DEPLOY_NIX[@]}"
}

verify_pattern() {
  if [ -n "${VERIFY_GREP:-}" ]; then
    printf '%s' "$VERIFY_GREP"
    return 0
  fi
  case "$APP_NAME" in
    example-static) printf '%s' "Hello World" ;;
    example) printf '%s' "Hello from example" ;;
    example-web) printf '%s' "Hello from frontend" ;;
    *) die "Set VERIFY_GREP to verify app $APP_NAME" ;;
  esac
}

export_deploy_env() {
  ensure_ssh_key
  resolve_app_from_deploy_nix "${DEPLOY_NIX:-$DEFAULT_DEPLOY_NIX}"
  export REPO_ROOT SSH_KEY DEPLOY_HOST VM_SSH_PORT APP_NAME
  export DEPLOY_SSH_PORT="$VM_SSH_PORT"
  export CONTAINER_PLATFORM="${CONTAINER_PLATFORM:-linux/amd64}"
  export CI_PROJECT_DIR="$REPO_ROOT"
  export CI=true
  export GITLAB_CI=true
}

verify_deployment() {
  local pattern
  pattern="$(verify_pattern)"

  if [ "$APP_NAME" = "example-web" ]; then
    log "Waiting for example-web frontend and backend"
    remote_kubectl kubectl rollout status deployment/frontend -n example-web --timeout=180s
    remote_kubectl kubectl rollout status deployment/backend -n example-web --timeout=180s

    log "Checking frontend and backend HTTP"
    local frontend backend
    frontend="$(remote_kubectl kubectl exec -n example-web deployment/frontend -- wget -qO- http://127.0.0.1:80)"
    backend="$(remote_kubectl kubectl exec -n example-web deployment/frontend -- wget -qO- http://backend:8080/api)"
    echo "$frontend" | grep -q "$pattern" || die "Unexpected frontend response (expected '$pattern'): '$frontend'"
    echo "$backend" | grep -q '"from":"backend"' || die "Unexpected backend response: '$backend'"
    log "Deployment verified"
    return 0
  fi

  if [ "$APP_NAME" = "example-static" ]; then
    log "Waiting for S3Bucket $APP_NAME"
    remote_kubectl kubectl wait --for=jsonpath='{.status.ready}'=true \
      "s3bucket.s3.techtailors.net/${APP_NAME}" -n "$APP_NAME" --timeout=180s

    log "Checking HTTP response via ingress"
    local url="http://${APP_NAME}.127.0.0.1.nip.io:${VM_HTTP_PORT:-18080}/"
    local response=""
    local i
    for i in $(seq 1 30); do
      response="$(curl -fsS "$url" 2>/dev/null || true)"
      if echo "$response" | grep -q "$pattern"; then
        log "Deployment verified"
        return 0
      fi
      sleep 2
    done
    die "Unexpected response from $url (expected '$pattern'): '$response'"
  fi

  log "Waiting for $APP_NAME deployment"
  remote_kubectl kubectl rollout status "deployment/$APP_NAME" -n "$APP_NAME" --timeout=180s

  log "Checking HTTP response"
  local response
  response="$(remote_kubectl kubectl exec -n "$APP_NAME" "deployment/$APP_NAME" -- wget -qO- http://127.0.0.1:80)"

  if echo "$response" | grep -q "$pattern"; then
    log "Deployment verified"
  else
    die "Unexpected response (expected '$pattern'): '$response'"
  fi
}
