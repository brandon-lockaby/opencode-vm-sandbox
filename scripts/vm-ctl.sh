#!/usr/bin/env bash
# Basic VM lifecycle controls (M2-ready).
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

load_config
ensure_state_dirs
require_libvirt
CMD="${1:-status}"
shift || true

case "$CMD" in
  status|info)
    virsh domstate "$VM_NAME"
    virsh dominfo "$VM_NAME" || true
    ;;
  start)
    virsh start "$VM_NAME"
    ;;
  shutdown)
    virsh shutdown "$VM_NAME"
    ;;
  stop)
    virsh destroy "$VM_NAME"
    ;;
  pause)
    virsh suspend "$VM_NAME"
    ;;
  resume)
    virsh resume "$VM_NAME"
    ;;
  console)
    exec virsh console "$VM_NAME"
    ;;
  ip)
    vm_ip
    ;;
  ssh)
    ip="$(vm_ip)" || die "guest IP unavailable"
    ssh -i "$VM_SSH_KEY" \
      -o StrictHostKeyChecking=accept-new \
      -o "UserKnownHostsFile=$VM_STATE_DIR/known_hosts" \
      "$VM_USER@$ip" "$@"
    ;;
  reset)
    # Discard session overlay and create a fresh one from clean.qcow2
    [[ -f "$VM_STATE_FILE" ]] && load_state
    CLEAN="${CLEAN_IMAGE:-$VM_IMAGE_DIR/clean.qcow2}"
    SESSION="${SESSION_IMAGE:-$VM_IMAGE_DIR/session.qcow2}"
    [[ -f "$CLEAN" ]] || die "no frozen image: $CLEAN"
    if [[ "$(vm_state)" != "shut off" ]]; then
      virsh destroy "$VM_NAME" >/dev/null
    fi
    rm -f "$SESSION"
    qemu-img create -f qcow2 -b "$CLEAN" "$SESSION"
    log "fresh session overlay created from $CLEAN"
    virsh start "$VM_NAME"
    ;;
  -h|--help)
    cat <<'EOF'
Usage: vm-ctl.sh [status|start|shutdown|stop|pause|resume|console|ip|ssh|reset]

  reset   destroy the VM, discard session.qcow2, create a fresh overlay from
          clean.qcow2, and boot (M2 lifecycle preview).
  ssh     pass remaining args as the remote command (default: interactive shell).
EOF
    ;;
  *) die "unknown command: $CMD" ;;
esac
