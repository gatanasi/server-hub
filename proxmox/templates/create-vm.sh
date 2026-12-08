#!/bin/sh
# Builds a Proxmox VM template from a cloud image. Run on the Proxmox host,
# usually through one of the <distro>-vm.sh wrappers next to this file.
set -eu

# --- Argument Handling ---
if [ "$#" -ne 3 ]; then
  echo "Usage: $0 <VMID> <DISTRO> <IMAGE_PATH>" >&2
  exit 1
fi

VMID="$1"
DISTRO="$2"
IMAGE_PATH="$3"

if [ ! -f "${IMAGE_PATH}" ]; then
  echo "Error: image not found: ${IMAGE_PATH}" >&2
  exit 1
fi

# --- Template Creation ---
echo "Creating VM ${VMID} for ${DISTRO} from image ${IMAGE_PATH}..."
# No VLAN tag on net0: the UniFi switch port for the Proxmox host assigns the VM network.
qm create "${VMID}" --memory 4096 --cores 4 --cpulimit 4 --name "${DISTRO}" --cpu x86-64-v4 --machine q35,viommu=intel --ostype l26 --agent enabled=1 --net0 virtio,bridge=vmbr0,firewall=1 --onboot 1 --tags "${DISTRO}"

trap '[ "$?" -eq 0 ] || echo "Error: template creation failed. Remove the half-built VM with: qm destroy ${VMID}" >&2' EXIT

# --- Secure Boot Logic ---
# Determine if Secure Boot should be enabled based on Distro
ENABLE_SECURE_BOOT="true"
if [ "${DISTRO}" = "alpine" ]; then # Add other distros here if needed
  ENABLE_SECURE_BOOT="false"
fi

# Set BIOS and EFI Disk (conditionally add pre-enrolled-keys)
# On PVE 9.x, pre-enrolled keys include the Microsoft UEFI 2023 certificates (ms-cert=2023k).
EFI_DISK_BASE="local-zfs:1,efitype=4m"
if [ "${ENABLE_SECURE_BOOT}" = "true" ]; then
  echo "Enabling Secure Boot (adding pre-enrolled keys)."
  qm set "${VMID}" --bios ovmf --efidisk0 "${EFI_DISK_BASE},pre-enrolled-keys=1"
else
  echo "Disabling Secure Boot (omitting pre-enrolled keys)."
  qm set "${VMID}" --bios ovmf --efidisk0 "${EFI_DISK_BASE}"
fi

# --- Continue with VM Configuration ---
echo "Importing disk image..."
qm disk import "${VMID}" "${IMAGE_PATH}" local-zfs

echo "Configuring storage and boot options..."
# The EFI disk took disk-0, so the imported image is disk-1.
qm set "${VMID}" --scsihw virtio-scsi-pci --scsi0 local-zfs:vm-"${VMID}"-disk-1,discard=on,ssd=1
qm set "${VMID}" --ide2 local-zfs:cloudinit
qm set "${VMID}" --ciuser "${DISTRO}"
qm set "${VMID}" --ipconfig0 ip=dhcp
qm set "${VMID}" --boot c --bootdisk scsi0
qm set "${VMID}" --serial0 socket --vga serial0

echo "Resizing disk..."
qm disk resize "${VMID}" scsi0 10G

# Converting last turns every disk into a base image, so linked clones work too.
qm template "${VMID}"
echo "VM template ${VMID} (${DISTRO}) created successfully."
