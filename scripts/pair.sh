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
require_libvirt
[[ -f "$VM_SSH_KEY" ]] || die "SSH key missing: $VM_SSH_KEY (run scripts/vm-create.sh)"

state="$(vm_state)"
if [[ "$state" == "undefined" ]]; then
  die "domain '$VM_NAME' is not defined yet — run scripts/guest-source.sh prepare && scripts/vm-create.sh"
fi
if [[ "$state" == "shut off" ]]; then
  if (( AUTO_START )); then
    step "pair" "starting $VM_NAME"
    vsh virsh start "$VM_NAME"
  else
    die "VM is shut off (run scripts/vm-ctl.sh start)"
  fi
fi

step "pair" "waiting for guest IP"
deadline=$((SECONDS + 120)) last=0 ip=""
while (( SECONDS < deadline )); do
  ip="$(vm_ip || true)"
  [[ -n "$ip" ]] && break
  if (( SECONDS - last >= 15 )); then
    last=$SECONDS
    step "pair" "still waiting for guest IP ($((SECONDS - deadline + 120))s/120s) — check 'scripts/vm-ctl.sh console' if this persists"
  fi
  sleep 2
done
[[ -n "$ip" ]] || die "could not determine guest IP (is qemu-guest-agent installed?)"
ok "guest IP: $ip"

# Avoid colliding with a host-side OpenCode service (often on 49374) or other listeners
pick_pair_port() {
  python3 - "$VM_PAIR_PORT" <<'PY'
import socket, sys
start = int(sys.argv[1])
for port in range(start, start + 100):
    s = socket.socket()
    try:
        s.bind(("127.0.0.1", port))
        print(port)
        sys.exit(0)
    except OSError:
        continue
    finally:
        s.close()
sys.exit(1)
PY
}
configured_port="$VM_PAIR_PORT"
VM_PAIR_PORT="$(pick_pair_port)" || die "no free local port found near $configured_port"
if [[ "$VM_PAIR_PORT" != "$configured_port" ]]; then
  warn "configured port $configured_port is busy; using 127.0.0.1:$VM_PAIR_PORT instead"
fi

tunnel_pid=""
cleanup() {
  if (( KEEP )); then return 0; fi
  if [[ -n "$tunnel_pid" ]] && kill -0 "$tunnel_pid" 2>/dev/null; then
    kill "$tunnel_pid" 2>/dev/null || true
  fi
  rm -f "$VM_PID_FILE"
}
trap cleanup EXIT

# Clean up stale tunnel PID file
if [[ -f "$VM_PID_FILE" ]]; then
  old_pid="$(cat "$VM_PID_FILE" 2>/dev/null || true)"
  if [[ -n "$old_pid" ]] && ! kill -0 "$old_pid" 2>/dev/null; then
    rm -f "$VM_PID_FILE"
  elif [[ -n "$old_pid" ]]; then
    warn "existing tunnel pid $old_pid found in $VM_PID_FILE (port $VM_PAIR_PORT may be busy)"
  fi
fi

step "pair" "opening host-only SSH tunnel 127.0.0.1:$VM_PAIR_PORT -> guest 127.0.0.1:49374"
ssh_bin=(
  ssh -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=30
  -i "$VM_SSH_KEY"
  -o StrictHostKeyChecking=accept-new
  -o "UserKnownHostsFile=$VM_STATE_DIR/known_hosts"
  -L "127.0.0.1:${VM_PAIR_PORT}:127.0.0.1:49374"
  "$VM_USER@$ip"
)
if (( KEEP )); then
  nohup "${ssh_bin[@]}" >/dev/null 2>&1 &
  tunnel_pid=$!
  echo "$tunnel_pid" > "$VM_PID_FILE"
  sleep 1
  kill -0 "$tunnel_pid" || { rm -f "$VM_PID_FILE"; die "SSH tunnel failed (is port $VM_PAIR_PORT already in use?)"; }
  disown "$tunnel_pid" || true
  ok "background tunnel running (pid $tunnel_pid); stop with: kill \$(cat $VM_PID_FILE)"
else
  "${ssh_bin[@]}" &
  tunnel_pid=$!
  echo "$tunnel_pid" > "$VM_PID_FILE"
  sleep 1
  kill -0 "$tunnel_pid" || { rm -f "$VM_PID_FILE"; die "SSH tunnel failed (is port $VM_PAIR_PORT already in use?)"; }
fi

echo
step "pair" "requesting one-time pairing link (valid 5 minutes)..."
ssh -t -i "$VM_SSH_KEY" \
  -o StrictHostKeyChecking=accept-new \
  -o "UserKnownHostsFile=$VM_STATE_DIR/known_hosts" \
  "$VM_USER@$ip" \
  "opencode service status >/dev/null 2>&1 || opencode service start >/dev/null 2>&1; opencode pair" \
  | sed "s|127\.0\.0\.1:49374|127.0.0.1:${VM_PAIR_PORT}|g"

if (( KEEP )); then
  ok "tunnel left running on 127.0.0.1:$VM_PAIR_PORT"
  exit 0
fi

echo
log "tunnel active on 127.0.0.1:$VM_PAIR_PORT — press Ctrl+C to close it"
wait "$tunnel_pid"
