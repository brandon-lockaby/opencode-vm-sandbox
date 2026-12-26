#!/bin/sh
# Installs a pinned OpenCode binary inside the guest. No secrets are embedded.
set -eu

OPENCODE_VERSION="${OPENCODE_VERSION:-2.6.7}"
OPENCODE_URL="${OPENCODE_URL:-https://opencode.ai/files/bin/${OPENCODE_VERSION}/opencode-linux-x64.tar.gz}"
OPENCODE_SHA256="${OPENCODE_SHA256:-528ca8f31e1260ac12e3a1898227637fec5254fd0286f0b56dbe740b8ba87217}"

arch="$(uname -m)"
case "$arch" in
  x86_64) target="opencode-linux-x64.tar.gz" ;;
  aarch64|arm64) target="opencode-linux-arm64.tar.gz" ;;
  *) echo "unsupported guest architecture: $arch" >&2; exit 1 ;;
esac
# Allow config URL to override arch selection only if explicitly set
if [ -z "${OPENCODE_URL:-}" ]; then
  OPENCODE_URL="https://opencode.ai/files/bin/${OPENCODE_VERSION}/${target}"
fi

for cmd in curl tar sha256sum install; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "missing $cmd" >&2; exit 1; }
done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT INT TERM

echo "installing OpenCode ${OPENCODE_VERSION} (${arch})"
curl -fsSL "$OPENCODE_URL" -o "$tmp/opencode.tar.gz"
printf '%s  %s\n' "$OPENCODE_SHA256" "$tmp/opencode.tar.gz" | sha256sum -c -
tar -xzf "$tmp/opencode.tar.gz" -C "$tmp"
install -m 0755 "$tmp/opencode" /usr/local/bin/opencode
opencode --version
