#!/bin/bash
# Builds a UTM machine from the official Omarchy ARM ISO, unmodified: the ISO
# installs itself, runs layer.sh through its own OEM step, and leaves the
# account, language, keyboard and disk password for the first boot to ask.
#
#   utm/build.sh                  make "Omarchy" and register it in UTM
#   utm/build.sh "Another name"   the same, under another name
#   DEST_DIR=dist utm/build.sh    write the bundle there instead of registering it
#
# Needs: brew install qemu, and 20 GB of free disk. Takes a few minutes.
set -euo pipefail

VERSION=4.6.1
SHA256=22a8bed537f8983c06c2ce262f73810ea6f382ffd48807b1df221e48e2f0c37d
INSTALL_LIMIT=1800   # seconds; an install takes two or three minutes

cd "$(dirname "$0")/.."
NAME=${1:-Omarchy}
ISO=dl/omarchy-$VERSION-aarch64.iso
EFI=$(brew --prefix qemu)/share/qemu/edk2-aarch64-code.fd
[ -f "$EFI" ] || { echo "!! QEMU is missing: brew install qemu" >&2; exit 1; }

echo "==> 1/4 the official ISO"
mkdir -p dl vm
if [ ! -f "$ISO" ]; then
  curl -fL -C - -o "$ISO.part" "https://iso.omarchy.org/omarchy-$VERSION-aarch64.iso"
  mv "$ISO.part" "$ISO"
fi
echo "$SHA256  $ISO" | shasum -a 256 -c -

echo "==> 2/4 the answers drive"
WORK=$(mktemp -d "$PWD/vm/install.XXXXXX")
mkdir "$WORK/cidata"
cp utm/user_configuration.json "$WORK/cidata/"
: > "$WORK/cidata/defer-provisioning"
echo "instance-id: omarchy-utm" > "$WORK/cidata/meta-data"
# cloud-init puts the layer where the installer looks for a maker's setup scripts.
PAYLOAD=$(COPYFILE_DISABLE=1 tar -czhf - -C utm layer.sh rootfs | base64 | tr -d '\n')
cat > "$WORK/cidata/user-data" <<YAML
#cloud-config
users: []
write_files:
  - path: /usr/share/omarchy-iso/oem/scripts/utm.sh
    content: |
      set -euo pipefail
      d=\$(mktemp -d)
      echo $PAYLOAD | base64 -d | tar -xz --no-same-owner -C "\$d"
      bash "\$d/layer.sh"
      echo UTM_LAYER_INSTALLED > /dev/ttyAMA0
YAML
hdiutil makehybrid -quiet -iso -joliet -default-volume-name cidata -o "$WORK/cidata.iso" "$WORK/cidata"

echo "==> 3/4 installing (log: $WORK/serial.log)"
DISK=$WORK/disk.qcow2
qemu-img create -q -f qcow2 "$DISK" 80G
dd if=/dev/zero of="$WORK/efi.fd" bs=1m count=64 status=none
qemu-system-aarch64 -accel hvf -cpu host -smp 8 -m 8192 -M virt,gic-version=3 \
  -smbios "type=1,serial=ds=nocloud" -no-reboot -display none \
  -drive "if=pflash,format=raw,unit=0,readonly=on,file=$EFI" -drive "if=pflash,format=raw,unit=1,file=$WORK/efi.fd" \
  -drive "file=$DISK,format=qcow2,if=none,id=disk,discard=unmap,cache=unsafe" -device virtio-blk-pci,drive=disk,bootindex=0 \
  -drive "file=$ISO,format=raw,if=none,id=iso,media=cdrom,readonly=on" -device virtio-scsi-pci -device scsi-cd,drive=iso,bootindex=1 \
  -drive "file=$WORK/cidata.iso,format=raw,if=none,id=cidata,readonly=on" -device qemu-xhci -device usb-storage,drive=cidata \
  -device usb-kbd -device virtio-gpu-pci -device virtio-rng-pci -netdev user,id=net -device virtio-net-pci,netdev=net \
  -monitor "unix:$WORK/monitor.sock,server,nowait" -serial "file:$WORK/serial.log" &
QEMU=$!
trap 'kill $QEMU 2>/dev/null || true' EXIT
# The limit only knows a process and a clock, so a hung guest cannot extend it.
for ((s = 0; s < INSTALL_LIMIT; s += 5)); do kill -0 $QEMU 2>/dev/null || break; sleep 5; done
kill -0 $QEMU 2>/dev/null && { echo "!! the install did not finish in $INSTALL_LIMIT s" >&2; exit 1; }
wait $QEMU
# The installer also succeeds without the layer, if cloud-init never saw the drive.
grep -aq UTM_LAYER_INSTALLED "$WORK/serial.log" || { echo "!! Omarchy was installed without the UTM layer" >&2; exit 1; }

echo "==> 4/4 the UTM machine"
NOTES="Omarchy $VERSION (official ARM packages). The first boot asks for your language, keyboard and account, and your password also unlocks the disk. The left Option key is Super. Needs UTM 5; to suspend with saved state, change the display card to virtio-gpu-pci, which turns the GPU off." \
  SRC_QCOW=$DISK scripts/make-utm.sh "$NAME"
echo "The installation files are in $WORK; delete that folder once the machine boots."
