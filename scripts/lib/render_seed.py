#!/usr/bin/env python3
"""Render a NoCloud cloud-init seed (user-data + meta-data) for the guest."""
import argparse
import shlex
from pathlib import Path


def yaml_block(text: str, indent: int = 6) -> str:
    pad = " " * indent
    lines = [pad + line if line.strip() else "" for line in text.rstrip("\n").splitlines()]
    return "\n".join(lines)


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--outdir", required=True)
    p.add_argument("--hostname", required=True)
    p.add_argument("--user", required=True)
    p.add_argument("--ssh-key", required=True)
    p.add_argument("--install-script", required=True)
    p.add_argument("--opencode-version", required=True)
    p.add_argument("--opencode-url", required=True)
    p.add_argument("--opencode-sha256", required=True)
    args = p.parse_args()

    outdir = Path(args.outdir)
    outdir.mkdir(parents=True, exist_ok=True)

    script = Path(args.install_script).read_text()
    inject = (
        f"export OPENCODE_VERSION={shlex.quote(args.opencode_version)}\n"
        f"export OPENCODE_URL={shlex.quote(args.opencode_url)}\n"
        f"export OPENCODE_SHA256={shlex.quote(args.opencode_sha256)}\n"
    )
    shebang = "#!/bin/sh\n"
    if script.startswith(shebang):
        script = shebang + inject + script[len(shebang):]
    else:
        script = inject + script

    key = args.ssh_key.strip()
    user_data = f"""#cloud-config
hostname: {args.hostname}
manage_etc_hosts: true
users:
  - name: {args.user}
    groups: [sudo, adm]
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    lock_passwd: true
    ssh_authorized_keys:
      - {key}
ssh_pwauth: false
disable_root: true
growpart:
  mode: auto
  devices: ['/']
resize_rootfs: true
packages:
  - qemu-guest-agent
write_files:
  - path: /usr/local/sbin/install-opencode.sh
    permissions: '0755'
    content: |
{yaml_block(script)}
runcmd:
  - ['/usr/local/sbin/install-opencode.sh']
"""

    meta_data = f"""instance-id: opencode-vm-sandbox-1
local-hostname: {args.hostname}
"""

    (outdir / "user-data").write_text(user_data)
    (outdir / "meta-data").write_text(meta_data)
    (outdir / "user-data").chmod(0o600)
    (outdir / "meta-data").chmod(0o644)


if __name__ == "__main__":
    main()
