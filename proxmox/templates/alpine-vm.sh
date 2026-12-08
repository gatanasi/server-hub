#!/bin/sh

DISTRO="alpine"
IMAGE_PATH="/var/lib/vz/template/iso/alpine-3.25.0-x86_64-cloudinit-r0.qcow2"

./create-vm.sh "$1" "$DISTRO" "$IMAGE_PATH"
