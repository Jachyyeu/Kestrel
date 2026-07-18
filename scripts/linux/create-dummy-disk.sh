#!/usr/bin/env bash
#
# create-dummy-disk.sh
#
# [TEST-SIDE] Build a reality-shaped test fixture for disk.sh/run-expect.py.
# Layout: GPT with ESP + ~14GB Windows C: + ~5GB free gap + ~1GB WinRE stand-in.
# This matches real Windows 11 disks where the shrink step leaves unallocated
# space between C: and the recovery partition.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
RAW_IMG="${REPO_ROOT}/dummy_target.raw"
QCOW_IMG="${REPO_ROOT}/dummy_target.img"

SIZE_GIB=50

if [[ "${EUID}" -ne 0 ]]; then
    echo "This script must run as root (uses loop devices)." >&2
    exit 1
fi

rm -f "${RAW_IMG}" "${QCOW_IMG}"
qemu-img create -f raw "${RAW_IMG}" "${SIZE_GIB}G"

LOOPDEV="$(losetup -f --show "${RAW_IMG}")"
cleanup() {
    if [[ -n "${LOOPDEV:-}" ]]; then
        losetup -d "${LOOPDEV}" || true
    fi
}
trap cleanup EXIT

# Wipe any stale partition table and create GPT
sgdisk -Z "${LOOPDEV}"

# Partition 1: EFI System Partition (300 MiB)
sgdisk -n "1:0:+300M" -t "1:EF00" -c "1:EFI System Partition" "${LOOPDEV}"

# Partition 2: Windows C: drive (14 GiB)
sgdisk -n "2:0:+14G" -t "2:0700" -c "2:Windows" "${LOOPDEV}"

# Partition 3: WinRE stand-in (1 GiB) aligned to the end of the disk,
# leaving a ~5 GiB gap between the Windows partition (2) and the recovery
# partition (3) — matching real Windows 11 layouts.
sgdisk -n "3:-1G:0" -t "3:0700" -c "3:WinRE" "${LOOPDEV}"

partprobe "${LOOPDEV}"
sleep 1

# Format partitions
mkfs.fat -F 32 -n "EFI" "${LOOPDEV}p1"
mkfs.ntfs -f -L "Windows" "${LOOPDEV}p2"
mkfs.ntfs -f -L "WinRE" "${LOOPDEV}p3"

# Print the resulting table for the logs
sgdisk -p "${LOOPDEV}"

# Convert raw fixture to qcow2 (run-expect.py expects format=qcow2)
qemu-img convert -f raw -O qcow2 "${RAW_IMG}" "${QCOW_IMG}"
rm -f "${RAW_IMG}"

# Ensure the calling user can access the fixture even when created via sudo.
if [[ -n "${SUDO_USER:-}" ]]; then
    chown "${SUDO_USER}:" "${QCOW_IMG}"
fi

echo "Created ${QCOW_IMG}"
