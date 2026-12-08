#!/bin/sh
set -eu

if [ "$#" -ne 1 ]; then
  echo "Usage: $0 <VMID>" >&2
  exit 1
fi

DISTRO="alpine"
IMAGE_PATH="/var/lib/vz/template/iso/alpine-3.25.0-x86_64-cloudinit-r0.qcow2"

exec "$(dirname "$0")/create-vm.sh" "$1" "$DISTRO" "$IMAGE_PATH"
