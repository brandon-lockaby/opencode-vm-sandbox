#!/usr/bin/env bash
# M1: prepare base.qcow2 from a cloud image, an existing disk image, or an ISO.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/guest-sources.sh"

FORCE=0
CMD="${1:-list}"
shift || true
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    *) die "unknown argument: $arg" ;;
  esac
done

load_config
ensure_state_dirs
BASE="$VM_IMAGE_DIR/base.qcow2"

case "$CMD" in
  list)
    echo "Cloud images (source=cloud or auto):"
    catalog_list
    echo
    echo "Other sources:"
    echo "  iso    GUEST_ISO=/path/or/url/to.iso   (manual OS install, VirtualBox-style)"
    echo "  image  GUEST_IMAGE=/path/or/url/to.qcow2|raw|vmdk|vdi|vhdx"
    echo
    echo "Detected host: $(detect_distro) -> auto would pick '$(auto_distro)'"
    exit 0
    ;;
  prepare) ;;
  -h|--help)
    echo "Usage: guest-source.sh [list|prepare] [--force]"
    exit 0
    ;;
  *) die "unknown command: $CMD" ;;
esac

need qemu-img
if [[ -f "$BASE" && "$FORCE" != 1 ]]; then
  die "$BASE already exists (use --force to rebuild from scratch)"
fi

MODE="$GUEST_SOURCE"
DISTRO_ID=""
ISO_PATH=""
SOURCE_URL=""
SOURCE_ALGO=""
SOURCE_CHECKSUM=""
VARIANT="$GUEST_OS_VARIANT"

if [[ "$MODE" == auto ]]; then
  DISTRO_ID="$(auto_distro)"
  if [[ "$DISTRO_ID" == *"add a URL"* ]]; then
    die "no catalog entry for host distro; set GUEST_SOURCE=cloud and GUEST_CLOUD_URL=..."
  fi
  MODE=cloud
  log "auto selected cloud image: $DISTRO_ID"
fi

case "$MODE" in
  cloud)
    if [[ -n "$GUEST_CLOUD_URL" ]]; then
      SOURCE_URL="$GUEST_CLOUD_URL"
      SOURCE_ALGO="sha256"
      SOURCE_CHECKSUM="$GUEST_CLOUD_SHA256"
    else
      DISTRO_ID="${GUEST_DISTRO:-$DISTRO_ID}"
      [[ -n "$DISTRO_ID" ]] || die "set GUEST_DISTRO to a catalog ID (run 'list') or set GUEST_CLOUD_URL"
      catalog_get "$DISTRO_ID" || die "unknown GUEST_DISTRO '$DISTRO_ID' (run 'list')"
      SOURCE_URL="$CLOUD_URL"
      SOURCE_ALGO="$CLOUD_ALGO"
      SOURCE_CHECKSUM="$CLOUD_CHECKSUM"
      [[ -n "$VARIANT" ]] || VARIANT="$CLOUD_VARIANT"
    fi
    fname="$(basename "${SOURCE_URL%%\?*}")"
    cache="$VM_CACHE_DIR/$fname"
    download_cached "$SOURCE_URL" "$cache" "$SOURCE_ALGO" "$SOURCE_CHECKSUM"
    log "converting to $BASE"
    qemu-img convert -O qcow2 "$cache" "$BASE"
    ;;
  image)
    [[ -n "$GUEST_IMAGE" ]] || die "GUEST_IMAGE is required for source=image"
    if [[ "$GUEST_IMAGE" =~ ^https?:// ]]; then
      fname="$(basename "${GUEST_IMAGE%%\?*}")"
      cache="$VM_CACHE_DIR/$fname"
      download_cached "$GUEST_IMAGE" "$cache"
      src="$cache"
    else
      src="$GUEST_IMAGE"
      [[ -f "$src" ]] || die "image not found: $src"
    fi
    log "converting $(basename "$src") to $BASE"
    qemu-img convert -O qcow2 "$src" "$BASE"
    ;;
  iso)
    [[ -n "$GUEST_ISO" ]] || die "GUEST_ISO is required for source=iso"
    if [[ "$GUEST_ISO" =~ ^https?:// ]]; then
      fname="$(basename "${GUEST_ISO%%\?*}")"
      cache="$VM_CACHE_DIR/$fname"
      download_cached "$GUEST_ISO" "$cache"
      ISO_PATH="$cache"
    else
      ISO_PATH="$(realpath "$GUEST_ISO")"
      [[ -f "$ISO_PATH" ]] || die "ISO not found: $ISO_PATH"
    fi
    log "creating blank ${VM_DISK_GIB} GiB disk for ISO install"
    qemu-img create -f qcow2 "$BASE" "${VM_DISK_GIB}G"
    ;;
  *) die "unknown GUEST_SOURCE '$MODE' (use auto|cloud|iso|image)" ;;
esac

if [[ "$MODE" != iso ]]; then
  cur_gib="$(qemu-img info --output=json "$BASE" | jq -r '.["virtual-size"] / 1073741824 | floor')"
  if (( cur_gib < VM_DISK_GIB )); then
    log "resizing virtual disk ${cur_gib}G -> ${VM_DISK_GIB}G"
    qemu-img resize "$BASE" "${VM_DISK_GIB}G"
  elif (( cur_gib > VM_DISK_GIB )); then
    warn "source image (${cur_gib}G) is larger than VM_DISK_GIB (${VM_DISK_GIB}G); not shrinking"
  fi
fi

chmod 444 "$BASE"
qemu_chgrp "$BASE"
save_state VM_NAME VM_HOSTNAME VM_USER VM_RAM_MIB VM_VCPUS VM_DISK_GIB VM_NETWORK VM_PAIR_PORT
printf 'RESOLVED_MODE=%q\nRESOLVED_DISTRO=%q\nRESOLVED_ISO=%q\nRESOLVED_VARIANT=%q\nBASE_IMAGE=%q\n' \
  "$MODE" "$DISTRO_ID" "$ISO_PATH" "$VARIANT" "$BASE" >> "$VM_STATE_FILE"

log "base image ready: $BASE"
qemu-img info "$BASE" | sed -n '1,8p' >&2
