#!/usr/bin/env bash
# Get an OpenCode Web UI pairing link from the VM over a host-side SSH tunnel.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

AUTO_START=1
KEEP=0
for arg in "$@"; do
  case "$arg" in
    --no-start) AUTO_START=0 ;;
    --keep) KEEP=1 ;;
    -h|--help)
      cat <<'EOF'
Usage: pair.sh [--no-start] [--keep]

  Starts a host-only SSH tunnel to the VM's localhost OpenCode server, runs
  `opencode pair` in the guest, and prints the one-time link (5 min expiry).
  The tunnel stays open until you press Ctrl+C, or detaches with --keep.
EOF
      exit 0
      ;;
    *) die "unknown argument: $arg" ;;
  esac
done

load_config
ensure_state_dirs
require_libvirt
[[ -f "$VM_SSH_KEY" ]] || die "SSH key missing: $VM_SSH_KEY (run scripts/vm-create.sh)"

state="$(vm_state)"
if [[ "$state" == "undefined" ]]; then
  die "domain '$VM_NAME' not defined (run scripts/vm-create.sh)"
fi
if [[ "$state" == "shut off" ]]; then
  if (( AUTO_START )); then
    log "starting $VM_NAME"
    virsh start "$VM_NAME"
  else
    die "VM is shut off (run scripts/vm-ctl.sh start)"
  fi
fi

deadline=$((SECONDS + 120))
ip=""
while (( SECONDS < deadline )); do
  ip="$(vm_ip || true)"
  [[ -n "$ip" ]] && break
  sleep 2
done
[[ -n "$ip" ]] || die "could not determine guest IP (is qemu-guest-agent installed?)"

log "guest IP: $ip"
tunnel_pid=""
cleanup() {
  if (( KEEP )); then return 0; fi
  if [[ -n "$tunnel_pid" ]] && kill -0 "$tunnel_pid" 2>/dev/null; then
    kill "$tunnel_pid" 2>/dev/null || true
  fi
  rm -f "$VM_STATE_DIR/tunnel.pid"
}
trap cleanup EXIT

if (( KEEP )); then
  ssh -N \
    -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 \
    -i "$VM_SSH_KEY" \
    -o StrictHostKeyChecking=accept-new \
    -o "UserKnownHostsFile=$VM_STATE_DIR/known_hosts" \
    -L "127.0.0.1:${VM_PAIR_PORT}:127.0.0.1:49374" \
    "$VM_USER@$ip" >/dev/null 2>&1 &
  tunnel_pid=$!
  echo "$tunnel_pid" > "$VM_STATE_DIR/tunnel.pid"
  sleep 1
  kill -0 "$tunnel_pid" || die "SSH tunnel failed to establish (port $VM_PAIR_PORT in use?)"
  disown "$tunnel_pid" || true
  log "tunnel running in background on 127.0.0.1:$VM_PAIR_PORT (pid $tunnel_pid)"
fi

if (( ! KEEP )); then
  ssh -N \
    -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 \
    -i "$VM_SSH_KEY" \
    -o StrictHostKeyChecking=accept-new \
    -o "UserKnownHostsFile=$VM_STATE_DIR/known_hosts" \
    -L "127.0.0.1:${VM_PAIR_PORT}:127.0.0.1:49374" \
    "$VM_USER@$ip" &
  tunnel_pid=$!
  echo "$tunnel_pid" > "$VM_STATE_DIR/tunnel.pid"
  sleep 1
  kill -0 "$tunnel_pid" || die "SSH tunnel failed to establish (port $VM_PAIR_PORT in use?)"
fi

echo
log "requesting one-time pairing link (valid 5 minutes)..."
ssh -t -i "$VM_SSH_KEY" \
  -o StrictHostKeyChecking=accept-new \
  -o "UserKnownHostsFile=$VM_STATE_DIR/known_hosts" \
  "$VM_USER@$ip" "opencode service status >/dev/null 2>&1 || opencode service start >/dev/null 2>&1; opencode pair" \
  | sed "s|127\.0\.0\.1:49374|127.0.0.1:${VM_PAIR_PORT}|g"

if (( KEEP )); then
  log "tunnel left running; stop it with: kill \$(cat $VM_STATE_DIR/tunnel.pid)"
  exit 0
fi

echo
log "tunnel active on 127.0.0.1:$VM_PAIR_PORT — press Ctrl+C to close it"
wait "$tunnel_pid"
