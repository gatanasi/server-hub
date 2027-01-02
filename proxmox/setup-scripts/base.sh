#!/bin/sh
set -eu

sudo apt update

# Daily updates, also from the extra repos listed in the config
sudo apt install -y unattended-upgrades
sudo install -m 644 "$(dirname "$0")/52unattended-upgrades-extra" /etc/apt/apt.conf.d/

# The agent can't start in an LXC container
if systemd-detect-virt --vm --quiet; then
  sudo apt install -y qemu-guest-agent
  sudo systemctl start qemu-guest-agent
fi
