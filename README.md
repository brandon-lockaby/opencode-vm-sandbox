# opencode-vm-sandbox

Run [OpenCode](https://opencode.ai/) inside a local KVM VM, with an incremental path toward host-controlled capability switches (network, filesystem, USB/Bluetooth, host execution).

The core idea: **the VM gets free shell but almost no privileges or valuable data; the host holds value but almost no agent access.** All switch enforcement and its UI live on the host, never inside the agent's trust boundary.

## Status: M1 — minimal VM + OpenCode

Works today:

- Host preflight and opt-in package bootstrap (`auto` detects Arch / Fedora / Debian-family)
- qcow2 chain: `base.qcow2` → `clean.qcow2` (frozen, cold) → `session.qcow2` (writable overlay)
- Flexible guest source: `auto`, official cloud images (Ubuntu / Debian / Arch / openSUSE), any ISO (manual install), or an existing disk image (`qcow2`/`raw`/`vmdk`/`vdi`/`vpc`/`vhdx`)
- Pinned, checksum-verified OpenCode binary installed inside the guest
- One-time Web UI pairing links over a host-only SSH tunnel (no public relay)
- Basic lifecycle: `status`, `start`, `shutdown`, `stop`, `pause`, `resume`, `console`, `ip`, `ssh`, `reset`

**Not yet implemented (later milestones):** VM-scoped host firewall + realtime DNS allow/deny, `ro:<dir>` / `rw-scratch` host mounts, host command broker/drop, USB/BT passthrough switches, host control dashboard. M1 uses plain libvirt NAT with **no host mounts and no host bridge**.

## Requirements

- Linux host with hardware virtualization (`/dev/kvm`)
- `qemu`, `libvirt`, `virt-install`, `qemu-img`, `genisoimage`/`xorriso`/`mkisofs`, `curl`, `jq`, `ssh`, `python3`
- Host user in `kvm` and `libvirt` groups (re-login after adding)
- Defaults: **8 GiB RAM / 4 vCPU / 64 GiB disk**; state stored in `$XDG_DATA_HOME/opencode-vm-sandbox` (outside this repo)

## Quickstart

```bash
# 1. Check host; install packages only if you approve (sudo will prompt)
scripts/bootstrap-host.sh
scripts/bootstrap-host.sh --install      # then: newgrp libvirt (or re-login)

# 2. Pick and prepare a base image
scripts/guest-source.sh list
scripts/guest-source.sh prepare          # auto picks a cloud image for your host

# 3. Create the VM, install OpenCode via cloud-init, freeze clean.qcow2
scripts/vm-create.sh

# 4. Get a Web UI pairing link at will
scripts/pair.sh                          # Ctrl+C closes the SSH tunnel
# Open the printed http://127.0.0.1:49374/auth/connect/... link in your host browser,
# then choose your model/provider (e.g. OpenCode Go) in the Web UI.
```

## Configuration

Copy `config/user.conf.example` to `config/user.conf` (gitignored), or override via environment variables:

```bash
VM_RAM_MIB=8192 VM_DISK_GIB=64 GUEST_DISTRO=debian-13 scripts/guest-source.sh prepare
```

Key settings in `config/defaults.conf`:

| Setting | Meaning |
|---|---|
| `GUEST_SOURCE` | `auto` \| `cloud` \| `iso` \| `image` |
| `GUEST_DISTRO` | Catalog ID: `ubuntu-26.04`, `debian-13`, `arch`, `opensuse-tumbleweed` |
| `GUEST_CLOUD_URL` / `GUEST_CLOUD_SHA256` | Custom cloud image URL and optional sha256 |
| `GUEST_ISO` | ISO path or URL for `source=iso` (manual install; run `scripts/vm-create.sh --finalize` afterward) |
| `GUEST_IMAGE` | Existing disk image path or URL for `source=image` |
| `OPENCODE_VERSION` / `OPENCODE_URL` / `OPENCODE_SHA256` | Pinned binary + verification hash |
| `VM_STATE_DIR` | Host-side state directory (images, seed, SSH key) |
| `VM_PAIR_PORT` | Local host port for the pairing tunnel (default `49374`) |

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

## Image model

```
base.qcow2       <- pristine downloaded/converted image (read-only)
   ^
clean.qcow2      <- frozen after OS + OpenCode setup (read-only; cold shutdown)
   ^
session.qcow2    <- writable overlay used by the running VM
```

`scripts/vm-ctl.sh reset` destroys the VM, deletes `session.qcow2`, creates a fresh overlay from `clean.qcow2`, and boots. Nothing written during a session survives a reset. Provider/model auth is intentionally **not** baked into `clean.qcow2`; configure it in the Web UI after boot.

## Security notes

- **Pairing is local-only:** `pair.sh` forwards the guest's `127.0.0.1:49374` over SSH to your host's loopback. Do **not** use `opencode pair --remote` (it exposes the server through a public relay).
- **No host secrets or mounts:** the guest sees only its own virtual disk and NAT network. A malicious command inside the VM cannot read your host files or run host commands.
- **M1 network is unrestricted NAT:** the agent can reach the internet (needed for OpenCode Go and installing the binary). Treat anything inside the VM as disposable; don't put secrets there. M3 will add VM-scoped default-deny egress + realtime DNS allow/deny.
- **VM sudo:** the `agent` user has passwordless `sudo` *inside the disposable VM only*. Host sudo is never granted.
- **SSH key:** generated at `$VM_STATE_DIR/id_ed25519` and injected by cloud-init; kept outside the repo, used only host → VM.
- **Future control plane:** switch enforcement and the switchboard UI will be host-side (`127.0.0.1` on the host), with no credentials or reachable port from the VM.

## Roadmap

| Milestone | Scope |
|---|---|
| M0 | Host preflight + opt-in bootstrap *(done)* |
| M1 | VM creation, OpenCode install, pairing, cold frozen image *(done)* |
| M2 | Full overlay lifecycle (save/restore/snapshot/clone) + control CLI |
| M3 | VM-scoped host nftables (`FORWARD`), host DNS resolver, realtime allow/N-min/deny, host dashboard |
| M4 | `ro:<dir>` / `rw-scratch` hotplug mounts; `drop` / allowlisted host command broker |
| M5 | USB/Bluetooth passthrough toggles, complete switchboard UI |

## Troubleshooting

- `virsh: failed to connect to hypervisor`: log out/in after `usermod -aG kvm,libvirt`, or run `newgrp libvirt`; verify `systemctl is-active libvirtd`.
- Guest never gets an IP: check `virsh domifaddr opencode-sandbox` and `virsh console opencode-sandbox`; ensure `qemu-guest-agent` installed (cloud-init does this).
- AppArmor denies disk access from `/home`: either allow the path in `/etc/apparmor.d/local/usr.lib.libvirt.virt-aa-helper`, or set `VM_STATE_DIR=/var/lib/libvirt/images/opencode-vm-sandbox` in `config/user.conf` and re-run as root/libvirt group.
- Pairing link fails: confirm the tunnel is alive (`scripts/pair.sh` keeps it open until Ctrl+C) and that `opencode service status` works inside the guest.

## Tests

```bash
tests/preflight.sh    # syntax, config, seed rendering, ISO build (no host mutation)
```
