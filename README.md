# opencode-vm-sandbox

Run [OpenCode](https://opencode.ai/) inside a local KVM VM, with an incremental path toward host-controlled capability switches (network, filesystem, USB/Bluetooth, host execution).

The core idea: **the VM gets free shell but almost no privileges or valuable data; the host holds value but almost no agent access.** All switch enforcement and its UI live on the host, never inside the agent's trust boundary.

## Status: M1 + interactive UI

Works today:

- Interactive host-side menu (`./opencode-vm.sh`) — setup, configuration, guest image, VM creation, pairing, lifecycle, clones/snapshots, diagnostics
- Host preflight and opt-in package bootstrap (`auto` detects Arch / Fedora / Debian-family), automatic group + libvirt state-dir setup
- qcow2 chain: `base.qcow2` → `clean.qcow2` (frozen, cold) → `session.qcow2` (writable overlay)
- Flexible guest source: `auto`, official cloud images (Ubuntu / Debian / Arch / openSUSE), any ISO (manual install), or an existing disk image (`qcow2`/`raw`/`vmdk`/`vdi`/`vpc`/`vhdx`)
- Pinned, checksum-verified OpenCode binary installed inside the guest
- One-time Web UI pairing links over a host-only SSH tunnel (no public relay), with automatic local-port selection
- Lifecycle: `status`, `start`, `shutdown`, `stop`, `pause`, `resume`, `console`, `ip`, `ssh`, `reset`, `clone`, `delete`, `snapshot`, `snapshot-revert`, `doctor`

**Not yet implemented (later milestones):** VM-scoped host firewall + realtime DNS allow/deny, `ro:<dir>` / `rw-scratch` host mounts, host command broker/drop, USB/BT passthrough switches, browser dashboard. M1 uses plain libvirt NAT with **no host mounts and no host bridge**.

## Requirements

- Linux host with hardware virtualization (`/dev/kvm`)
- `qemu`, `libvirt`, `virt-install`, `qemu-img`, `genisoimage`/`xorriso`/`mkisofs`, `curl`, `jq`, `ssh`, `python3`; `whiptail` for the interactive menu (falls back to a plain text menu)
- Host user in `kvm` and `libvirt` groups (scripts auto-detect stale groups via `sg libvirt -c`, but a full re-login is recommended)
- Defaults: **8 GiB RAM / 4 vCPU / 64 GiB disk**
- VM state lives in `/var/lib/libvirt/images/opencode-vm-sandbox` (owned by your user, group `libvirt-qemu`), so QEMU can access disks without weakening your home directory's permissions. Nothing in this repo contains secrets.

## Quickstart

### Interactive UI (recommended)

```bash
cd /path/to/opencode-vm-sandbox
./opencode-vm.sh
```

The menu prompts you through initial setup, resource/guest options, image preparation, creating the VM, pairing, lifecycle, clones/snapshots, and diagnostics.

### Command line

```bash
# 1. Check host; install packages, configure groups/libvirtd/state dir (sudo will prompt)
scripts/bootstrap-host.sh
scripts/bootstrap-host.sh --install --configure

# 2. Pick and prepare a base image
scripts/guest-source.sh list
scripts/guest-source.sh prepare          # auto picks a cloud image for your host

# 3. Create the VM, install OpenCode via cloud-init, freeze clean.qcow2
scripts/vm-create.sh

# 4. Get a Web UI pairing link at will
scripts/pair.sh                          # Ctrl+C closes the SSH tunnel
# Open the printed http://127.0.0.1:<port>/auth/connect/... link in your host browser,
# then choose your model/provider (e.g. OpenCode Go) in the Web UI.
```

`pair.sh` forwards the guest's `127.0.0.1:49374` to a free localhost port on the host (default `49375`, avoiding collision with a host OpenCode service on `49374`), runs `opencode pair` inside the VM, and rewrites the printed link to that host port. **One tunnel serves any number of links** — requesting another pairing link reuses the existing live tunnel instead of spawning duplicates. A scannable terminal QR code is printed when `python3-qrcode` is installed (included in bootstrap; optional — QR is skipped gracefully if absent, `--no-qr` to disable). `--keep` leaves the tunnel running in the background; `--lan` binds it to your host's LAN IP and prints a LAN link + QR for pairing the phone app (temporarily exposes the one-time link to your local network).

## Configuration

Use `./opencode-vm.sh` → *Configure VM options*, copy `config/user.conf.example` to `config/user.conf` (gitignored), or override via environment variables:

```bash
VM_RAM_MIB=8192 VM_DISK_GIB=64 GUEST_DISTRO=debian-13 scripts/guest-source.sh prepare
```

Key settings in `config/defaults.conf`:

| Setting | Meaning |
|---|---|
| `VM_STATE_DIR` | Host-side state directory (default `/var/lib/libvirt/images/opencode-vm-sandbox`) |
| `GUEST_SOURCE` | `auto` \| `cloud` \| `iso` \| `image` |
| `GUEST_DISTRO` | Catalog ID: `ubuntu-26.04`, `debian-13`, `arch`, `opensuse-tumbleweed` |
| `GUEST_CLOUD_URL` / `GUEST_CLOUD_SHA256` | Custom cloud image URL and optional sha256 |
| `GUEST_ISO` | ISO path or URL for `source=iso` (manual install; run `scripts/vm-create.sh --finalize` afterward) |
| `GUEST_IMAGE` | Existing disk image path or URL for `source=image` |
| `OPENCODE_VERSION` / `OPENCODE_URL` / `OPENCODE_SHA256` | Pinned binary + verification hash |
| `VM_PAIR_PORT` | Preferred local port for the pairing tunnel (default `49375`; auto-increments if busy) |
| `PAIR_HOSTNAME` | Hostname in phone/LAN links (blank = `<hostname>.local` via mDNS, else LAN IP; e.g. `myhost.local`) |
| `NESTED_VIRT` | Expose `/dev/kvm` + svm/vmx to the guest (0 = off/safer default, 1 = on). Requires redefine + reboot. |

### Manual ISO installs

`source=iso` behaves like VirtualBox: attach an ISO and install interactively:

```bash
GUEST_SOURCE=iso GUEST_ISO=/path/to/distro.iso scripts/guest-source.sh prepare
scripts/vm-create.sh                       # boots to the ISO console
virt-viewer opencode-sandbox               # or: virsh console opencode-sandbox
# install the OS, OpenCode (guest/install-opencode.sh), and the SSH key
# $VM_STATE_DIR/id_ed25519.pub for user 'agent', then shut down the guest
scripts/vm-create.sh --finalize            # freezes clean.qcow2 + creates session overlay
```

## Image & VM model

```
base.qcow2       <- pristine downloaded/converted image (read-only)
   ^
clean.qcow2      <- frozen after OS + OpenCode setup (read-only; cold shutdown)
   ^
session.qcow2    <- writable overlay used by the running VM
```

`scripts/vm-ctl.sh reset` destroys the VM, deletes `session.qcow2`, creates a fresh overlay from `clean.qcow2`, and boots. Nothing written during a session survives a reset. Provider/model auth is intentionally **not** baked into `clean.qcow2`; configure it in the Web UI after boot.

`scripts/vm-ctl.sh clone <name> [--from clean|current]` creates another VM: an overlay from `clean.qcow2`, or an independent full copy of the current disk. `snapshot <name>` / `snapshots` / `snapshot-revert <name>` use libvirt snapshots. Use `--vm <name>` with lifecycle commands to target a clone.

## Security notes

- **Pairing is local-only:** `pair.sh` forwards the guest's `127.0.0.1:49374` over SSH to your host's loopback. Do **not** use `opencode pair --remote` (it exposes the server through a public relay).
- **No host secrets or mounts:** the guest sees only its own virtual disk and NAT network. A malicious command inside the VM cannot read your host files or run host commands.
- **M1 network is unrestricted NAT:** the agent can reach the internet (needed for OpenCode Go and installing the binary). Treat anything inside the VM as disposable; don't put secrets there. M3 will add VM-scoped default-deny egress + realtime DNS allow/deny.
- **VM sudo:** the `agent` user has passwordless `sudo` *inside the disposable VM only*. Host sudo is never granted.
- **VM filesystem mount (optional, on by default):** the host can mount the VM's root filesystem via `sshfs`, read/write, using the host-held SSH key. The VM gains no access to the host. Auto-detection picks a location that works without extra setup: `~/.local/mnt/<name>` by default (AppArmor-safe, Dolphin-friendly, persists across reboots), or `/run/media/<user>/<name>` when AppArmor allows it. Toggle/rename/base/ownership in the menu or `scripts/vm-ctl.sh mount|unmount|mount-status`; empty name/base = automatic. Ownership defaults to preserving guest ownership (root files show as root); toggle to map all files to your user for password-free access. Unmounts on shutdown/reset.
- **SSH key:** generated at `$VM_STATE_DIR/id_ed25519` and injected by cloud-init; kept outside the repo, used only host → VM.
- **Future control plane:** switch enforcement and the switchboard UI will be host-side (`127.0.0.1` on the host), with no credentials or reachable port from the VM.

## Roadmap

| Milestone | Scope |
|---|---|
| M0 | Host preflight + opt-in bootstrap + interactive UI *(done)* |
| M1 | VM creation, OpenCode install, pairing, cold frozen image *(done)* |
| M2 | Full overlay lifecycle (save/restore/snapshot/clone) + control CLI *(partial: reset/clone/snapshots)* |
| M3 | VM-scoped host nftables (`FORWARD`), host DNS resolver, realtime allow/N-min/deny, host dashboard |
| M4 | `ro:<dir>` / `rw-scratch` hotplug mounts; `drop` / allowlisted host command broker |
| M5 | USB/Bluetooth passthrough toggles, complete switchboard UI |

## Troubleshooting / relogging

- **Group membership after install:** `bootstrap-host.sh --install` runs `sudo usermod -aG kvm,libvirt <user>`, which updates `/etc/group` immediately, but **your existing login session keeps its old supplementary groups**. Closing one terminal tab or pressing Ctrl+D in a nested shell is often not enough if your desktop/SSH/IDE terminal session stays alive. To apply permanently: **log out of your desktop or SSH session completely and log back in**. Meanwhile, `newgrp libvirt` works in the current shell, and all scripts automatically detect stale groups and run `virsh` via `sg libvirt -c`, so you can continue right away.
- `virsh: failed to connect to hypervisor`: check `scripts/doctor.sh`, `systemctl is-active libvirtd`, and group membership above.
- Guest never gets an IP: check `scripts/vm-ctl.sh ip` / `console`; `qemu-guest-agent` is installed by cloud-init.
- AppArmor denies disk access: keep `VM_STATE_DIR` under `/var/lib/libvirt/images` (the default) rather than under an encrypted or restricted home directory.
- Pairing link fails: confirm the tunnel is alive (`scripts/doctor.sh` shows the pid) and that the printed port matches `127.0.0.1:<port>`.

## Tests

```bash
tests/preflight.sh    # syntax, config, seed rendering, ISO build, qcow2 overlay (no host mutation)
```
