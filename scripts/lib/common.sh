#!/usr/bin/env bash
# Shared helpers for opencode-vm-sandbox.
set -euo pipefail

CONFIG_KEYS=(
  VM_NAME VM_HOSTNAME VM_USER VM_RAM_MIB VM_VCPUS VM_DISK_GIB
  VM_NETWORK VM_PAIR_PORT GUEST_SOURCE GUEST_DISTRO GUEST_CLOUD_URL
  GUEST_CLOUD_SHA256 GUEST_ISO GUEST_IMAGE GUEST_OS_VARIANT
  OPENCODE_VERSION OPENCODE_URL OPENCODE_SHA256 VM_STATE_DIR
  FIREWALL_MODE HOST_BRIDGE
)

repo_root() {
  cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd
}

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

need() {
  local missing=()
  local cmd
  for cmd in "$@"; do
    have "$cmd" || missing+=("$cmd")
  done
  if ((${#missing[@]})); then
    die "missing required tools: ${missing[*]} (run scripts/bootstrap-host.sh --install)"
  fi
}

load_config() {
  local root; root="$(repo_root)"
  local -A env_overrides=()
  local k
  for k in "${CONFIG_KEYS[@]}"; do
    if [[ -v $k ]]; then env_overrides[$k]=${!k}; fi
  done
  # shellcheck disable=SC1091
  source "$root/config/defaults.conf"
  if [[ -f "$root/config/user.conf" ]]; then
    # shellcheck disable=SC1091
    source "$root/config/user.conf"
  fi
  for k in "${CONFIG_KEYS[@]}"; do
    if [[ -v 'env_overrides[$k]' ]]; then
      printf -v "$k" '%s' "${env_overrides[$k]}"
    fi
  done
  VM_IMAGE_DIR="$VM_STATE_DIR/images"
  VM_SEED_DIR="$VM_STATE_DIR/seed"
  VM_CACHE_DIR="$VM_STATE_DIR/cache"
  VM_SSH_KEY="$VM_STATE_DIR/id_ed25519"
  VM_STATE_FILE="$VM_STATE_DIR/state.env"
}

ensure_state_dirs() {
  mkdir -p "$VM_IMAGE_DIR" "$VM_SEED_DIR" "$VM_CACHE_DIR"
  chmod 700 "$VM_STATE_DIR"
}

detect_distro() {
  local id="" like="" ver=""
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
    id="${ID:-}"; like="${ID_LIKE:-}"; ver="${VERSION_ID:-}"
  fi
  printf '%s %s %s\n' "$id" "$like" "$ver"
}

have_iso_tool() {
  have genisoimage || have xorriso || have mkisofs
}

iso_builder() {
  if have genisoimage; then echo genisoimage
  elif have xorriso; then echo xorriso
  elif have mkisofs; then echo mkisofs
  else return 1
  fi
}

build_seed_iso() {
  local outdir="$1" volid="${2:-cidata}"
  local tool; tool="$(iso_builder)" || die "no ISO builder (genisoimage/xorriso/mkisofs)"
  case "$tool" in
    genisoimage|mkisofs)
      "$tool" -quiet -output "$outdir/seed.iso" -volid "$volid" \
        -joliet -rock "$outdir/user-data" "$outdir/meta-data"
      ;;
    xorriso)
      xorriso -as mkisofs -quiet -output "$outdir/seed.iso" -volid "$volid" \
        -joliet -rock "$outdir/user-data" "$outdir/meta-data"
      ;;
  esac
}

require_kvm() {
  [[ -e /dev/kvm ]] || die "/dev/kvm missing (hardware virtualization unavailable or kvm module not loaded)"
  if ! id -nG | tr ' ' '\n' | grep -qx kvm; then
    warn "your user is not in the 'kvm' group; /dev/kvm may not be writable"
  fi
}

require_libvirt() {
  need virsh virt-install qemu-img
  virsh list --all >/dev/null 2>&1 || die "cannot connect to libvirt (is libvirtd running and user in 'libvirt' group?)"
}

vm_state() {
  virsh domstate "$VM_NAME" 2>/dev/null || echo "undefined"
}

vm_ip() {
  local ip
  ip="$(virsh domifaddr "$VM_NAME" --source agent 2>/dev/null | awk '$4 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {print $4; exit}')" || true
  if [[ -z "$ip" ]]; then
    ip="$(virsh domifaddr "$VM_NAME" --source arp 2>/dev/null | awk '$4 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {print $4; exit}')" || true
  fi
  [[ -n "$ip" ]] || return 1
  printf '%s\n' "$ip"
}

save_state() {
  : > "$VM_STATE_FILE"
  local k
  for k in "$@"; do
    printf '%s=%q\n' "$k" "${!k}" >> "$VM_STATE_FILE"
  done
}

load_state() {
  [[ -f "$VM_STATE_FILE" ]] || return 1
  # shellcheck disable=SC1090
  source "$VM_STATE_FILE"
}
