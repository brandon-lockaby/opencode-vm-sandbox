#!/usr/bin/env bash
# Syntax/config/overlay smoke tests. Never modifies the host beyond a temp directory.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/lib/common.sh"

ROOT="$(repo_root)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

log "checking bash syntax"
for f in "$ROOT"/scripts/*.sh "$ROOT"/scripts/lib/*.sh "$ROOT"/guest/*.sh "$ROOT"/opencode-vm.sh; do
  bash -n "$f" || die "syntax error in $f"
done

log "checking python syntax"
python3 -m py_compile "$ROOT/scripts/lib/render_seed.py"

log "checking config load and overrides"
load_config
[[ "$VM_RAM_MIB" == 8192 ]] || die "unexpected default VM_RAM_MIB=$VM_RAM_MIB"
[[ "$VM_STATE_DIR" == /var/lib/libvirt/images/* ]] || die "unexpected default VM_STATE_DIR=$VM_STATE_DIR"
( export VM_RAM_MIB=4096; load_config; [[ "$VM_RAM_MIB" == 4096 ]] ) || die "env override failed"

log "checking all overlay creations specify -F qcow2"
overlay_lines="$(grep -h 'qemu-img create.*-b ' "$ROOT"/scripts/*.sh "$ROOT"/scripts/lib/*.sh || true)"
[[ -n "$overlay_lines" ]] || die "no qemu-img overlay creation found"
while IFS= read -r text; do
  [[ "$text" == *'-F qcow2'* ]] || die "missing -F qcow2 in: $text"
done <<< "$overlay_lines"

log "checking cloud-init seed rendering"
python3 "$ROOT/scripts/lib/render_seed.py" \
  --outdir "$tmp" \
  --hostname test-vm \
  --user agent \
  --ssh-key "ssh-ed25519 AAAAexample" \
  --install-script "$ROOT/guest/install-opencode.sh" \
  --opencode-version "$OPENCODE_VERSION" \
  --opencode-url "$OPENCODE_URL" \
  --opencode-sha256 "$OPENCODE_SHA256"
grep -q '^#cloud-config' "$tmp/user-data"
grep -q "OPENCODE_SHA256=$OPENCODE_SHA256" "$tmp/user-data"
grep -q 'instance-id:' "$tmp/meta-data"

if have_iso_tool; then
  log "checking seed ISO build ($(iso_builder))"
  (cd "$tmp" && build_seed_iso "$tmp")
  [[ -s "$tmp/seed.iso" ]] || die "seed ISO empty"
else
  warn "no ISO builder installed; skipped seed ISO test"
fi

if have qemu-img; then
  log "checking qcow2 overlay creation (-b/-F)"
  qemu-img create -f qcow2 "$tmp/base.qcow2" 16M >/dev/null
  qemu-img create -f qcow2 -F qcow2 -b "$tmp/base.qcow2" "$tmp/overlay.qcow2" >/dev/null
  qemu-img info --output=json "$tmp/overlay.qcow2" | grep -q "$tmp/base.qcow2" || die "overlay backing file not set"
  # Check that our actual make_overlay helper works
  make_overlay "$tmp/base.qcow2" "$tmp/helper-overlay.qcow2" >/dev/null
  [[ -f "$tmp/helper-overlay.qcow2" ]] || die "make_overlay failed"
fi

log "all checks passed"
