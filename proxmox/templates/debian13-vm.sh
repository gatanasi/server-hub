#!/bin/sh
set -eu

if [ "$#" -ne 1 ]; then
  echo "Usage: $0 <VMID>" >&2
  exit 1
fi

DISTRO="debian"
IMAGE_PATH="/var/lib/vz/template/iso/debian-13-generic-amd64.qcow2"

exec "$(dirname "$0")/create-vm.sh" "$1" "$DISTRO" "$IMAGE_PATH"
