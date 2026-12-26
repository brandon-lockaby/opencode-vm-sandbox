#!/usr/bin/env bash
# Interactive host-side control UI for opencode-vm-sandbox.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

ROOT="$(repo_root)"
SCRIPTS="$ROOT/scripts"
USE_WHIPT=0
have whiptail && [[ -t 0 && -t 1 ]] && USE_WHIPT=1

pause() {
  if [[ -t 0 ]]; then
    printf '\nPress Enter to continue... ' >&2
    read -r _ || true
  fi
}

menu() {
  local title="$1" text="$2" height="$3"; shift 3
  local tags=() arr=() i=1 choice
  while (($#)); do
    tags+=("$1")
    if (( USE_WHIPT )); then
      arr+=("$1" "$2")
    else
      printf '  %s) %s\n' "$i" "$2" >&2
      ((i++))
    fi
    shift 2
  done
  if (( USE_WHIPT )); then
    whiptail --title "$title" --menu "$text" "$height" 74 $((height - 8)) "${arr[@]}" 3>&1 1>&2 2>&3 || return 1
  else
    printf '\n%s — %s\n' "$title" "$text" >&2
    read -rp 'Choose: ' n || return 1
    [[ "$n" =~ ^[0-9]+$ ]] || return 1
    (( n >= 1 && n <= ${#tags[@]} )) || return 1
    printf '%s\n' "${tags[$((n-1))]}"
  fi
}

confirm() {
  local title="$1" text="$2"
  if (( USE_WHIPT )); then
    whiptail --title "$title" --yesno "$text" 12 74 3>&1 1>&2 2>&3
  else
    printf '\n%s — %s [y/N]: ' "$title" "$text" >&2
    read -r ans || return 1
    [[ "$ans" =~ ^[Yy] ]]
  fi
}

input() {
  local title="$1" text="$2" default="${3:-}"
  if (( USE_WHIPT )); then
    whiptail --title "$title" --inputbox "$text" 9 74 "$default" 3>&1 1>&2 2>&3 || return 1
  else
    printf '\n%s — %s [%s]: ' "$title" "$text" "$default" >&2
    read -r ans || return 1
    printf '%s\n' "${ans:-$default}"
  fi
}

run() {
  local desc="$1"; shift
  clear 2>/dev/null || true
  log "$desc"
  printf '  $ %s\n\n' "$*" >&2
  local rc=0
  "$@" || rc=$?
  if (( rc )); then
    warn "command exited with status $rc"
  else
    ok "done"
  fi
  pause
}

main_menu() {
  local choice
  while true; do
    choice="$(menu "OpenCode VM Sandbox" \
      "Host-controlled KVM sandbox — choose an action" 21 \
      "setup"     "Initial host setup (packages, groups, state dir; migrates old images)" \
      "configure" "Configure VM options (RAM, disk, guest source)" \
      "image"     "Prepare guest image (auto/cloud/iso/image)" \
      "create"    "Create VM + install OpenCode + freeze clean.qcow2" \
      "pair"      "Pair / get Web UI link" \
      "lifecycle" "VM lifecycle (run, pause, reset, console, ssh)" \
      "manage"    "Manage VMs (list, clone, snapshots, delete)" \
      "doctor"    "Doctor / diagnostics" \
      "config"    "Show current configuration" \
      "quit"      "Quit")" || return 0
    case "$choice" in
      setup)
        if confirm "Initial host setup" "Install KVM/libvirt/QEMU packages, add your user to kvm/libvirt, and create the libvirt state dir?\n\nSudo will prompt for your password."; then
          run "Bootstrap host" "$SCRIPTS/bootstrap-host.sh" --install --yes
          run "Configure options" "$SCRIPTS/bootstrap-host.sh" --configure
          warn "If you were just added to kvm/libvirt, log out of your desktop/SSH session completely and back in (or use 'sg libvirt -c ...'; the scripts auto-detect stale groups)."
          pause
        fi
        ;;
      configure)
        run "Configure VM options" "$SCRIPTS/bootstrap-host.sh" --configure
        ;;
      image)
        local src distro iso_path img_path url sha
        src="$(menu "Guest source" "How should the base image be created?" 16 \
          "auto"  "Auto-detect host distro (recommended)" \
          "cloud" "Choose an official cloud image" \
          "iso"   "Install manually from an ISO" \
          "image" "Import an existing disk image" \
          "url"   "Custom cloud image URL")" || continue
        case "$src" in
          auto)  run "Prepare base image (auto)" env GUEST_SOURCE=auto "$SCRIPTS/guest-source.sh" prepare ;;
          cloud)
            distro="$(menu "Cloud image" "Pick a distro" 18 \
              "ubuntu-26.04"         "Ubuntu 26.04 LTS" \
              "debian-13"            "Debian 13 (trixie)" \
              "arch"                 "Arch Linux" \
              "opensuse-tumbleweed"  "openSUSE Tumbleweed")" || continue
            run "Prepare base image ($distro)" env GUEST_SOURCE=cloud GUEST_DISTRO="$distro" "$SCRIPTS/guest-source.sh" prepare
            ;;
          iso)
            iso_path="$(input "ISO" "ISO path or URL")" || continue
            run "Prepare ISO install" env GUEST_SOURCE=iso GUEST_ISO="$iso_path" "$SCRIPTS/guest-source.sh" prepare
            ;;
          image)
            img_path="$(input "Disk image" "Path or URL (qcow2/raw/vmdk/vdi/vhdx)")" || continue
            run "Import disk image" env GUEST_SOURCE=image GUEST_IMAGE="$img_path" "$SCRIPTS/guest-source.sh" prepare
            ;;
          url)
            url="$(input "Cloud URL" "Cloud image URL")" || continue
            sha="$(input "SHA256" "Expected sha256 (blank to skip)")" || continue
            run "Prepare custom cloud image" env GUEST_SOURCE=cloud GUEST_CLOUD_URL="$url" GUEST_CLOUD_SHA256="$sha" "$SCRIPTS/guest-source.sh" prepare
            ;;
        esac
        ;;
      create)
        run "Create VM + install OpenCode + freeze clean image" "$SCRIPTS/vm-create.sh"
        ;;
      pair)
        choice="$(menu "Pair OpenCode" \
          "A tunnel is a temporary SSH port-forward from your host's 127.0.0.1 to the VM's OpenCode Web UI. It must stay alive while you use the link. 'Foreground' keeps it tied to this window (Ctrl+C closes it); 'Background' keeps it alive after you return to the menu." 16 \
          "foreground" "Keep tunnel open in this window (Ctrl+C when done)" \
          "background" "Keep tunnel alive in background after returning to menu" \
          "stop-tunnel" "Stop the background tunnel")" || continue
        case "$choice" in
          foreground) run "Pair (tunnel in foreground)" "$SCRIPTS/pair.sh" ;;
          background) run "Pair (background tunnel)" "$SCRIPTS/pair.sh" --keep ;;
          stop-tunnel)
            load_config
            if [[ -f "$VM_PID_FILE" ]]; then
              pid="$(cat "$VM_PID_FILE")"
              kill "$pid" 2>/dev/null || true
              rm -f "$VM_PID_FILE"
              ok "stopped tunnel pid $pid"
            else
              warn "no tunnel pid file at $VM_PID_FILE"
            fi
            pause
            ;;
        esac
        ;;
      lifecycle)
        choice="$(menu "VM lifecycle" "Power and console controls" 17 \
          "start"    "Start" \
          "shutdown" "Graceful shutdown" \
          "stop"     "Force poweroff" \
          "pause"    "Pause (suspend)" \
          "resume"   "Resume" \
          "status"   "Status / info" \
          "ip"       "Show guest IP" \
          "ssh"      "SSH into guest (interactive)" \
          "console"  "Serial console" \
          "reset"    "Reset overlay (discard session changes and boot clean)")" || continue
        run "VM $choice" "$SCRIPTS/vm-ctl.sh" "$choice"
        ;;
      manage)
        choice="$(menu "Manage VMs" "List, clone, snapshots, delete" 15 \
          "list"         "List all VMs" \
          "clone-clean"  "Clone from frozen clean.qcow2" \
          "clone-current" "Clone independent copy of current disk" \
          "snapshot"     "Create snapshot" \
          "snapshots"    "List snapshots" \
          "revert"       "Revert to snapshot" \
          "delete"       "Delete a shut-off VM")" || continue
        case "$choice" in
          list|snapshots) run "VM $choice" "$SCRIPTS/vm-ctl.sh" "$choice" ;;
          clone-clean|clone-current)
            name="$(input "Clone name" "New VM name (letters/digits/._-)")" || continue
            [[ "$name" =~ ^[a-zA-Z0-9._-]+$ ]] || { warn "invalid name"; pause; continue; }
            if [[ "$choice" == clone-clean ]]; then
              run "Clone from clean" "$SCRIPTS/vm-ctl.sh" clone "$name" --from clean
            else
              run "Clone current disk" "$SCRIPTS/vm-ctl.sh" clone "$name" --from current
            fi
            ;;
          snapshot|revert)
            name="$(input "Snapshot name" "Snapshot name")" || continue
            cmd="snapshot"; [[ "$choice" == revert ]] && cmd="snapshot-revert"
            run "Snapshot $name" "$SCRIPTS/vm-ctl.sh" "$cmd" "$name"
            ;;
          delete)
            name="$(input "Delete VM" "VM name to delete")" || continue
            if confirm "Delete VM" "Permanently delete domain '$name' and its disk?"; then
              run "Delete $name" "$SCRIPTS/vm-ctl.sh" delete "$name"
            fi
            ;;
        esac
        ;;
      doctor)
        run "Doctor" "$SCRIPTS/doctor.sh"
        ;;
      config)
        clear 2>/dev/null || true
        log "defaults.conf"
        cat "$ROOT/config/defaults.conf"
        if [[ -f "$ROOT/config/user.conf" ]]; then
          log "user.conf (overrides)"
          cat "$ROOT/config/user.conf"
        fi
        pause
        ;;
      quit)
        return 0
        ;;
    esac
  done
}

load_config
main_menu
