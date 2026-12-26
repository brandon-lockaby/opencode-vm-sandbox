#!/usr/bin/env bash
# M0: preflight checks and opt-in host package installation.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

INSTALL=0
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
    -h|--help)
      cat <<'EOF'
Usage: bootstrap-host.sh [--install]

Checks host virtualization support and required tools. Does not change the
system unless --install is given (which prints the exact commands first).
EOF
      exit 0
      ;;
    *) die "unknown argument: $arg" ;;
  esac
done

load_config
ensure_state_dirs

log "host: $(detect_distro)"
log "state dir: $VM_STATE_DIR"
log "planned VM: $VM_NAME ($VM_RAM_MIB MiB RAM, $VM_VCPUS vCPU, $VM_DISK_GIB GiB disk)"

# --- Hardware / KVM --------------------------------------------------------
if [[ -e /dev/kvm ]]; then
  log "/dev/kvm present"
else
  warn "/dev/kvm missing"
fi
if grep -qiE 'vmx|svm' /proc/cpuinfo; then
  log "CPU virtualization extensions present"
else
  warn "CPU virtualization extensions not detected"
fi
if id -nG | tr ' ' '\n' | grep -qx kvm; then
  log "user '$(whoami)' is in kvm group"
else
  warn "user '$(whoami)' is not in kvm group yet (needed for /dev/kvm)"
fi

# --- Capacity --------------------------------------------------------------
avail_ram_mib="$(awk '/MemAvailable/ {printf "%d", $2/1024}' /proc/meminfo)"
log "available RAM: ${avail_ram_mib} MiB (VM wants ${VM_RAM_MIB} MiB)"
if (( avail_ram_mib < VM_RAM_MIB )); then
  warn "less free RAM than VM_RAM_MIB"
fi
parent="$(dirname "$VM_STATE_DIR")"
while [[ ! -d "$parent" ]]; do parent="$(dirname "$parent")"; done
avail_disk_gib="$(df -BG --output=avail "$parent" | tail -1 | tr -dc '0-9')"
log "available disk on $parent: ${avail_disk_gib} GiB (VM wants ${VM_DISK_GIB} GiB + image overhead)"
if (( avail_disk_gib < VM_DISK_GIB + 10 )); then
  warn "low disk space for a ${VM_DISK_GIB} GiB disk"
fi

# --- Tools -----------------------------------------------------------------
required=(virsh virt-install qemu-img genisoimage curl jq ssh ssh-keygen)
# ISO builder may be xorriso or mkisofs instead of genisoimage
iso_ok=0
have_iso_tool && iso_ok=1
missing=()
for cmd in "${required[@]}"; do
  if [[ "$cmd" == genisoimage && "$iso_ok" == 1 ]]; then continue; fi
  have "$cmd" || missing+=("$cmd")
done
if ((${#missing[@]})); then
  log "missing tools: ${missing[*]}"
else
  log "all required tools present"
fi

# --- Package mapping -------------------------------------------------------
read -r id like ver < <(detect_distro)
case "$id" in
  ubuntu|debian|pop|linuxmint)
    pkg_cmd=(sudo apt-get install -y)
    pkgs=(qemu-system-x86 qemu-utils libvirt-daemon-system libvirt-clients virtinst cloud-image-utils genisoimage osinfo-db)
    ;;
  fedora|rhel|centos|rocky|alma)
    pkg_cmd=(sudo dnf install -y)
    pkgs=(qemu-kvm libvirt-daemon-config-network libvirt-daemon-kvm virt-install genisoimage libosinfo)
    ;;
  arch|manjaro|endeavouros)
    pkg_cmd=(sudo pacman -S --needed --noconfirm)
    pkgs=(qemu-base libvirt virt-install cdrtools libosinfo)
    ;;
  *)
    die "unsupported distro '$id' for automatic package install; install QEMU/libvirt/virt-install manually"
    ;;
esac

if (( ! INSTALL )); then
  if ((${#missing[@]} == 0)); then
    log "ready. Next: scripts/guest-source.sh list"
  else
    log "re-run with --install to install packages:"
    printf '  %s\n' "${pkg_cmd[*]} ${pkgs[*]}"
    echo
    log "then add your user to the kvm/libvirt groups:"
    printf '  sudo usermod -aG kvm,libvirt %s\n' "$(whoami)"
    printf '  sudo systemctl enable --now libvirtd\n'
    echo
    warn "log out and back in (or run 'newgrp libvirt') for group changes to take effect"
  fi
  exit 0
fi

log "installing host packages (sudo will prompt):"
printf '  %s\n' "${pkg_cmd[*]} ${pkgs[*]}"
"${pkg_cmd[@]}" "${pkgs[@]}"

log "configuring groups and libvirtd:"
sudo usermod -aG kvm,libvirt "$(whoami)"
if command -v systemctl >/dev/null 2>&1; then
  sudo systemctl enable --now libvirtd
fi

echo
warn "group membership requires a fresh login (or 'newgrp libvirt') before virsh works"
log "bootstrap complete; re-run scripts/bootstrap-host.sh to verify"
