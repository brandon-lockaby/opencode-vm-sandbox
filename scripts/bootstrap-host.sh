#!/usr/bin/env bash
# M0: host preflight, opt-in package installation, and interactive configuration.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/guest-sources.sh"

INSTALL=0
CONFIGURE=0
YES=0
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
    --configure) CONFIGURE=1 ;;
    --yes) YES=1 ;;
    -h|--help)
      cat <<'EOF'
Usage: bootstrap-host.sh [--install] [--configure] [--yes]

  (default)   preflight checks only; prints exact install commands
  --install   install host packages, configure groups/libvirtd/state dir
  --configure interactive prompts for resources and guest source -> config/user.conf
  --yes       skip confirmation prompts (use with --install from the UI)
EOF
      exit 0
      ;;
    *) die "unknown argument: $arg" ;;
  esac
done

load_config
read -r id like ver < <(detect_distro)
log "host: $id $ver (like: $like)"
log "planned VM: $VM_NAME ($VM_RAM_MIB MiB RAM, $VM_VCPUS vCPU, $VM_DISK_GIB GiB disk)"
log "state dir: $VM_STATE_DIR"

# --- Hardware / KVM --------------------------------------------------------
[[ -e /dev/kvm ]] && ok "/dev/kvm present" || warn "/dev/kvm missing"
grep -qiE 'vmx|svm' /proc/cpuinfo && ok "CPU virtualization extensions present" || warn "CPU virtualization extensions not detected"

in_group() { id -nG | tr ' ' '\n' | grep -qx "$1"; }
for grp in kvm libvirt; do
  if in_group "$grp"; then ok "current shell has group '$grp'"
  elif getent group "$grp" | grep -qw "$(whoami)"; then
    warn "account is in '$grp' but THIS shell is not (stale login session)"
  else
    warn "account is not in '$grp' yet"
  fi
done

# --- Capacity --------------------------------------------------------------
avail_ram_mib="$(awk '/MemAvailable/ {printf "%d", $2/1024}' /proc/meminfo)"
log "available RAM: ${avail_ram_mib} MiB (VM wants ${VM_RAM_MIB} MiB)"
(( avail_ram_mib < VM_RAM_MIB )) && warn "less free RAM than VM_RAM_MIB"
parent="$(dirname "$VM_STATE_DIR")"
while [[ ! -d "$parent" ]]; do parent="$(dirname "$parent")"; done
avail_disk_gib="$(df -BG --output=avail "$parent" | tail -1 | tr -dc '0-9')"
log "available disk on $parent: ${avail_disk_gib} GiB (VM wants ${VM_DISK_GIB} GiB + image overhead)"
(( avail_disk_gib < VM_DISK_GIB + 10 )) && warn "low disk space for a ${VM_DISK_GIB} GiB disk"

# --- Tools -----------------------------------------------------------------
required=(virsh virt-install qemu-img curl jq ssh ssh-keygen python3)
iso_ok=0; have_iso_tool && iso_ok=1
missing=()
for cmd in "${required[@]}"; do
  have "$cmd" || missing+=("$cmd")
done
(( iso_ok )) || missing+=(genisoimage)
if ((${#missing[@]})); then
  log "missing tools: ${missing[*]}"
else
  ok "all required tools present"
fi

# --- Package mapping -------------------------------------------------------
case "$id" in
  ubuntu|debian|pop|linuxmint)
    pkg_cmd=(sudo apt-get install -y)
    pkgs=(qemu-system-x86 qemu-utils libvirt-daemon-system libvirt-clients virtinst cloud-image-utils genisoimage osinfo-db util-linux-extra acl python3-qrcode sshfs fuse3)
    ;;
  fedora|rhel|centos|rocky|alma)
    pkg_cmd=(sudo dnf install -y)
    pkgs=(qemu-kvm libvirt-daemon-config-network libvirt-daemon-kvm virt-install genisoimage libosinfo util-linux acl python3-qrcode sshfs fuse3)
    ;;
  arch|manjaro|endeavouros)
    pkg_cmd=(sudo pacman -S --needed --noconfirm)
    pkgs=(qemu-base libvirt virt-install cdrtools libosinfo util-linux acl python-qrcode sshfs fuse3)
    ;;
  *)
    die "unsupported distro '$id' for automatic package install; install QEMU/libvirt/virt-install manually"
    ;;
esac

# --- Interactive configuration --------------------------------------------
if (( CONFIGURE )); then
  have whiptail || die "whiptail is required for --configure (or install it with --install)"
  ROOT="$(repo_root)"
  USER_CONF="$ROOT/config/user.conf"
  cur_ram="$VM_RAM_MIB" cur_vcpu="$VM_VCPUS" cur_disk="$VM_DISK_GIB"
  cur_source="$GUEST_SOURCE" cur_distro="${GUEST_DISTRO:-$(auto_distro)}"

  ram="$(whiptail --inputbox 'VM RAM (MiB)' 8 60 "$cur_ram" 3>&1 1>&2 2>&3)" || exit 0
  vcpu="$(whiptail --inputbox 'vCPUs' 8 60 "$cur_vcpu" 3>&1 1>&2 2>&3)" || exit 0
  disk="$(whiptail --inputbox 'Virtual disk size (GiB)' 8 60 "$cur_disk" 3>&1 1>&2 2>&3)" || exit 0
  [[ "$ram" =~ ^[0-9]+$ && "$vcpu" =~ ^[0-9]+$ && "$disk" =~ ^[0-9]+$ ]] || die "RAM/vCPU/disk must be integers"

  src_choices=()
  for entry in "${CLOUD_CATALOG[@]}"; do
    IFS='|' read -r cid display rest <<< "$entry"
    src_choices+=("$cid" "$display" OFF)
  done
  src_choices+=("iso" "Install from an ISO (manual)" OFF)
  src_choices+=("image" "Import an existing disk image" OFF)
  src_choices+=("custom" "Custom cloud image URL" OFF)
  # Translate current selection into a radiolist default
  for i in $(seq 0 3 $((${#src_choices[@]}-1))); do
    [[ "${src_choices[$i]}" == "$cur_distro" ]] && src_choices[$((i+2))]=ON
  done
  choice="$(whiptail --radiolist 'Guest source' 20 70 12 "${src_choices[@]}" 3>&1 1>&2 2>&3)" || exit 0

  guest_extra=()
  case "$choice" in
    iso)
      p="$(whiptail --inputbox 'ISO path or URL' 8 70 "$GUEST_ISO" 3>&1 1>&2 2>&3)" || exit 0
      guest_extra+=("GUEST_SOURCE=\"iso\"" "GUEST_ISO=\"$p\"")
      ;;
    image)
      p="$(whiptail --inputbox 'Disk image path or URL (qcow2/raw/vmdk/vdi/vhdx)' 8 70 "$GUEST_IMAGE" 3>&1 1>&2 2>&3)" || exit 0
      guest_extra+=("GUEST_SOURCE=\"image\"" "GUEST_IMAGE=\"$p\"")
      ;;
    custom)
      u="$(whiptail --inputbox 'Cloud image URL' 8 70 "$GUEST_CLOUD_URL" 3>&1 1>&2 2>&3)" || exit 0
      s="$(whiptail --inputbox 'SHA256 (optional)' 8 70 "$GUEST_CLOUD_SHA256" 3>&1 1>&2 2>&3)" || exit 0
      guest_extra+=("GUEST_SOURCE=\"cloud\"" "GUEST_CLOUD_URL=\"$u\"" "GUEST_CLOUD_SHA256=\"$s\"")
      ;;
    *)
      guest_extra+=("GUEST_SOURCE=\"cloud\"" "GUEST_DISTRO=\"$choice\"")
      ;;
  esac

  pair_host="$(whiptail --inputbox 'Hostname for phone/LAN pairing links (blank = auto-detect <host>.local via mDNS, else LAN IP)' 9 70 "$PAIR_HOSTNAME" 3>&1 1>&2 2>&3)" || exit 0

  {
    echo "# Generated by bootstrap-host.sh --configure (gitignored)"
    echo "VM_RAM_MIB=$ram"
    echo "VM_VCPUS=$vcpu"
    echo "VM_DISK_GIB=$disk"
    printf '%s\n' "${guest_extra[@]}"
    [[ -z "$pair_host" ]] || printf 'PAIR_HOSTNAME="%s"\n' "$pair_host"
  } > "$USER_CONF"
  chmod 600 "$USER_CONF"
  ok "saved configuration to $USER_CONF"
  load_config
fi

if (( ! INSTALL )); then
  if ((${#missing[@]} == 0)); then
    ok "host is ready. Next: scripts/guest-source.sh prepare"
  else
    log "re-run with --install to install packages:"
    printf '  %s\n' "${pkg_cmd[*]} ${pkgs[*]}"
    echo
    log "then add your user to the kvm/libvirt groups and set up the state dir:"
    printf '  sudo usermod -aG kvm,libvirt %s\n' "$(whoami)"
    printf '  sudo install -d -m 0750 -o %s -g libvirt-qemu %s\n' "$(whoami)" "$VM_STATE_DIR"
    printf '  sudo systemctl enable --now libvirtd\n'
    echo
    warn "IMPORTANT: groups only apply to a NEW login session. Close your entire terminal/login (or SSH) session and log back in — Ctrl+D in a nested shell may not be enough."
    if have sg && getent group libvirt | grep -qw "$(whoami)"; then
      log "meanwhile, you can run immediately with: sg libvirt -c 'scripts/guest-source.sh prepare'"
    fi
  fi
  exit 0
fi

if (( ! YES )) && ! whiptail --yesno "Install host packages and configure KVM/libvirt?

  ${pkg_cmd[*]} ${pkgs[*]}

Sudo will prompt for your password." 12 78; then
  echo "cancelled" >&2
  exit 1
fi

log "installing host packages (sudo will prompt):"
printf '  %s\n' "${pkg_cmd[*]} ${pkgs[*]}"
"${pkg_cmd[@]}" "${pkgs[@]}"

log "configuring groups and libvirtd:"
sudo usermod -aG kvm,libvirt "$(whoami)"
if have systemctl; then
  sudo systemctl enable --now libvirtd
fi

log "creating state directory: $VM_STATE_DIR"
sudo install -d -m 0750 -o "$(whoami)" -g libvirt-qemu "$VM_STATE_DIR"
sudo chmod g+s "$VM_STATE_DIR"
# Ensure a user-writable base for optional VM filesystem mounts (e.g. /run/media/$USER).
sudo install -d -o "$(whoami)" -g "$(whoami)" -m 0700 "/run/media/$(whoami)" 2>/dev/null || true

# Migrate the previous home-directory state (e.g. cached base.qcow2) if present
OLD_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/opencode-vm-sandbox"
if [[ "$OLD_DIR" != "$VM_STATE_DIR" && -d "$OLD_DIR" ]] && [[ -z "$(ls -A "$VM_STATE_DIR" 2>/dev/null)" ]]; then
  log "migrating existing state from $OLD_DIR -> $VM_STATE_DIR"
  if [[ -z "$(ls -A "$VM_STATE_DIR")" ]]; then
    rmdir "$VM_STATE_DIR"
    mv "$OLD_DIR" "$VM_STATE_DIR"
  else
    shopt -s dotglob nullglob
    mv "$OLD_DIR"/* "$VM_STATE_DIR"/
    shopt -u dotglob nullglob
    rmdir "$OLD_DIR"
  fi
  sudo chown -R "$(whoami):libvirt-qemu" "$VM_STATE_DIR"
  sudo chmod 2750 "$VM_STATE_DIR"
  sudo find "$VM_STATE_DIR" -type d -exec chmod 2770 {} +
fi

echo
if have newgrp; then
  warn "group membership requires a fresh login session (or 'newgrp libvirt' / 'sg libvirt -c ...')."
else
  warn "group membership requires a fresh login session (install util-linux-extra for 'newgrp')."
fi
warn "The scripts auto-detect stale groups via 'sg libvirt -c' so you can continue without logging out, but a full re-login is cleaner."
log "bootstrap complete; re-run scripts/bootstrap-host.sh to verify"
