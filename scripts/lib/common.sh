#!/usr/bin/env bash
# Shared helpers for opencode-vm-sandbox.
set -euo pipefail

# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/domain.sh"

CONFIG_KEYS=(
  VM_NAME VM_HOSTNAME VM_USER VM_RAM_MIB VM_VCPUS VM_DISK_GIB
  VM_NETWORK VM_PAIR_PORT PAIR_HOSTNAME GUEST_SOURCE GUEST_DISTRO GUEST_CLOUD_URL
  GUEST_CLOUD_SHA256 GUEST_ISO GUEST_IMAGE GUEST_OS_VARIANT
  OPENCODE_VERSION OPENCODE_URL OPENCODE_SHA256 VM_STATE_DIR
  FIREWALL_MODE HOST_BRIDGE UI_THEME MOUNT_ENABLED MOUNT_BASE MOUNT_NAME MOUNT_MAP_OWNER NESTED_VIRT
)

repo_root() {
  cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd
}

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
ok()   { printf '\033[1;32m ok:\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }
step() { local tag="$1"; shift; printf '\033[1;36m[%s]\033[0m %s\n' "$tag" "$*" >&2; }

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
  for k in "${CONFIG_KEYS[@]}"; do env_overrides[$k]=${!k-}; done
  # shellcheck disable=SC1091
  source "$root/config/defaults.conf"
  if [[ -f "$root/config/user.conf" ]]; then
    # shellcheck disable=SC1091
    source "$root/config/user.conf"
  fi
  for k in "${CONFIG_KEYS[@]}"; do
    [[ -n "${env_overrides[$k]}" ]] && printf -v "$k" '%s' "${env_overrides[$k]}"
  done
  VM_IMAGE_DIR="$VM_STATE_DIR/images"
  VM_SEED_DIR="$VM_STATE_DIR/seed"
  VM_CACHE_DIR="$VM_STATE_DIR/cache"
  VM_SSH_KEY="$VM_STATE_DIR/id_ed25519"
  VM_STATE_FILE="$VM_STATE_DIR/state.env"
  VM_XML_FILE="$VM_STATE_DIR/domain.xml"
  VM_PID_FILE="$VM_STATE_DIR/tunnel.pid"
}

# Best-effort group fix for files QEMU (libvirt-qemu) must read/write.
qemu_chgrp() {
  local target="${1:-}" group="libvirt-qemu"
  [[ -n "$target" ]] || return 0
  getent group "$group" >/dev/null || return 0
  chgrp "$group" "$target" 2>/dev/null || true
}

# Ensure QEMU can access a file: prefer libvirt-qemu group + tight mode,
# fall back to world-readable/writable if the state dir isn't group-owned.
qemu_access() {
  local target="$1" grp_mode="$2" other_mode="$3"
  qemu_chgrp "$target"
  if [[ "$(stat -c %G "$target" 2>/dev/null || true)" == "libvirt-qemu" ]]; then
    chmod "$grp_mode" "$target"
  else
    chmod "$other_mode" "$target"
  fi
}

ensure_state_dirs() {
  if [[ ! -d "$VM_STATE_DIR" ]] && ! mkdir -p "$VM_STATE_DIR" 2>/dev/null; then
    local old="${XDG_DATA_HOME:-$HOME/.local/share}/opencode-vm-sandbox"
    local hint="run 'scripts/bootstrap-host.sh --install' to create it (sudo will prompt)"
    [[ -d "$old" ]] && hint="$hint and migrate your cached image from $old"
    die "cannot create state directory $VM_STATE_DIR — $hint"
  fi
  mkdir -p "$VM_IMAGE_DIR" "$VM_SEED_DIR" "$VM_CACHE_DIR"
  chmod 750 "$VM_STATE_DIR"
  chmod 2770 "$VM_IMAGE_DIR" "$VM_SEED_DIR" "$VM_CACHE_DIR"
  local d
  for d in "$VM_STATE_DIR" "$VM_IMAGE_DIR" "$VM_SEED_DIR" "$VM_CACHE_DIR"; do
    qemu_chgrp "$d"
    # Ensure libvirt-qemu can traverse even when chgrp isn't permitted
    if [[ "$(stat -c %G "$d")" != "libvirt-qemu" ]]; then
      chmod 2775 "$d"
    fi
  done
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
  rm -f "$outdir/seed.iso"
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
  qemu_access "$outdir/seed.iso" 640 644
}

require_kvm() {
  [[ -e /dev/kvm ]] || die "/dev/kvm missing (hardware virtualization unavailable or kvm module not loaded)"
  if ! [[ -w /dev/kvm ]]; then
    die "/dev/kvm not writable by $(whoami); add your user to the 'kvm' group and start a fresh login session"
  fi
  if ! id -nG | tr ' ' '\n' | grep -qx kvm; then
    warn "current shell does not have the 'kvm' group; QEMU may fail to start"
  fi
}

# Start virsh via `sg libvirt -c` when the user's shell has stale supplementary
# groups (common after `usermod -aG libvirt` without a full re-login).
LIBVIRT_USE_SG=0
init_libvirt() {
  if have virsh && virsh list --all >/dev/null 2>&1; then
    LIBVIRT_USE_SG=0
    return 0
  fi
  if have sg && getent group libvirt | grep -qw "$(whoami)" && \
     sg libvirt -c 'virsh list --all' >/dev/null 2>&1; then
    LIBVIRT_USE_SG=1
    warn "shell has stale group membership; automatically using 'sg libvirt -c' (a full re-login fixes this permanently)"
    return 0
  fi
  if ! have virsh; then
    die "virsh not found (run scripts/bootstrap-host.sh --install)"
  fi
  if ! id -nG | tr ' ' '\n' | grep -qx libvirt; then
    die "user '$(whoami)' is not in the 'libvirt' group: run 'scripts/bootstrap-host.sh --install', then log out completely and back in"
  fi
  die "cannot connect to libvirt: check 'systemctl is-active libvirtd' and '/var/run/libvirt/libvirt-sock'"
}

vsh() {
  if (( LIBVIRT_USE_SG )); then
    local joined
    printf -v joined '%q ' "$@"
    sg libvirt -c "$joined"
  else
    "$@"
  fi
}

require_libvirt() {
  need virsh virt-install qemu-img
  init_libvirt
}

# Create a qcow2 overlay with an explicit backing format (required by qemu-img >= 10).
make_overlay() {
  local backing="$1" dest="$2"
  [[ -f "$backing" ]] || die "backing image not found: $backing"
  rm -f "$dest"
  qemu-img create -f qcow2 -F qcow2 -b "$backing" "$dest"
  qemu_access "$dest" 660 666
}

vm_state() {
  local s
  s="$(vsh virsh domstate "$VM_NAME" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -1 || true)"
  printf '%s\n' "${s:-undefined}"
}

vm_ip() {
  local ip
  # virsh domifaddr prints "<addr>/<prefix>" in column 4 (both agent and arp)
  local awk_filter='$3 ~ /^ipv4$/ && $1 != "lo" {split($4,a,"/"); if (a[1] ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && a[1] !~ /^127\./) {print a[1]; exit}}'
  ip="$(vsh virsh domifaddr "$VM_NAME" --source agent 2>/dev/null | awk "$awk_filter")" || true
  if [[ -z "$ip" ]]; then
    ip="$(vsh virsh domifaddr "$VM_NAME" --source arp 2>/dev/null | awk "$awk_filter")" || true
  fi
  [[ -n "$ip" ]] || return 1
  printf '%s\n' "$ip"
}

# Returns 0 if AppArmor's fusermount3 profile would block mounts under /run/media/.
apparmor_blocks_run_media() {
  local profile="/etc/apparmor.d/fusermount3"
  [[ -f "$profile" ]] || return 1   # no profile → not blocked
  # local override can grant it
  if [[ -f /etc/apparmor.d/local/fusermount3 ]] && grep -q '/run/media' /etc/apparmor.d/local/fusermount3 2>/dev/null; then
    return 1
  fi
  # profile itself must explicitly allow /run/media
  if grep -q '/run/media' "$profile" 2>/dev/null; then
    return 1
  fi
  return 0
}

# Capture the real user's uid/gid from /etc/passwd (not `id`, which can be
# affected by `sg libvirt` changing the primary group). Used by vm_mount so
# files always appear owned by the user, not by the libvirt group.
_VM_USER="${USER:-$(id -un)}"
export _VM_UID="$(id -u "$_VM_USER")"
export _VM_GID="$(getent passwd "$_VM_USER" | cut -d: -f4)"
export _VM_USER

mount_base_auto() {
  local user="$_VM_USER"
  # /run/media/$user is the "natural" location but AppArmor blocks it on
  # Ubuntu/Debian by default (fusermount3 profile omits /run/media/**).
  # Only use it if it's writable AND AppArmor allows it.
  if [[ -d "/run/media/$user" && -w "/run/media/$user" ]] && ! apparmor_blocks_run_media; then
    printf '/run/media/%s' "$user"
    return 0
  fi
  # ~/.local/mnt: always user-writable, AppArmor-allowed (@{HOME}/**/),
  # Dolphin-friendly (no admin:// prefix), persists across reboots.
  printf '%s/.local/mnt' "$HOME"
}

mount_name_auto() {
  local name="${VM_NAME:-}"
  [[ -n "$name" ]] || name="sandbox"
  printf '%s' "$name"
}

resolve_mount_path() {
  local base="${MOUNT_BASE:-}"
  [[ -n "$base" ]] || base="$(mount_base_auto)"
  local name="${MOUNT_NAME:-}"
  [[ -n "$name" ]] || name="$(mount_name_auto)"
  printf '%s/%s' "${base%/}" "$name"
}

guest_sftp_server() {
  local ip="${1:-}"; [[ -n "$ip" ]] || ip="$(vm_ip || true)" || return 1
  vsh ssh -T -i "$VM_SSH_KEY" \
    -o StrictHostKeyChecking=accept-new \
    -o "UserKnownHostsFile=$VM_STATE_DIR/known_hosts" \
    -o BatchMode=yes -o ConnectTimeout=5 \
    "agent@$ip" \
    'for p in /usr/lib/openssh/sftp-server /usr/libexec/openssh/sftp-server /usr/lib/ssh/sftp-server; do [ -x "$p" ] && { echo "$p"; exit 0; }; done; exit 1' 2>/dev/null
}

vm_mount() {
  (( MOUNT_ENABLED )) || { log "mount disabled (MOUNT_ENABLED=0)"; return 0; }
  have sshfs || { warn "sshfs not installed; run scripts/bootstrap-host.sh --install"; return 1; }
  local ip; ip="$(vm_ip 2>/dev/null || true)"
  [[ -n "$ip" ]] || { warn "VM has no IP yet; cannot mount"; return 1; }
  local path; path="$(resolve_mount_path)"
  local base_dir; base_dir="$(dirname "$path")"
  if [[ ! -w "$base_dir" ]]; then
    sudo -n install -d -o "$_VM_USER" -g "$_VM_USER" -m 0700 "$base_dir" 2>/dev/null || true
  fi
  mkdir -p "$base_dir"
  if mountpoint -q "$path" 2>/dev/null; then
    ok "already mounted at $path"
    return 0
  fi
  if [[ -e "$path" && -n "$(ls -A "$path" 2>/dev/null)" ]]; then
    die "mount point $path is non-empty; rename or clean it first"
  fi
  mkdir -p "$path"
  local sftp; sftp="$(guest_sftp_server "$ip" 2>/dev/null || true)"
  local opts=(
    -o "IdentityFile=$VM_SSH_KEY"
    -o "UserKnownHostsFile=$VM_STATE_DIR/known_hosts"
    -o StrictHostKeyChecking=accept-new
    -o reconnect
    -o ServerAliveInterval=15
  )
  if [[ "${MOUNT_MAP_OWNER:-0}" == "1" ]]; then
    # Map all files to the mounting user (accessible without root).
    opts+=(-o "uid=$_VM_UID" -o "gid=$_VM_GID")
  else
    # Preserve guest ownership (root files show as root).
    opts+=(-o "idmap=none")
  fi
  if [[ -n "$sftp" ]]; then
    opts+=(-o "sftp_server=/usr/bin/sudo -n $sftp")
  fi
  step "mount" "mounting VM root FS at $path"
  # Run sshfs under the user's real primary group. When the UI or scripts
  # are launched via `sg libvirt -c` (stale group workaround), the process's
  # primary group becomes libvirt (978), which leaks into the FUSE mount's
  # group_id. Wrapping in `sg` to the user's group fixes this.
  local sshfs_cmd
  printf -v sshfs_cmd 'sshfs %q %q' "agent@$ip:/" "$path"
  local o
  for o in "${opts[@]}"; do
    printf -v sshfs_cmd '%s %q' "$sshfs_cmd" "$o"
  done
  if [[ -n "$sftp" ]]; then
    printf -v sshfs_cmd '%s %q %q' "$sshfs_cmd" "-o" "sftp_server=/usr/bin/sudo -n $sftp"
  fi
  # Always run sshfs under the user's real primary group via `sg`. This
  # ensures the FUSE mount's group_id matches the user even when the script
  # is launched under `sg libvirt -c` (stale group workaround), which would
  # otherwise make group_id=978 (libvirt) and break access.
  if sg "$_VM_USER" -c "$sshfs_cmd" 2>&1; then
    ok "mounted at $path"
  else
    rmdir "$path" 2>/dev/null || true
    warn "sshfs mount failed"
    return 1
  fi
}

vm_unmount() {
  local path; path="$(resolve_mount_path)"
  if mountpoint -q "$path" 2>/dev/null; then
    step "mount" "unmounting $path"
    if fusermount3 -u "$path" 2>/dev/null || fusermount -u "$path" 2>/dev/null; then
      ok "unmounted $path"
    else
      warn "could not unmount $path (busy?)"
      return 1
    fi
  fi
}

auto_mount_if_enabled() {
  (( MOUNT_ENABLED )) || return 0
  have sshfs || return 0
  # best-effort, non-fatal, in background
  (
    local deadline=$((SECONDS + 90)) ip=""
    while (( SECONDS < deadline )); do
      ip="$(vm_ip 2>/dev/null || true)"
      [[ -n "$ip" ]] && break
      sleep 3
    done
    [[ -n "$ip" ]] || exit 0
    # wait for SSH
    local i
    for i in $(seq 1 30); do
      ssh -o BatchMode=yes -o ConnectTimeout=3 -i "$VM_SSH_KEY" -o "UserKnownHostsFile=$VM_STATE_DIR/known_hosts" "agent@$ip" true >/dev/null 2>&1 && break
      sleep 2
    done
    vm_mount >/dev/null 2>&1 || true
  ) &
  disown 2>/dev/null || true
}

save_state() {
  : > "$VM_STATE_FILE"
  local k
  for k in "$@"; do
    printf '%s=%q\n' "$k" "${!k}" >> "$VM_STATE_FILE"
  done
  chmod 600 "$VM_STATE_FILE"
}

load_state() {
  [[ -f "$VM_STATE_FILE" ]] || return 1
  # shellcheck disable=SC1090
  source "$VM_STATE_FILE"
}

# Print a single-line progress indicator every $2 seconds until $1 seconds elapse.
wait_tick() {
  local limit="${1:-60}" every="${2:-10}" start=$SECONDS last=0
  while (( SECONDS - start < limit )); do
    if (( SECONDS - last >= every )); then
      last=$SECONDS
      printf '\033[1;34m...\033[0m still waiting (%ds/%ds)\n' "$((SECONDS - start))" "$limit" >&2
    fi
    sleep 1
  done
}
