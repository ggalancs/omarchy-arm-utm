#!/bin/bash
# Adds to a stock Omarchy what it lacks inside UTM: guest agent, clipboard,
# shared folder, window size and Mac keyboard. build.sh runs it while the image
# is installed. In a VM you installed yourself:  sudo bash utm/layer.sh $USER
set -euo pipefail
cd "$(dirname "$0")"

pacman -Sy --noconfirm --needed qemu-guest-agent spice-vdagent python-gobject
cp -r rootfs/. /
[ -z "${1:-}" ] || runuser -u "$1" -- cp -r /etc/skel/.local/state/omarchy/toggles/. "$(getent passwd "$1" | cut -d: -f6)/.local/state/omarchy/toggles/"

# From boot, not when the desktop first asks: UTM announces its window size only
# while this runs, and the first-boot questions come before the desktop.
systemctl add-wants multi-user.target spice-vdagentd.service
systemctl enable omarchy-utm-share.service
systemctl --global mask spice-vdagent.service
systemctl --global enable omarchy-arm-vdagent.service omarchy-utm-autosize.service
systemd-hwdb update

mkdir -p /mnt/share
grep -q ' /mnt/share ' /etc/fstab ||
  echo 'share /mnt/share 9p trans=virtio,version=9p2000.L,rw,nofail,x-systemd.automount,_netdev,msize=512000 0 0' >> /etc/fstab
