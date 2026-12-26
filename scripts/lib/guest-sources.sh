#!/usr/bin/env bash
# Cloud image catalog and download/verification helpers.
# Checksums are from each distro's published SHA256SUMS/SHA512SUMS (Dec 2026).

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

# Catalog fields: id|display|url|algo|checksum|os_variant
CLOUD_CATALOG=(
  "ubuntu-26.04|Ubuntu 26.04 LTS|https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-amd64.img|sha256|3deac6366b7ab3a2f0c60e96292362ec707ea245c8a5d3cbdff02f5afaa6f1c0|ubuntu26.04"
  "debian-13|Debian 13 (trixie)|https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2|sha512|95353a3ba8480eb3560ccbb6cff82738d9d0fb066cc30fff9ce8d6978468f8cb82d5b935b8f150d3f481f33dba62be6b2236e7a79111e33569762269867a2e42|debian12"
  "arch|Arch Linux|https://geo.mirror.pkgbuild.com/images/latest/Arch-Linux-x86_64-cloudimg.qcow2|sha256|3de1de012f79d1a1f7b06be245563f37074f02502361016419e3dcb35e64cb29|arch"
  "opensuse-tumbleweed|openSUSE Tumbleweed|https://download.opensuse.org/tumbleweed/appliances/openSUSE-Tumbleweed-Minimal-VM.x86_64-Cloud.qcow2|sha256|e74402b712267edb18a628d75080a71fd50666752aec23306b02a30ebd19cb96|opensuse-tumbleweed"
)

catalog_list() {
  local entry
  for entry in "${CLOUD_CATALOG[@]}"; do
    IFS='|' read -r id display url algo checksum variant <<< "$entry"
    printf '  %-22s %-22s %s\n' "$id" "$display" "$url"
  done
}

catalog_get() {
  local want="$1" entry
  for entry in "${CLOUD_CATALOG[@]}"; do
    IFS='|' read -r id display url algo checksum variant <<< "$entry"
    if [[ "$id" == "$want" ]]; then
      CLOUD_ID="$id"; CLOUD_DISPLAY="$display"; CLOUD_URL="$url"
      CLOUD_ALGO="$algo"; CLOUD_CHECKSUM="$checksum"; CLOUD_VARIANT="$variant"
      return 0
    fi
  done
  return 1
}

auto_distro() {
  local id like ver
  read -r id like ver < <(detect_distro)
  case "${id}-${ver}" in
    ubuntu-26.04) echo "ubuntu-26.04" ;;
    ubuntu-*)     echo "ubuntu-26.04" ;;
    debian-13)    echo "debian-13" ;;
    debian-*)     echo "debian-13" ;;
    arch*)        echo "arch" ;;
    opensuse*)    echo "opensuse-tumbleweed" ;;
    fedora*)      echo "fedora (add a URL via GUEST_CLOUD_URL; see catalog)" ;;
    *)
      if [[ "$like" == *debian* ]]; then echo "debian-13"
      elif [[ "$like" == *rhel* ]] || [[ "$like" == *fedora* ]]; then echo "opensuse-tumbleweed"
      else echo "debian-13"
      fi
      ;;
  esac
}

verify_checksum() {
  local file="$1" algo="$2" expected="$3"
  [[ -n "$expected" ]] || { warn "no checksum for $(basename "$file"); skipping verification"; return 0; }
  case "$algo" in
    sha256) local actual; actual="$(sha256sum "$file" | awk '{print $1}')" ;;
    sha512) local actual; actual="$(sha512sum "$file" | awk '{print $1}')" ;;
    *) die "unsupported checksum algorithm: $algo" ;;
  esac
  if [[ "$actual" != "$expected" ]]; then
    die "checksum mismatch for $(basename "$file") (expected $expected, got $actual)"
  fi
  log "checksum OK ($algo)"
}

download_cached() {
  local url="$1" dest="$2" algo="${3:-}" expected="${4:-}"
  if [[ -f "$dest" ]]; then
    log "using cached download: $dest"
    if [[ -n "$expected" ]]; then verify_checksum "$dest" "$algo" "$expected"; fi
    return 0
  fi
  need curl
  log "downloading $url"
  local tmp="$dest.part"
  curl -fL --retry 3 -o "$tmp" "$url" || { rm -f "$tmp"; die "download failed: $url"; }
  if [[ -n "$expected" ]]; then
    verify_checksum "$tmp" "$algo" "$expected" || { rm -f "$tmp"; return 1; }
  fi
  mv "$tmp" "$dest"
}
