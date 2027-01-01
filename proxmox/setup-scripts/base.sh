#!/bin/sh

sudo apt install -y qemu-guest-agent
sudo systemctl start qemu-guest-agent

# Daily updates from every repo the guest uses, not just main and security
sudo apt install -y unattended-upgrades
sudo install -m 644 "$(dirname "$0")/52unattended-upgrades-extra" /etc/apt/apt.conf.d/
