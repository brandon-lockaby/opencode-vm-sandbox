#!/usr/bin/env bash
# M1: define the VM, install OpenCode in the guest, and freeze clean.qcow2.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

START=0
FINALIZE=0
for arg in "$@"; do
  case "$arg" in
    --start) START=1 ;;
    --finalize) FINALIZE=1 ;;
    -h|--help)
      cat <<'EOF'
Usage: vm-create.sh [--start] [--finalize]

  (default)  automated cloud/image path: boot with cloud-init seed, install
             pinned OpenCode, shut down cleanly, freeze clean.qcow2, create
             a writable session.qcow2 overlay.
  --start    also boot the VM at the end
  --finalize for source=iso: call after manual OS install + shutdown to freeze
             clean.qcow2 and switch to a session overlay.
EOF
      exit 0
      ;;
    *) die "unknown argument: $arg" ;;
  esac
done

load_config
require_kvm
require_libvirt
have_iso_tool || die "no ISO builder found"
have python3 || die "python3 is required"
ensure_state_dirs

BASE="$VM_IMAGE_DIR/base.qcow2"
CLEAN="$VM_IMAGE_DIR/clean.qcow2"
SESSION="$VM_IMAGE_DIR/session.qcow2"
INSTALL_DISK="$VM_IMAGE_DIR/install.qcow2"
SEED_ISO="$VM_SEED_DIR/seed.iso"
XML="$VM_XML_FILE"
ROOT="$(repo_root)"

if [[ ! -f "$BASE" ]]; then
  OLD_BASE="${XDG_DATA_HOME:-$HOME/.local/share}/opencode-vm-sandbox/images/base.qcow2"
  if [[ -f "$OLD_BASE" ]]; then
    die "base image is in the old home state dir ($OLD_BASE); re-run 'scripts/bootstrap-host.sh --install' to migrate it"
  fi
  die "$BASE not found; run scripts/guest-source.sh prepare first"
fi

ssh_opts=(
  -i "$VM_SSH_KEY"
  -o BatchMode=yes
  -o StrictHostKeyChecking=accept-new
  -o "UserKnownHostsFile=$VM_STATE_DIR/known_hosts"
  -o ConnectTimeout=5
)

wait_for_shutoff() {
  local deadline=$((SECONDS + 120)) last=0
  while (( SECONDS < deadline )); do
    [[ "$(vsh virsh domstate "$VM_NAME" 2>/dev/null || true)" == "shut off" ]] && return 0
    if (( SECONDS - last >= 15 )); then
      last=$SECONDS
      step "shutdown" "waiting for guest to shut down ($((SECONDS - deadline + 120))s/120s)"
    fi
    sleep 2
  done
  warn "guest did not shut down cleanly; forcing poweroff"
  vsh virsh destroy "$VM_NAME" >/dev/null
}

freeze_image() {
  local installed="$1"
  step "freeze" "shutting down guest before freezing image"
  if [[ "$(vsh virsh domstate "$VM_NAME")" != "shut off" ]]; then
    vsh virsh shutdown "$VM_NAME" >/dev/null || true
    wait_for_shutoff
  fi
  vsh virsh detach-disk "$VM_NAME" sda --config >/dev/null 2>&1 || true
  vsh virsh undefine "$VM_NAME" >/dev/null
  [[ ! -f "$CLEAN" ]] || die "$CLEAN already exists; remove it explicitly to rebuild"
  mv "$installed" "$CLEAN"
  chmod 444 "$CLEAN"
  qemu_chgrp "$CLEAN"
  ok "frozen cold image: $CLEAN"
  step "freeze" "creating writable session overlay"
  make_overlay "$CLEAN" "$SESSION"
  write_domain_xml "$SESSION" "" "none" > "$XML"
  vsh virsh define "$XML" >/dev/null
  printf 'CLEAN_IMAGE=%q\nSESSION_IMAGE=%q\nVM_READY=1\n' "$CLEAN" "$SESSION" >> "$VM_STATE_FILE"
  ok "domain '$VM_NAME' defined and shut off (session overlay ready)"
}

if (( FINALIZE )); then
  [[ ! -f "$CLEAN" ]] || die "already finalized ($CLEAN exists)"
  vsh virsh domstate "$VM_NAME" >/dev/null 2>&1 || die "domain '$VM_NAME' not defined"
  warn "ISO mode: ensure your user '$VM_USER' has SSH key $VM_SSH_KEY.pub installed before using pair.sh"
  freeze_image "$BASE"
  (( START )) && vsh virsh start "$VM_NAME"
  exit 0
fi

if vsh virsh domstate "$VM_NAME" >/dev/null 2>&1; then
  die "domain '$VM_NAME' already exists; use scripts/vm-ctl.sh reset or remove it first"
fi
[[ ! -f "$CLEAN" ]] || die "$CLEAN already exists; remove it explicitly to rebuild"

# Generate host-side SSH key (never committed)
if [[ ! -f "$VM_SSH_KEY" ]]; then
  step "setup" "generating SSH keypair: $VM_SSH_KEY"
  ssh-keygen -q -t ed25519 -N '' -f "$VM_SSH_KEY"
  chmod 600 "$VM_SSH_KEY"
fi

load_state || true
MODE="${RESOLVED_MODE:-$GUEST_SOURCE}"
if [[ "$MODE" == iso ]]; then
  ISO="${RESOLVED_ISO:-$GUEST_ISO}"
  [[ -f "$ISO" ]] || die "ISO not found: $ISO"
  write_domain_xml "$BASE" "$ISO" "spice" > "$XML"
  vsh virsh define "$XML" >/dev/null
  vsh virsh start "$VM_NAME"
  ok "booted to ISO '$ISO'"
  log "Connect with 'virt-viewer $VM_NAME' or 'virsh console $VM_NAME'"
  log "After installing the OS + OpenCode (guest/install-opencode.sh) + SSH key, shut down and run: scripts/vm-create.sh --finalize"
  exit 0
fi

# --- Cloud / existing-image automated path ---------------------------------
step "1/4" "rendering cloud-init seed with pinned OpenCode $OPENCODE_VERSION"
python3 "$ROOT/scripts/lib/render_seed.py" \
  --outdir "$VM_SEED_DIR" \
  --hostname "$VM_HOSTNAME" \
  --user "$VM_USER" \
  --ssh-key "$(cat "$VM_SSH_KEY.pub")" \
  --install-script "$ROOT/guest/install-opencode.sh" \
  --opencode-version "$OPENCODE_VERSION" \
  --opencode-url "$OPENCODE_URL" \
  --opencode-sha256 "$OPENCODE_SHA256"
build_seed_iso "$VM_SEED_DIR"

step "2/4" "creating install overlay from $BASE"
make_overlay "$BASE" "$INSTALL_DISK"
write_domain_xml "$INSTALL_DISK" "$SEED_ISO" "none" > "$XML"
vsh virsh define "$XML" >/dev/null
vsh virsh start "$VM_NAME"
log "booting guest for cloud-init + OpenCode install (can take several minutes)"

step "3/4" "waiting for guest IP, cloud-init, and OpenCode install"
deadline=$((SECONDS + 900)) last=0 ip=""
while (( SECONDS < deadline )); do
  ip="$(vm_ip || true)"
  if [[ -n "$ip" ]] && \
     ssh "${ssh_opts[@]}" "$VM_USER@$ip" \
       "cloud-init status --wait >/dev/null 2>&1 && test -x /usr/local/bin/opencode && opencode --version" \
       >/dev/null 2>&1; then
    break
  fi
  if (( SECONDS - last >= 20 )); then
    last=$SECONDS
    step "3/4" "still waiting ($((SECONDS - deadline + 900))s/900s) — guest IP: ${ip:-not yet assigned}"
  fi
  sleep 5
  ip=""
done
[[ -n "$ip" ]] || die "timed out waiting for cloud-init/OpenCode. Inspect with: scripts/vm-ctl.sh console"

ok "guest ready at $ip: $(ssh "${ssh_opts[@]}" "$VM_USER@$ip" 'opencode --version')"
step "4/4" "freezing clean.qcow2 and creating session overlay"
freeze_image "$INSTALL_DISK"
(( START )) && vsh virsh start "$VM_NAME"
log "done. Get a pairing link with: scripts/pair.sh"
