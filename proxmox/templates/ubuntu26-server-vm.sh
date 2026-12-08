#!/bin/sh
set -eu

if [ "$#" -ne 1 ]; then
  echo "Usage: $0 <VMID>" >&2
  exit 1
fi

DISTRO="ubuntu"
IMAGE_PATH="/var/lib/vz/template/iso/resolute-server-cloudimg-amd64.img"

exec "$(dirname "$0")/create-vm.sh" "$1" "$DISTRO" "$IMAGE_PATH"
