#!/usr/bin/env bash
# Interactive host-side control UI for opencode-vm-sandbox.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

ROOT="$(repo_root)"
SCRIPTS="$ROOT/scripts"
load_config
USE_WHIPT=0
have whiptail && [[ -t 0 && -t 1 ]] && USE_WHIPT=1

# Size whiptail boxes to the terminal, up to a comfortable 100x24
term_size="$(stty size 2>/dev/null || true)"
term_rows="${term_size%% *}"; term_cols="${term_size##* }"
term_rows="${term_rows:-${LINES:-24}}"; term_cols="${term_cols:-${COLUMNS:-80}}"
WT_W=$(( term_cols - 4 > 100 ? 100 : term_cols - 4 ))
WT_H=$(( term_rows - 2 > 24 ? 24 : term_rows - 2 ))
(( WT_W >= 60 )) || WT_W=60
(( WT_H >= 12 )) || WT_H=12

apply_theme() {
  case "${UI_THEME:-ocean}" in
    ocean)
      NEWT_COLORS='root=,blue window=white,blue border=cyan,blue title=black,cyan text=white,blue listbox=white,blue actsellistbox=black,white button=black,cyan entry=black,white checkbox=white,blue radiobox=white,blue scrollbar=cyan,blue'
      ;;
    matrix)
      NEWT_COLORS='root=,black window=green,black border=brightgreen,black title=black,green text=green,black listbox=green,black actsellistbox=black,green button=black,green entry=green,black checkbox=green,black radiobox=green,black scrollbar=brightgreen,black'
      ;;
    slate)
      NEWT_COLORS='root=,black window=white,blue border=yellow,blue title=black,yellow text=white,blue listbox=white,blue actsellistbox=black,white button=black,yellow entry=black,white checkbox=white,blue radiobox=white,blue scrollbar=yellow,blue'
      ;;
    rose)
      NEWT_COLORS='root=,magenta window=white,magenta border=cyan,magenta title=black,cyan text=white,magenta listbox=white,magenta actsellistbox=black,cyan button=black,cyan entry=black,white checkbox=white,magenta radiobox=white,magenta scrollbar=cyan,magenta'
      ;;
    classic|'')
      unset NEWT_COLORS
      ;;
    *)
      warn "unknown UI_THEME '$UI_THEME' (using ocean)"
      UI_THEME=ocean
      apply_theme
      return
      ;;
  esac
  export NEWT_COLORS
}
apply_theme

set_user_conf_key() {
  local key="$1" val="$2" conf="$ROOT/config/user.conf" tmp
  touch "$conf"; chmod 600 "$conf"
  tmp="$(mktemp)"
  grep -v "^${key}=" "$conf" > "$tmp" || true
  printf '%s="%s"\n' "$key" "$val" >> "$tmp"
  mv "$tmp" "$conf"
}

pause() {
  if [[ -t 0 ]]; then
    printf '\nPress Enter to continue... ' >&2
    read -r _ || true
  fi
}

menu() {
  local title="${1:-}" text="${2:-}" height="${3:-12}"
  if (( $# >= 3 )); then shift 3; else shift $#; fi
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
    local h=$(( height < WT_H ? height : WT_H ))
    whiptail --title "$title" --menu "$text" "$h" "$WT_W" $((h - 8)) "${arr[@]}" 3>&1 1>&2 2>&3 || return 1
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
    local h=$(( 12 < WT_H ? 12 : WT_H ))
    whiptail --title "$title" --yesno "$text" "$h" "$WT_W" 3>&1 1>&2 2>&3
  else
    printf '\n%s — %s [y/N]: ' "$title" "$text" >&2
    read -r ans || return 1
    [[ "$ans" =~ ^[Yy] ]]
  fi
}

input() {
  local title="$1" text="$2" default="${3:-}"
  if (( USE_WHIPT )); then
    local h=$(( 9 < WT_H ? 9 : WT_H ))
    whiptail --title "$title" --inputbox "$text" "$h" "$WT_W" "$default" 3>&1 1>&2 2>&3 || return 1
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
      "Host-controlled KVM sandbox — choose an action" 22 \
      "setup"     "Initial host setup (packages, groups, state dir; migrates old images)" \
      "configure" "Configure VM options (RAM, disk, guest source)" \
      "image"     "Prepare guest image (auto/cloud/iso/image)" \
      "create"    "Create VM + install OpenCode + freeze clean.qcow2" \
      "pair"      "Pair / get Web UI link" \
      "lifecycle" "VM lifecycle (run, pause, reset, console, ssh)" \
      "manage"    "Manage VMs (list, clone, snapshots, delete)" \
      "doctor"    "Doctor / diagnostics" \
      "nested"    "Nested virtualization (currently: $([[ ${NESTED_VIRT:-0} == 1 ]] && echo on || echo off))" \
      "mount"     "VM filesystem mount (currently: $([[ ${MOUNT_ENABLED:-1} == 1 ]] && echo on || echo off))" \
      "theme"     "Color theme (currently: ${UI_THEME:-ocean})" \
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
          "phone"      "Phone pairing: LAN link + QR code (scannable from phone)" \
          "stop-tunnel" "Stop the background tunnel")" || continue
        case "$choice" in
          foreground) run "Pair (tunnel in foreground)" "$SCRIPTS/pair.sh" ;;
          background) run "Pair (background tunnel)" "$SCRIPTS/pair.sh" --keep ;;
          phone)      run "Pair phone (LAN + QR)" "$SCRIPTS/pair.sh" --keep --lan ;;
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
      nested)
        if [[ "${NESTED_VIRT:-0}" == 1 ]]; then
          newval=0; label="off"
        else
          newval=1; label="on"
        fi
        if confirm "Nested virtualization" "Turn nested virtualization $label?\n\nThis exposes /dev/kvm + svm/vmx to the guest. Increases attack surface. Requires redefining the domain and rebooting the VM."; then
          set_user_conf_key NESTED_VIRT "$newval"
          NESTED_VIRT="$newval"
          ok "nested virt set to $label"
          if confirm "Apply now?" "Redefine the domain XML and reboot the VM now? (VM must be shut off first, or it will be shut down.)"; then
            if [[ "$(vsh virsh domstate "$VM_NAME" 2>/dev/null | tail -1 | tr -d ' ')" != "shut off" ]]; then
              run "Shutdown VM" "$SCRIPTS/vm-ctl.sh" shutdown
              # wait briefly
              for i in $(seq 1 30); do
                [[ "$(vsh virsh domstate "$VM_NAME" 2>/dev/null | tail -1 | tr -d ' ')" == "shutoff" || "$(vsh virsh domstate "$VM_NAME" 2>/dev/null | tail -1 | tr -d ' ')" == "shut off" ]] && break
                sleep 2
              done
            fi
            run "Redefine domain" "$SCRIPTS/vm-ctl.sh" redefine
            run "Start VM" "$SCRIPTS/vm-ctl.sh" start
          else
            warn "Config saved. Run 'scripts/vm-ctl.sh redefine' (shut off) then start to apply."
          fi
        fi
        pause
        ;;
      mount)
        while true; do
          cur_path="$(resolve_mount_path)"
          auto_name="$(mount_name_auto)"
          auto_base="$(mount_base_auto)"
          if [[ "${MOUNT_ENABLED:-1}" == 1 ]]; then mt_state=on; else mt_state=off; fi
          toggle_label="Toggle mount on/off (currently: $mt_state)"
          name_label="Mount name (currently: ${MOUNT_NAME:-<auto: $auto_name>})"
          base_label="Mount base dir (currently: ${MOUNT_BASE:-<auto: $auto_base>})"
          if [[ "${MOUNT_MAP_OWNER:-0}" == 1 ]]; then mo_state="map to user"; else mo_state="preserve guest"; fi
          choice="$(menu "VM filesystem mount" "Mounts the VM root FS on the host via sshfs. Empty = automatic." 18 \
            "toggle" "$toggle_label" \
            "mapowner" "Ownership: $mo_state (toggle)" \
            "name" "$name_label" \
            "base" "$base_label" \
            "mount" "Mount now" \
            "unmount" "Unmount now" \
            "status" "Show mount status" \
            "back" "Back")" || break
          case "$choice" in
            toggle)
              if [[ "${MOUNT_ENABLED:-1}" == 1 ]]; then
                set_user_conf_key MOUNT_ENABLED 0
                MOUNT_ENABLED=0
                vm_unmount || true
                ok "mount disabled"
              else
                set_user_conf_key MOUNT_ENABLED 1
                MOUNT_ENABLED=1
                ok "mount enabled"
              fi
              pause
              ;;
            mapowner)
              if [[ "${MOUNT_MAP_OWNER:-0}" == 1 ]]; then
                set_user_conf_key MOUNT_MAP_OWNER 0
                MOUNT_MAP_OWNER=0
                ok "ownership: preserve guest (root files show as root)"
              else
                set_user_conf_key MOUNT_MAP_OWNER 1
                MOUNT_MAP_OWNER=1
                ok "ownership: map to user (all files appear as you)"
              fi
              pause
              ;;
            name)
              new="$(input "Mount name" "Name of the mountpoint directory. Leave empty for auto ($auto_name)." "${MOUNT_NAME:-}")" || continue
              set_user_conf_key MOUNT_NAME "$new"
              MOUNT_NAME="$new"
              ok "mount name set to '${new:-<auto>}'"
              pause
              ;;
            base)
              new="$(input "Mount base directory" "Parent directory for the mountpoint. Leave empty for auto ($auto_base)." "${MOUNT_BASE:-}")" || continue
              set_user_conf_key MOUNT_BASE "$new"
              MOUNT_BASE="$new"
              ok "mount base set to '${new:-<auto>}'"
              pause
              ;;
            mount)
              run "Mount VM FS" "$SCRIPTS/vm-ctl.sh" mount
              ;;
            unmount)
              run "Unmount VM FS" "$SCRIPTS/vm-ctl.sh" unmount
              ;;
            status)
              run "Mount status" "$SCRIPTS/vm-ctl.sh" mount-status
              ;;
            back) break ;;
          esac
        done
        ;;

      theme)
        choice="$(menu "Color theme" "Pick a menu color theme (saved to config/user.conf)" 15 \
          "ocean"   "Ocean — blue with cyan highlights (default)" \
          "matrix"  "Matrix — green on black" \
          "slate"   "Slate — blue with amber accents" \
          "rose"    "Rose — magenta with cyan accents" \
          "classic" "Classic — original whiptail colors")" || continue
        UI_THEME="$choice"
        set_user_conf_key UI_THEME "$choice"
        apply_theme
        ok "theme set to '$choice'"
        pause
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
