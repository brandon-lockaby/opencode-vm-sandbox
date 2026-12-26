#!/usr/bin/env bash
# One-shot diagnostics for host, libvirt access, and VM state.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

load_config
read -r id like ver < <(detect_distro)
echo "=== opencode-vm-sandbox doctor ==="
printf 'host:            %s %s (%s)\n' "$id" "$ver" "$(uname -r)"
printf 'user:            %s\n' "$(whoami)"

printf 'kvm device:      '
if [[ -e /dev/kvm ]]; then
  printf 'present, %s\n' "$([[ -w /dev/kvm ]] && echo writable || echo NOT writable)"
else
  echo 'MISSING'
fi

for grp in kvm libvirt; do
  acct="no"; shell="no"
  getent group "$grp" | grep -qw "$(whoami)" && acct="yes"
  id -nG | tr ' ' '\n' | grep -qx "$grp" && shell="yes"
  printf 'group %-11s account=%s current-shell=%s\n' "$grp" "$acct" "$shell"
done

printf 'state dir:       %s %s\n' "$VM_STATE_DIR" "$([[ -d "$VM_STATE_DIR" ]] && echo '(exists)' || echo '(MISSING)')"
for f in "$VM_IMAGE_DIR/base.qcow2" "$VM_IMAGE_DIR/clean.qcow2" "$VM_IMAGE_DIR/session.qcow2" "$VM_SSH_KEY" "$VM_STATE_FILE"; do
  printf '  %-60s %s\n' "$f" "$([[ -f "$f" ]] && echo present || echo '-')"
done
if [[ -f "$VM_STATE_FILE" ]]; then
  ready="$(grep -o 'VM_READY=[01]' "$VM_STATE_FILE" || true)"
  printf '  %s\n' "${ready:-VM_READY=unset}"
fi

printf 'tools:           '
missing=()
for c in virsh virt-install qemu-img genisoimage xorriso curl jq python3 ssh whiptail sshfs; do
  have "$c" || missing+=("$c")
done
if ((${#missing[@]})); then printf 'missing: %s\n' "${missing[*]}"; else echo 'all present'; fi
have qemu-img && printf 'qemu-img:        %s\n' "$(qemu-img --version | head -1)"

if have virsh; then
  printf 'libvirt:         '
  if init_libvirt >/dev/null 2>&1; then
    echo "reachable (via sg: $((LIBVIRT_USE_SG)))"
    printf 'domain:          %s\n' "$(vm_state)"
    ip="$(vm_ip 2>/dev/null || echo '-')"
    printf 'guest IP:        %s\n' "$ip"
printf 'nested virt:     %s\n' "$([[ ${NESTED_VIRT:-0} == 1 ]] && echo 'ON (exposes /dev/kvm to guest)' || echo 'off (safer default)')"
  else
    echo 'NOT reachable'
  fi
fi

if [[ -f "$VM_PID_FILE" ]]; then
  pid="$(cat "$VM_PID_FILE" 2>/dev/null || true)"
  printf 'pair tunnel:     pid=%s %s\n' "${pid:-?}" "$([[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null && echo '(alive)' || echo '(stale)')"
fi

printf 'mount enabled:   %s\n' "${MOUNT_ENABLED:-0}"
mp="$(resolve_mount_path)"
printf 'mount point:     %s %s\n' "$mp" "$([[ -d "$mp" ]] && echo '(exists)' || echo '(missing)')"
if mountpoint -q "$mp" 2>/dev/null; then
  printf 'mount status:    mounted\n'
else
  printf 'mount status:    not mounted\n'
fi

if have journalctl; then
  echo "=== Recent libvirt/QEMU AppArmor denials (last 30 min) ==="
  journalctl -k --since '30 min ago' --no-pager 2>/dev/null \
    | grep -i 'apparmor="DENIED"' | grep -iE 'qemu|libvirt' | tail -8 || true
fi
