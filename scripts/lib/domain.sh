#!/usr/bin/env bash
# libvirt domain XML generator for opencode-vm-sandbox VMs.

xml_escape() {
  python3 -c 'import sys, html; print(html.escape(sys.argv[1], quote=True))' "$1"
}

# write_domain_xml <disk> [cdrom] [graphics] [domain-name]
write_domain_xml() {
  local disk="$1" cdrom="${2:-}" graphics="${3:-none}" name="${4:-$VM_NAME}"
  local disk_esc cdrom_esc=""
  disk_esc="$(xml_escape "$disk")"
  [[ -z "$cdrom" ]] || cdrom_esc="$(xml_escape "$cdrom")"
  cat <<EOF
<domain type='kvm'>
  <name>$(xml_escape "$name")</name>
  <memory unit='MiB'>${VM_RAM_MIB}</memory>
  <currentMemory unit='MiB'>${VM_RAM_MIB}</currentMemory>
  <vcpu placement='static'>${VM_VCPUS}</vcpu>
  <os>
    <type arch='x86_64' machine='q35'>hvm</type>
    <boot dev='hd'/>
  </os>
  <features>
    <acpi/>
    <apic/>
  </features>
EOF
  if [[ "${NESTED_VIRT:-0}" == "1" ]]; then
    echo "  <cpu mode='host-model'/>"
  else
    cat <<'EOF'
  <cpu mode='host-model'>
    <feature policy='disable' name='svm'/>
    <feature policy='disable' name='vmx'/>
  </cpu>
EOF
  fi
  cat <<EOF
  <clock offset='utc'/>
  <on_poweroff>destroy</on_poweroff>
  <on_reboot>restart</on_reboot>
  <on_crash>destroy</on_crash>
  <devices>
    <disk type='file' device='disk'>
      <driver name='qemu' type='qcow2'/>
      <source file='${disk_esc}'/>
      <target dev='vda' bus='virtio'/>
    </disk>
EOF
  if [[ -n "$cdrom_esc" ]]; then
    cat <<EOF
    <disk type='file' device='cdrom'>
      <driver name='qemu' type='raw'/>
      <source file='${cdrom_esc}'/>
      <target dev='sda' bus='sata'/>
      <readonly/>
    </disk>
EOF
  fi
  local graphics_xml=""
  if [[ -n "$graphics" && "$graphics" != "none" ]]; then
    graphics_xml="    <graphics type='$(xml_escape "$graphics")'/>"
  fi
  cat <<EOF
    <interface type='network'>
      <source network='$(xml_escape "$VM_NETWORK")'/>
      <model type='virtio'/>
    </interface>
    <serial type='pty'>
      <target port='0'/>
    </serial>
    <console type='pty'>
      <target type='serial' port='0'/>
    </console>
    <channel type='unix'>
      <source mode='bind'/>
      <target type='virtio' name='org.qemu.guest_agent.0'/>
    </channel>
${graphics_xml}
    <memballoon model='virtio'/>
    <rng model='virtio'>
      <backend model='random'/>
    </rng>
  </devices>
</domain>
EOF
}
