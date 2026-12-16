#!/bin/bash
# Builds a UTM machine from the official Omarchy ARM ISO, unmodified: the ISO
# installs itself, runs layer.sh through its own OEM step, and leaves the
# account, language, keyboard and disk password for the first boot to ask.
#
#   utm/build.sh                  make "Omarchy" and register it in UTM
#   utm/build.sh "Another name"   the same, under another name
#   DEST_DIR=dist utm/build.sh    write the bundle there instead of registering it
#
# Needs UTM 5, brew install qemu, and 20 GB of free disk. Takes a few minutes.
set -euo pipefail

VERSION=4.6.1
SHA256=22a8bed537f8983c06c2ce262f73810ea6f382ffd48807b1df221e48e2f0c37d
INSTALL_LIMIT=1800   # seconds; an install takes under a minute on an M3 Max

die() { echo "!! $*" >&2; exit 1; }
cd "$(dirname "$0")/.."
NAME=${1:-Omarchy}
LIBRARY="$HOME/Library/Containers/com.utmapp.UTM/Data/Documents"
BUNDLE="${DEST_DIR:-$LIBRARY}/$NAME.utm"
ISO=dl/omarchy-$VERSION-aarch64.iso
EFI=$(brew --prefix qemu)/share/qemu/edk2-aarch64-code.fd
UTM=/Applications/UTM.app/Contents
CPUS=$(sysctl -n hw.perflevel0.physicalcpu)
# Half of the Mac's memory, 8 GB at most.
MEMORY=$(($(sysctl -n hw.memsize) / 2097152))
[ "$MEMORY" -le 8192 ] || MEMORY=8192

[ -f "$EFI" ] || die "QEMU is missing: brew install qemu"
case $(defaults read $UTM/Info.plist CFBundleShortVersionString 2>/dev/null) in
  "" | [0-4].*) die "UTM 5 is missing from /Applications" ;;
esac
[ ! -e "$BUNDLE" ] || die "$BUNDLE already exists; choose another name"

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
PAYLOAD=$(COPYFILE_DISABLE=1 tar -czf - -C utm layer.sh rootfs | base64 | tr -d '\n')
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
qemu-system-aarch64 -accel hvf -cpu host -smp "$CPUS" -m "$MEMORY" -M virt,gic-version=3 \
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
! kill -0 $QEMU 2>/dev/null || die "the install did not finish in $INSTALL_LIMIT s"
wait $QEMU
# The installer also succeeds without the layer, if cloud-init never saw the drive.
grep -aq UTM_LAYER_INSTALLED "$WORK/serial.log" || die "Omarchy was installed without the UTM layer"

echo "==> 4/4 the UTM machine"
ID=$(uuidgen)
mkdir -p "$BUNDLE/Data"
mv "$DISK" "$BUNDLE/Data/$ID.qcow2"
cp $UTM/Resources/qemu/edk2-arm-vars.fd "$BUNDLE/Data/efi_vars.fd"
cp utm/config.plist "$BUNDLE/"
put() { plutil -replace "$1" "$2" "$3" "$BUNDLE/config.plist"; }
put Information.Name -string "$NAME"
put Information.UUID -string "$(uuidgen)"
put System.CPUCount -integer "$CPUS"
put System.MemorySize -integer "$MEMORY"
put Drive.0.Identifier -string "$ID"
put Drive.0.ImageName -string "$ID.qcow2"
put Network.0.MacAddress -string "$(printf '02:%02X:%02X:%02X:%02X:%02X' $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256)))"
[ -n "${DEST_DIR:-}" ] || open -g -a UTM "$BUNDLE"
echo "Ready: $BUNDLE"
echo "You can delete $WORK"
