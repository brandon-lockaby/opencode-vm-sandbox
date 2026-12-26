#!/usr/bin/env bash
# M2-lite: VM lifecycle, clones, snapshots, and diagnostics.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

load_config
require_libvirt

TARGET="$VM_NAME"
if [[ "${1:-}" == "--vm" ]]; then
  TARGET="${2:?--vm requires a domain name}"
  shift 2
fi
CMD="${1:-status}"
shift || true

valid_name() { [[ "$1" =~ ^[a-zA-Z0-9._-]+$ ]]; }
dom_exists() { vsh virsh domstate "$1" >/dev/null 2>&1; }
dom_state() {
  local s
  s="$(vsh virsh domstate "$1" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -1 || true)"
  printf '%s\n' "${s:-undefined}"
}
dom_ip() {
  local ip
  local awk_filter='$3 ~ /^ipv4$/ && $1 != "lo" {split($4,a,"/"); if (a[1] ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && a[1] !~ /^127\./) {print a[1]; exit}}'
  ip="$(vsh virsh domifaddr "$1" --source agent 2>/dev/null | awk "$awk_filter")" || true
  if [[ -z "$ip" ]]; then
    ip="$(vsh virsh domifaddr "$1" --source arp 2>/dev/null | awk "$awk_filter")" || true
  fi
  [[ -n "$ip" ]] || return 1
  printf '%s\n' "$ip"
}

case "$CMD" in
  list)
    vsh virsh list --all
    ;;
  status|info)
    echo "Domain: $TARGET"
    dom_state "$TARGET"
    if [[ "$(dom_state "$TARGET")" != "undefined" ]]; then
      vsh virsh dominfo "$TARGET"
    fi
    ;;
  start)
    dom_exists "$TARGET" || die "domain '$TARGET' not defined"
    vsh virsh start "$TARGET"
    if [[ "$TARGET" == "$VM_NAME" ]]; then
      auto_mount_if_enabled
    fi
    ;;
  shutdown)
    dom_exists "$TARGET" || die "domain '$TARGET' not defined"
    if [[ "$TARGET" == "$VM_NAME" ]]; then
      vm_unmount || true
    fi
    vsh virsh shutdown "$TARGET"
    ;;
  stop)
    dom_exists "$TARGET" || die "domain '$TARGET' not defined"
    if [[ "$TARGET" == "$VM_NAME" ]]; then
      vm_unmount || true
    fi
    vsh virsh destroy "$TARGET"
    ;;
  mount)
    dom_exists "$TARGET" || die "domain '$TARGET' not defined"
    vm_mount
    ;;
  unmount)
    vm_unmount
    ;;
  mount-status)
    p="$(resolve_mount_path)"
    echo "mount enabled: $MOUNT_ENABLED"
    echo "mount point:   $p"
    if mountpoint -q "$p" 2>/dev/null; then
      echo "status:        mounted"
      minfo="$(grep -F "$p" /proc/mounts 2>/dev/null | head -1 || true)"
      [[ -n "$minfo" ]] && echo "mount info:    $minfo"
      echo "directory:     $(ls -ld "$p" 2>&1)"
      echo "access test:   $(ls "$p" >/dev/null 2>&1 && echo 'OK (readable)' || echo 'FAILED (not readable)')"
    elif [[ -e "$p" ]]; then
      echo "status:        not mounted (directory exists)"
      echo "directory:     $(ls -ld "$p" 2>&1)"
    else
      echo "status:        not mounted (directory will be created on next mount)"
    fi
    ;;
  pause)
    dom_exists "$TARGET" || die "domain '$TARGET' not defined"
    vsh virsh suspend "$TARGET"
    ;;
  resume)
    dom_exists "$TARGET" || die "domain '$TARGET' not defined"
    vsh virsh resume "$TARGET"
    ;;
  console)
    dom_exists "$TARGET" || die "domain '$TARGET' not defined"
    exec vsh virsh console "$TARGET"
    ;;
  ip)
    dom_exists "$TARGET" || die "domain '$TARGET' not defined"
    dom_ip "$TARGET"
    ;;
  ssh)
    dom_exists "$TARGET" || die "domain '$TARGET' not defined"
    [[ -f "$VM_SSH_KEY" ]] || die "SSH key missing: $VM_SSH_KEY"
    ip="$(dom_ip "$TARGET")" || die "guest IP unavailable"
    ssh -i "$VM_SSH_KEY" \
      -o StrictHostKeyChecking=accept-new \
      -o "UserKnownHostsFile=$VM_STATE_DIR/known_hosts" \
      "$VM_USER@$ip" "$@"
    ;;
  reset)
    if [[ "$TARGET" != "$VM_NAME" ]]; then
      die "reset is only supported for the primary VM '$VM_NAME' (use 'clone' for others)"
    fi
    ensure_state_dirs
    load_state || true
    CLEAN="${CLEAN_IMAGE:-$VM_IMAGE_DIR/clean.qcow2}"
    SESSION="${SESSION_IMAGE:-$VM_IMAGE_DIR/session.qcow2}"
    [[ -f "$CLEAN" ]] || die "no frozen image: $CLEAN (run scripts/vm-create.sh first)"
    if [[ "$(dom_state "$TARGET")" != "shut off" ]] && dom_exists "$TARGET"; then
      vm_unmount || true
      vsh virsh destroy "$TARGET" >/dev/null
    fi
    step "reset" "discarding $SESSION and creating a fresh overlay from $CLEAN"
    make_overlay "$CLEAN" "$SESSION"
    if ! dom_exists "$TARGET"; then
      write_domain_xml "$SESSION" "" "none" > "$VM_XML_FILE"
      vsh virsh define "$VM_XML_FILE" >/dev/null
    fi
    ok "fresh session overlay ready; booting $TARGET"
    vsh virsh start "$TARGET"
    auto_mount_if_enabled
    ;;
  clone)
    NEW="${1:-}"
    [[ -n "$NEW" ]] || die "usage: vm-ctl.sh clone <new-name> [--from clean|current] [--start]"
    valid_name "$NEW" || die "invalid VM name '$NEW' (use letters, digits, '.', '_', '-')"
    shift
    FROM="clean"; DO_START=0
    while (($#)); do
      case "$1" in
        --from) FROM="${2:?--from requires clean|current}"; shift 2 ;;
        --start) DO_START=1; shift ;;
        *) die "unknown clone option: $1" ;;
      esac
    done
    [[ "$FROM" == clean || "$FROM" == current ]] || die "--from must be 'clean' or 'current'"
    dom_exists "$NEW" && die "domain '$NEW' already exists"
    ensure_state_dirs
    DEST="$VM_IMAGE_DIR/$NEW.qcow2"
    [[ ! -f "$DEST" ]] || die "disk already exists: $DEST"
    if [[ "$FROM" == clean ]]; then
      CLEAN="${CLEAN_IMAGE:-$VM_IMAGE_DIR/clean.qcow2}"
      [[ -f "$CLEAN" ]] || die "no frozen image: $CLEAN"
      step "clone" "creating overlay from $CLEAN -> $DEST"
      make_overlay "$CLEAN" "$DEST"
    else
      SESSION="${SESSION_IMAGE:-$VM_IMAGE_DIR/session.qcow2}"
      [[ -f "$SESSION" ]] || die "no session image: $SESSION"
      step "clone" "converting current disk $SESSION -> $DEST (independent copy)"
      qemu-img convert -O qcow2 "$SESSION" "$DEST"
      qemu_access "$DEST" 660 666
    fi
    XML="$VM_STATE_DIR/$NEW.xml"
    write_domain_xml "$DEST" "" "none" "$NEW" > "$XML"
    vsh virsh define "$XML" >/dev/null
    ok "cloned '$NEW' from $FROM (shut off)"
    (( DO_START )) && vsh virsh start "$NEW"
    ;;
  redefine)
    dom_exists "$TARGET" || die "domain '$TARGET' not defined"
    [[ "$(dom_state "$TARGET")" == "shut off" ]] || die "domain '$TARGET' must be shut off first (run 'vm-ctl.sh shutdown' or 'stop')"
    DISK="$(vsh virsh domblklist "$TARGET" --details | awk '$1 == "file" && $2 == "disk" {print $4; exit}')"
    [[ -n "$DISK" ]] || die "could not determine disk for '$TARGET'"
    XML="$VM_STATE_DIR/$TARGET.xml"
    [[ "$TARGET" == "$VM_NAME" ]] || XML="$VM_STATE_DIR/$TARGET.xml"
    step "redefine" "regenerating domain XML for '$TARGET' with current config"
    write_domain_xml "$DISK" "" "none" "$TARGET" > "$XML"
    vsh virsh undefine "$TARGET" --snapshots-metadata >/dev/null 2>&1 || true
    vsh virsh define "$XML" >/dev/null
    ok "redefined '$TARGET' (nested virt: $([[ ${NESTED_VIRT:-0} == 1 ]] && echo on || echo off))"
    ;;
  delete)
    NAME="${1:-}"
    [[ -n "$NAME" ]] || die "usage: vm-ctl.sh delete <name>"
    dom_exists "$NAME" || die "domain '$NAME' not defined"
    if [[ "$(dom_state "$NAME")" != "shut off" ]]; then
      step "delete" "shutting down '$NAME' before deletion"
      vsh virsh shutdown "$NAME" >/dev/null
      deadline=$((SECONDS + 90))
      while (( SECONDS < deadline )) && [[ "$(dom_state "$NAME")" != "shut off" ]]; do
        sleep 2
      done
      [[ "$(dom_state "$NAME")" == "shut off" ]] || die "'$NAME' did not shut down; run 'vm-ctl.sh --vm $NAME stop' and retry"
    fi
    DISK="$(vsh virsh domblklist "$NAME" --details | awk '$2 == "disk" && $3 == "file" {print $4; exit}')"
    vsh virsh undefine "$NAME" --snapshots-metadata >/dev/null
    [[ -n "$DISK" && "$DISK" == "$VM_IMAGE_DIR/"* ]] && rm -f "$DISK"
    rm -f "$VM_STATE_DIR/$NAME.xml"
    ok "deleted domain '$NAME' and its disk"
    ;;
  snapshot)
    NAME="${1:-}"
    [[ -n "$NAME" ]] || die "usage: vm-ctl.sh snapshot <snapshot-name>"
    dom_exists "$TARGET" || die "domain '$TARGET' not defined"
    vsh virsh snapshot-create-as "$TARGET" "$NAME" --description "manual snapshot" --atomic
    ok "snapshot '$NAME' created for '$TARGET'"
    ;;
  snapshots)
    dom_exists "$TARGET" || die "domain '$TARGET' not defined"
    vsh virsh snapshot-list "$TARGET"
    ;;
  snapshot-revert)
    NAME="${1:-}"
    [[ -n "$NAME" ]] || die "usage: vm-ctl.sh snapshot-revert <snapshot-name>"
    dom_exists "$TARGET" || die "domain '$TARGET' not defined"
    vsh virsh snapshot-revert "$TARGET" "$NAME"
    ok "reverted '$TARGET' to snapshot '$NAME'"
    ;;
  doctor)
    exec "$(dirname "${BASH_SOURCE[0]}")/doctor.sh"
    ;;
  -h|--help)
    cat <<'EOF'
Usage: vm-ctl.sh [--vm NAME] COMMAND [args...]

  list                        list all libvirt domains
  status|info                 domain state and details
  start|shutdown|stop         power controls
  pause|resume                suspend/resume
  console | ip | ssh [cmd]    access guest
  mount | unmount | mount-status  host-side VM filesystem mount (sshfs)
  redefine                    regenerate domain XML from current disk + config (shut off)
  reset                       discard session overlay, boot fresh from clean.qcow2
  clone NAME [--from clean|current] [--start]
                              create another VM (overlay from clean, or full copy of current)
  delete NAME                 remove a shut-off VM and its disk
  snapshot NAME               create a libvirt snapshot for the target VM
  snapshots                   list snapshots
  snapshot-revert NAME        revert to a snapshot
  doctor                      host/VM diagnostics

Use --vm NAME to target a clone, e.g. vm-ctl.sh --vm myclone start
EOF
    ;;
  *) die "unknown command: $CMD (run with --help)" ;;
esac
