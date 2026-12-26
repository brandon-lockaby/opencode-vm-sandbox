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
ensure_state_dirs
load_state || die "run scripts/guest-source.sh prepare first"

BASE="$VM_IMAGE_DIR/base.qcow2"
CLEAN="$VM_IMAGE_DIR/clean.qcow2"
SESSION="$VM_IMAGE_DIR/session.qcow2"
INSTALL_DISK="$VM_IMAGE_DIR/install.qcow2"
SEED_ISO="$VM_SEED_DIR/seed.iso"
XML="$VM_STATE_DIR/domain.xml"
ROOT="$(repo_root)"

require_libvirt
have_iso_tool || die "no ISO builder found"
have python3 || die "python3 is required"

xml_escape() {
  python3 -c 'import sys, html; print(html.escape(sys.argv[1], quote=True))' "$1"
}

write_domain_xml() {
  local disk="$1" cdrom="${2:-}" graphics="${3:-none}"
  local disk_esc cdrom_esc=""
  disk_esc="$(xml_escape "$disk")"
  [[ -z "$cdrom" ]] || cdrom_esc="$(xml_escape "$cdrom")"
  cat <<EOF
<domain type='kvm'>
  <name>$(xml_escape "$VM_NAME")</name>
  <memory unit='MiB'>${VM_RAM_MIB}</memory>
  <currentMemory unit='MiB'>${VM_RAM_MIB}</currentMemory>
  <vcpu placement='static'>${VM_VCPUS}</vcpu>
  <os>
    <type arch='x86_64' machine='q35'>hvm</type>
    <boot dev='hd'/>
  </os>
  <features>
    <acpi/>
    <apic/>
  </features>
  <cpu mode='host-model'/>
  <clock offset='utc'/>
  <on_poweroff>destroy</on_poweroff>
  <on_reboot>restart</on_reboot>
  <on_crash>destroy</on_crash>
  <devices>
    <disk type='file' device='disk'>
      <driver name='qemu' type='qcow2'/>
      <source file='${disk_esc}'/>
      <target dev='vda' bus='virtio'/>
    </disk>
EOF
  if [[ -n "$cdrom_esc" ]]; then
    cat <<EOF
    <disk type='file' device='cdrom'>
      <driver name='qemu' type='raw'/>
      <source file='${cdrom_esc}'/>
      <target dev='sda' bus='sata'/>
      <readonly/>
    </disk>
EOF
  fi
  cat <<EOF
    <interface type='network'>
      <source network='$(xml_escape "$VM_NETWORK")'/>
      <model type='virtio'/>
    </interface>
    <serial type='pty'>
      <target port='0'/>
    </serial>
    <console type='pty'>
      <target type='serial' port='0'/>
    </console>
    <graphics type='${graphics}'/>
    <memballoon model='virtio'/>
    <rng model='virtio'>
      <backend model='random'/>
    </rng>
  </devices>
</domain>
EOF
}

ssh_opts=(
  -i "$VM_SSH_KEY"
  -o BatchMode=yes
  -o StrictHostKeyChecking=accept-new
  -o "UserKnownHostsFile=$VM_STATE_DIR/known_hosts"
  -o ConnectTimeout=5
)

wait_for_shutoff() {
  local deadline=$((SECONDS + 90))
  while (( SECONDS < deadline )); do
    [[ "$(virsh domstate "$VM_NAME" 2>/dev/null || true)" == "shut off" ]] && return 0
    sleep 2
  done
  warn "guest did not shut down cleanly; forcing poweroff"
  virsh destroy "$VM_NAME" >/dev/null
}

freeze_image() {
  local installed="$1"
  log "shutting down guest before freezing image"
  if [[ "$(virsh domstate "$VM_NAME")" != "shut off" ]]; then
    virsh shutdown "$VM_NAME" >/dev/null || true
    wait_for_shutoff
  fi
  virsh detach-disk "$VM_NAME" sda --config >/dev/null 2>&1 || true
  virsh undefine "$VM_NAME" >/dev/null
  [[ ! -f "$CLEAN" ]] || die "$CLEAN already exists; remove it explicitly to rebuild"
  mv "$installed" "$CLEAN"
  chmod 444 "$CLEAN"
  log "frozen image: $CLEAN"
  qemu-img create -f qcow2 -b "$CLEAN" "$SESSION"
  write_domain_xml "$SESSION" "" "none" > "$XML"
  virsh define "$XML" >/dev/null
  printf 'CLEAN_IMAGE=%q\nSESSION_IMAGE=%q\nVM_READY=1\n' "$CLEAN" "$SESSION" >> "$VM_STATE_FILE"
  log "session overlay ready: $SESSION (domain defined, currently shut off)"
}

if (( FINALIZE )); then
  [[ -f "$BASE" ]] || die "$BASE not found"
  [[ ! -f "$CLEAN" ]] || die "already finalized ($CLEAN exists)"
  virsh domstate "$VM_NAME" >/dev/null 2>&1 || die "domain '$VM_NAME' not defined"
  warn "ISO mode: ensure your user '$VM_USER' has SSH key $VM_SSH_KEY.pub before using pair.sh"
  freeze_image "$BASE"
  (( START )) && virsh start "$VM_NAME"
  exit 0
fi

[[ -f "$BASE" ]] || die "$BASE not found; run scripts/guest-source.sh prepare"
if virsh domstate "$VM_NAME" >/dev/null 2>&1; then
  die "domain '$VM_NAME' already exists; use scripts/vm-ctl.sh reset or remove it first"
fi
[[ ! -f "$CLEAN" ]] || die "$CLEAN already exists; remove it explicitly to rebuild"

# Generate host-side SSH key (never committed)
if [[ ! -f "$VM_SSH_KEY" ]]; then
  log "generating SSH keypair: $VM_SSH_KEY"
  ssh-keygen -q -t ed25519 -N '' -f "$VM_SSH_KEY"
  chmod 600 "$VM_SSH_KEY"
fi

MODE="${RESOLVED_MODE:-$GUEST_SOURCE}"
if [[ "$MODE" == iso ]]; then
  ISO="${RESOLVED_ISO:-$GUEST_ISO}"
  [[ -f "$ISO" ]] || die "ISO not found: $ISO"
  write_domain_xml "$BASE" "$ISO" "spice" > "$XML"
  virsh define "$XML" >/dev/null
  virsh start "$VM_NAME"
  log "ISO installed as cdrom. Connect with 'virt-viewer $VM_NAME' or 'virsh console $VM_NAME'"
  log "after installing the OS + OpenCode + SSH key, shut down and run: scripts/vm-create.sh --finalize"
  exit 0
fi

# --- Cloud / existing-image automated path ---------------------------------
log "rendering cloud-init seed"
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

qemu-img create -f qcow2 -b "$BASE" "$INSTALL_DISK"
write_domain_xml "$INSTALL_DISK" "$SEED_ISO" "none" > "$XML"
virsh define "$XML" >/dev/null
virsh start "$VM_NAME"
log "booting guest for cloud-init + OpenCode install (this may take several minutes)"

deadline=$((SECONDS + 900))
ip=""
while (( SECONDS < deadline )); do
  ip="$(vm_ip || true)"
  if [[ -n "$ip" ]] && \
     ssh "${ssh_opts[@]}" "$VM_USER@$ip" \
       "cloud-init status --wait >/dev/null 2>&1 && test -x /usr/local/bin/opencode && opencode --version" \
       >/dev/null 2>&1; then
    break
  fi
  sleep 5
  ip=""
done
[[ -n "$ip" ]] || die "timed out waiting for cloud-init/OpenCode. Inspect: virsh console $VM_NAME"

log "guest ready at $ip: $(ssh "${ssh_opts[@]}" "$VM_USER@$ip" 'opencode --version')"
freeze_image "$INSTALL_DISK"
(( START )) && virsh start "$VM_NAME"
log "done. Get a pairing link with: scripts/pair.sh"
