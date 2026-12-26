#!/usr/bin/env bash
# Get an OpenCode Web UI pairing link from the VM over a host-side SSH tunnel.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

AUTO_START=1
KEEP=0
LAN=0
PRINT_QR=1
HOST_OVERRIDE=""
while (($#)); do
  arg="$1"; shift
  case "$arg" in
    --no-start) AUTO_START=0 ;;
    --keep) KEEP=1 ;;
    --lan) LAN=1 ;;
    --host) HOST_OVERRIDE="${1:?--host requires a hostname}"; shift ;;
    --host=*) HOST_OVERRIDE="${arg#*=}" ;;
    --no-qr) PRINT_QR=0 ;;
    -h|--help)
      cat <<'EOF'
Usage: pair.sh [--no-start] [--keep] [--lan] [--no-qr]

  Starts a host-side SSH tunnel to the VM's localhost OpenCode server, runs
  `opencode pair` in the guest, and prints a fresh one-time link (5 min expiry)
  plus a scannable terminal QR code when python-qrcode is available.
  Existing live tunnels are reused — one tunnel serves any number of links.

  --keep      leave the tunnel running in the background after returning
  --lan       bind the tunnel on all host interfaces and generate a link/QR
              scannable by your phone (exposes the temporary link to your LAN)
  --host NAME hostname to use in LAN links/QR (default: PAIR_HOSTNAME, or
              <hostname>.local via mDNS, falling back to the LAN IP)
  --no-start  do not auto-boot the VM
  --no-qr     do not print a QR code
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
(( MOUNT_ENABLED )) && auto_mount_if_enabled >/dev/null 2>&1 || true

if (( LAN )); then
  LAN_ADDR=""
  if have ip; then
    LAN_ADDR="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '/src/ {for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')" || true
  fi
  [[ -n "$LAN_ADDR" ]] || LAN_ADDR="$(hostname -I 2>/dev/null | awk '{print $1}')" || true
  DISPLAY_ADDR="${HOST_OVERRIDE:-${PAIR_HOSTNAME:-}}"
  if [[ -z "$DISPLAY_ADDR" ]]; then
    mdns="$(hostname 2>/dev/null || true).local"
    if getent ahostsv4 "$mdns" >/dev/null 2>&1; then
      DISPLAY_ADDR="$mdns"
    else
      DISPLAY_ADDR="$LAN_ADDR"
    fi
  fi
  [[ -n "$DISPLAY_ADDR" ]] || die "could not determine a LAN hostname/IP (use --host <name>)"
  # Bind on all interfaces so mDNS names resolving to any host IP work
  BIND_ADDR="0.0.0.0"
  warn "LAN mode: the one-time pairing link (5 min) and QR code will be reachable at $DISPLAY_ADDR from your local network"
else
  DISPLAY_ADDR="127.0.0.1"
  BIND_ADDR="127.0.0.1"
fi

# Reuse an existing live tunnel if it already forwards to this guest
TUNNEL_PID=""
TUNNEL_REUSED=0
if [[ -f "$VM_PID_FILE" ]]; then
  pid="$(cat "$VM_PID_FILE" 2>/dev/null || true)"
  if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
    cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
    forward="$(grep -oE -- '-L [^ ]+' <<< "$cmd" | awk '{print $2}' | head -1 || true)"
    if [[ "$cmd" == *"ssh -N"* && "$cmd" == *"$VM_USER@$ip"* && "$forward" == *":127.0.0.1:49374" ]]; then
      IFS=: read -r f_bind f_port _ _ <<< "$forward"
      if (( ! LAN )) || [[ "$f_bind" == "0.0.0.0" ]]; then
        TUNNEL_PID="$pid"
        TUNNEL_REUSED=1
        BIND_ADDR="$f_bind"
        VM_PAIR_PORT="$f_port"
      fi
    fi
  fi
  if (( ! TUNNEL_REUSED )); then
    rm -f "$VM_PID_FILE"
  fi
fi

cleanup() {
  if (( KEEP )) || (( TUNNEL_REUSED )); then return 0; fi
  if [[ -n "$TUNNEL_PID" ]] && kill -0 "$TUNNEL_PID" 2>/dev/null; then
    kill "$TUNNEL_PID" 2>/dev/null || true
  fi
  rm -f "$VM_PID_FILE"
}
trap cleanup EXIT

if (( TUNNEL_REUSED )); then
  ok "reusing existing tunnel on $BIND_ADDR:$VM_PAIR_PORT (pid $TUNNEL_PID)"
else
  # Pick a free local port starting from the configured one
  pick_pair_port() {
    python3 - "$BIND_ADDR" "$VM_PAIR_PORT" <<'PY'
import socket, sys
bind, start = sys.argv[1], int(sys.argv[2])
for port in range(start, start + 100):
    s = socket.socket()
    try:
        s.bind((bind, port))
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
  VM_PAIR_PORT="$(pick_pair_port)" || die "no free port found near $configured_port on $BIND_ADDR"
  if [[ "$VM_PAIR_PORT" != "$configured_port" ]]; then
    warn "configured port $configured_port is busy; using $BIND_ADDR:$VM_PAIR_PORT instead"
  fi

  step "pair" "opening SSH tunnel $BIND_ADDR:$VM_PAIR_PORT -> guest 127.0.0.1:49374"
  ssh_bin=(
    ssh -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=30
    -i "$VM_SSH_KEY"
    -o StrictHostKeyChecking=accept-new
    -o "UserKnownHostsFile=$VM_STATE_DIR/known_hosts"
    -L "${BIND_ADDR}:${VM_PAIR_PORT}:127.0.0.1:49374"
    "$VM_USER@$ip"
  )
  if (( KEEP )); then
    nohup "${ssh_bin[@]}" >/dev/null 2>&1 &
    TUNNEL_PID=$!
    echo "$TUNNEL_PID" > "$VM_PID_FILE"
    sleep 1
    kill -0 "$TUNNEL_PID" || { rm -f "$VM_PID_FILE"; die "SSH tunnel failed (is $BIND_ADDR:$VM_PAIR_PORT blocked or busy?)"; }
    disown "$TUNNEL_PID" || true
    ok "background tunnel running (pid $TUNNEL_PID); stop with: kill \$(cat $VM_PID_FILE)"
  else
    "${ssh_bin[@]}" &
    TUNNEL_PID=$!
    echo "$TUNNEL_PID" > "$VM_PID_FILE"
    sleep 1
    kill -0 "$TUNNEL_PID" || { rm -f "$VM_PID_FILE"; die "SSH tunnel failed (is $BIND_ADDR:$VM_PAIR_PORT blocked or busy?)"; }
  fi
fi

echo
step "pair" "requesting a fresh one-time pairing link (valid 5 minutes)..."
raw="$(ssh -T -i "$VM_SSH_KEY" \
  -o StrictHostKeyChecking=accept-new \
  -o "UserKnownHostsFile=$VM_STATE_DIR/known_hosts" \
  "$VM_USER@$ip" \
  "opencode service status >/dev/null 2>&1 || opencode service start >/dev/null 2>&1; opencode pair" 2>/dev/null || true)"

# Print OpenCode's message with the guest port rewritten to our forwarded port,
# omitting its generic SSH hint which doesn't apply to our tunnel.
printf '%s\n' "$raw" \
  | sed -e "s|127\.0\.0\.1:49374|${DISPLAY_ADDR}:${VM_PAIR_PORT}|g" \
        -e '/^  Over SSH? Forward the port/,+2d'

link="$(grep -oE "http://${DISPLAY_ADDR}:${VM_PAIR_PORT}/auth/connect/[A-Za-z0-9_-]+" <<< "$raw" | head -1 || true)"
if [[ -z "$link" ]]; then
  # Fallback: derive from the guest URL if rewriting didn't match
  guest_link="$(grep -oE 'http://127\.0\.0\.1:49374/auth/connect/[A-Za-z0-9_-]+' <<< "$raw" | head -1 || true)"
  [[ -n "$guest_link" ]] || die "could not parse a pairing link from 'opencode pair' output"
  link="${guest_link/127.0.0.1:49374/${DISPLAY_ADDR}:${VM_PAIR_PORT}}"
fi

if (( PRINT_QR )); then
  qr="$(python3 "$(dirname "${BASH_SOURCE[0]}")/lib/qr.py" "$link" 2>/dev/null || true)"
  if [[ -n "$qr" ]]; then
    echo
    log "scan with the OpenCode phone app (link expires in 5 minutes):"
    printf '%s\n' "$qr"
  fi
fi

if (( KEEP )); then
  ok "tunnel left running on $BIND_ADDR:$VM_PAIR_PORT (pid $TUNNEL_PID)"
  exit 0
fi
if (( TUNNEL_REUSED )); then
  ok "tunnel already running on $BIND_ADDR:$VM_PAIR_PORT (pid $TUNNEL_PID); no extra tunnel opened"
  exit 0
fi

echo
log "tunnel active on $BIND_ADDR:$VM_PAIR_PORT — press Ctrl+C to close it"
wait "$TUNNEL_PID"
