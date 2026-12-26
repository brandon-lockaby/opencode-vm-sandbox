#!/usr/bin/env bash
# Syntax/config smoke tests. Never modifies the host beyond a temp directory.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/lib/common.sh"

ROOT="$(repo_root)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

log "checking bash syntax"
for f in "$ROOT"/scripts/*.sh "$ROOT"/scripts/lib/*.sh "$ROOT"/guest/*.sh; do
  bash -n "$f" || die "syntax error in $f"
done

log "checking python syntax"
python3 -m py_compile "$ROOT/scripts/lib/render_seed.py"

log "checking config load and overrides"
load_config
[[ "$VM_RAM_MIB" == 8192 ]] || die "unexpected default VM_RAM_MIB=$VM_RAM_MIB"
( export VM_RAM_MIB=4096; load_config; [[ "$VM_RAM_MIB" == 4096 ]] ) || die "env override failed"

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

log "all checks passed"
