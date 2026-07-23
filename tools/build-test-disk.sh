#!/usr/bin/env bash
#
# build-test-disk.sh — build a replica of the Kestrel test machine's disk
# for the e2e QEMU test: ESP + fake NTFS "C:" + gap + KESTREL staging
# partition (built with the exact same files stage.rs produces on Windows).
#
# Usage: build-test-disk.sh <fedora.iso> <autorun.cpio> <output.qcow2>
set -euo pipefail

ISO="${1:?iso path}"
AUTORUN="${2:?autorun.cpio}"
OUT="${3:?output image}"
DISK_GIB=80
C_GIB=40
STAGING_GIB=5

log() { printf '[build-disk] %s\n' "$*"; }

command -v sgdisk >/dev/null || { echo "need sgdisk"; exit 1; }
command -v mkfs.vfat >/dev/null || { echo "need dosfstools"; exit 1; }
command -v mkfs.ntfs >/dev/null || { echo "need ntfs-3g"; exit 1; }
command -v bsdtar >/dev/null || { echo "need libarchive-tools"; exit 1; }

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

log "Verifying ISO SHA256"
echo "c8295961d4c41adbf785a31a17c21a971d3b7415fda72dcad0c11c49577bf03a  $ISO" | sha256sum -c -

RAW="$WORK/disk.raw"
log "Creating ${DISK_GIB}G sparse raw disk"
truncate -s "${DISK_GIB}G" "$RAW"

# --- Partition layout (mirrors the real machine after a 40G shrink) ---
# p1: ESP 512MiB (vfat, esp flag)
# p2: fake C: 40GiB (ntfs)
# p3: KESTREL staging 5GiB at the END of the disk (vfat, label KESTREL)
# free space between C: and staging = what disk.sh will claim for Fedora
log "Partitioning"
sgdisk -Z "$RAW"
sgdisk -n 1:1M:+512M -t 1:EF00 -c 1:"ESP" "$RAW"
sgdisk -n 2:0:+"${C_GIB}"G -t 2:0700 -c 2:"Microsoft basic data" "$RAW"
# negative start = counted from the end of usable space
sgdisk -n 3:-"${STAGING_GIB}"G:0 -t 3:0700 -c 3:"kestrel-stage" "$RAW"
sgdisk -p "$RAW"

# --- Fill filesystems (mtools: no kernel vfat support needed) ---
log "Formatting fake C: (NTFS) via loop"
LOOP=$(losetup -f --show -P "$RAW")
mkfs.ntfs -f -L Windows "${LOOP}p2" >/dev/null
losetup -d "$LOOP"

P3_START=$(sgdisk -p "$RAW" | awk '$1 == 3 {print $2}')

log "Building ESP image"
ESP_IMG="$WORK/esp.img"
truncate -s 512M "$ESP_IMG"
mformat -i "$ESP_IMG" -F -v EFI ::
mmd -i "$ESP_IMG" ::/EFI ::/EFI/BOOT ::/EFI/Microsoft ::/EFI/Microsoft/Boot

log "Extracting ISO contents"
mkdir -p "$WORK/iso"
bsdtar -xf "$ISO" -C "$WORK/iso" EFI/BOOT boot/x86_64/loader/linux boot/x86_64/loader/initrd LiveOS/squashfs.img

mcopy -i "$ESP_IMG" "$WORK/iso/EFI/BOOT/BOOTX64.EFI" "$WORK/iso/EFI/BOOT/grubx64.efi" ::/EFI/BOOT/
awk '/const GRUB_CFG/{flag=1;next}/^"#;$/{flag=0}flag' "$REPO_ROOT/src-tauri/src/stage.rs" > "$WORK/grub.cfg"
mcopy -i "$ESP_IMG" "$WORK/grub.cfg" ::/EFI/BOOT/grub.cfg
touch "$WORK/bootmgfw.efi"
mcopy -i "$ESP_IMG" "$WORK/bootmgfw.efi" ::/EFI/Microsoft/Boot/bootmgfw.efi

log "Building KESTREL staging image (exact stage.rs layout)"
STG_IMG="$WORK/stage.img"
truncate -s "${STAGING_GIB}G" "$STG_IMG"
mformat -i "$STG_IMG" -F -v KESTREL ::
mmd -i "$STG_IMG" ::/EFI ::/EFI/BOOT ::/boot ::/LiveOS
mcopy -i "$STG_IMG" "$WORK/iso/EFI/BOOT/"*.efi ::/EFI/BOOT/
mcopy -i "$STG_IMG" "$WORK/grub.cfg" ::/EFI/BOOT/grub.cfg
mcopy -i "$STG_IMG" "$WORK/iso/boot/x86_64/loader/linux" ::/boot/vmlinuz0
cp "$WORK/iso/boot/x86_64/loader/initrd" "$WORK/initrd.img"
cat "$AUTORUN" >> "$WORK/initrd.img"   # same append stage.rs performs
mcopy -i "$STG_IMG" "$WORK/initrd.img" ::/boot/initrd.img
mcopy -i "$STG_IMG" "$WORK/iso/LiveOS/squashfs.img" ::/LiveOS/squashfs.img

for f in live-bridge.sh disk.sh bootstrap.sh drivers.sh bootloader.sh network.sh first-boot.sh first-boot.desktop; do
    mcopy -i "$STG_IMG" "$REPO_ROOT/scripts/linux/$f" "::/$f"
done
cat > "$WORK/install-config.json" << 'JSON'
{
  "installType": "dualboot",
  "softwarePack": "gaming",
  "credentials": { "username": "kestreltest", "password": "KestrelTest123" },
  "partitionSize": 40,
  "wifiSSID": "",
  "wifiPassword": "",
  "gpuVendor": "Unknown"
}
JSON
mcopy -i "$STG_IMG" "$WORK/install-config.json" ::/install-config.json

log "Verifying staging image contents"
mdir -i "$STG_IMG" -/ :: | grep -E "vmlinuz0|initrd.img|squashfs.img|live-bridge|grub.cfg|BOOTX64" || { echo "staging image verification FAILED"; exit 1; }

log "Writing filesystems into the disk image"
dd if="$ESP_IMG" of="$RAW" bs=512 seek=2048 conv=notrunc status=none
dd if="$STG_IMG" of="$RAW" bs=512 seek="$P3_START" conv=notrunc status=none
sync

log "Converting to qcow2"
qemu-img convert -f raw -O qcow2 "$RAW" "$OUT"
log "Done: $OUT"
ls -lh "$OUT"
