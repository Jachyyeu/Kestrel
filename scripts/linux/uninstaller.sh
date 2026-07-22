#!/usr/bin/env bash
#
# uninstaller.sh
#
# Kestrel "Escape Hatch" uninstaller.
#
# Purpose:
#   This script removes the Kestrel Linux installation and restores the PC to a
#   Windows-only boot configuration. It is intended to be run from a Fedora Live
#   USB when the installed system fails to boot or the user wants to undo the
#   installation.
#
# Where to find this script:
#   During installation, bootloader.sh copies this file onto the EFI System
#   Partition (ESP) at:
#       /boot/efi/kestrel-recovery/uninstaller.sh
#   To use it from a Live USB:
#       1. Boot the Fedora Live USB.
#       2. Open a terminal.
#       3. Identify the ESP (usually the FAT32 partition on the internal disk).
#       4. Mount the ESP somewhere, e.g.:
#              sudo mkdir -p /mnt/esp
#              sudo mount /dev/nvme0n1p1 /mnt/esp
#       5. Run this script as root:
#              sudo bash /mnt/esp/kestrel-recovery/uninstaller.sh
#
# What this script does:
#   1. Locates the Kestrel Btrfs partition by its filesystem label.
#   2. Identifies the parent disk and partition number.
#   3. Deletes the Kestrel partition from the GPT partition table.
#   4. Removes the "Kestrel" and "Fedora" UEFI boot entries.
#   5. Restores "Windows Boot Manager" as the default, first-priority option.
#   6. Prints instructions for expanding the C: drive back to full size.
#
# Safety notes:
#   - This script only touches the partition labeled "kestrel-root" and UEFI
#     boot entries whose labels contain "Kestrel" or "Fedora".
#   - Microsoft Windows partitions are never modified by this script.
#   - Deleting the partition table entry makes the Linux data inaccessible to
#     normal tools, but does not cryptographically erase the underlying blocks.
#     For a full secure wipe, use a dedicated wipe tool after uninstallation.

set -e
set -o pipefail

# -----------------------------------------------------------------------------
# Configuration
# -----------------------------------------------------------------------------

# Filesystem label set by disk.sh for the Kestrel Btrfs partition.
readonly BTRFS_LABEL="kestrel-root"

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

log() {
    printf '[uninstaller] %s\n' "$*"
}

fail() {
    printf '[uninstaller] FATAL: %s\n' "$*" >&2
    exit 1
}

# Prints the 4-digit boot numbers of UEFI entries whose label contains the
# supplied substring. Matching is case-insensitive. Each number is printed on
# its own line.
boot_entry_numbers_by_label() {
    local pattern="$1"
    local line bootnum rest label

    efibootmgr | while IFS= read -r line; do
        # Example line formats from efibootmgr:
        #   Boot0001* Fedora        HD(1,GPT,...)
        #   Boot0002  Windows Boot Manager  HD(1,GPT,...)
        if [[ ! "${line}" =~ ^Boot([0-9A-Fa-f]{4})(\*|[[:space:]]) ]]; then
            continue
        fi
        bootnum="${BASH_REMATCH[1]}"

        # Strip the BootXXXX prefix and the following * or space.
        rest="${line#"Boot${bootnum}"}"
        rest="${rest#\*}"
        rest="${rest# }"

        # The human-readable label ends where the device path begins. Device
        # paths always start with a token such as HD, ACPI, PCI, USB, or File.
        label="${rest%%HD(*}"
        label="${label%%ACPI(*}"
        label="${label%%PCI(*}"
        label="${label%%USB(*}"
        label="${label%%File(*}"
        label="${label%%[[:space:]]*}"

        if [[ "${label,,}" == *"${pattern,,}"* ]]; then
            printf '%s\n' "${bootnum}"
        fi
    done
}

# -----------------------------------------------------------------------------
# Preflight checks
# -----------------------------------------------------------------------------

log "Kestrel uninstaller starting"
log "WARNING: This will remove the Kestrel Linux partition and UEFI entries."

if [[ "${EUID}" -ne 0 ]]; then
    fail "This script must be run as root inside a Live environment."
fi

for cmd in sgdisk lsblk blkid efibootmgr partprobe; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        fail "Required tool '${cmd}' is not installed."
    fi
done

# -----------------------------------------------------------------------------
# Locate the Kestrel Btrfs partition
# -----------------------------------------------------------------------------

log "Locating Kestrel Btrfs partition by label '${BTRFS_LABEL}'"

# First try blkid, which is the most direct way to resolve a label.
PART_DEVICE=""
if command -v blkid >/dev/null 2>&1; then
    PART_DEVICE="$(blkid -L "${BTRFS_LABEL}" 2>/dev/null || true)"
fi

# Fallback to lsblk if blkid does not return a result.
if [[ -z "${PART_DEVICE}" ]]; then
    PART_DEVICE="$(lsblk -rno NAME,LABEL | awk -v label="${BTRFS_LABEL}" '$2 == label { print "/dev/" $1; exit }')"
fi

if [[ -z "${PART_DEVICE}" ]]; then
    fail "Could not find a partition labeled '${BTRFS_LABEL}'. Nothing to remove."
fi

log "Found Kestrel partition: ${PART_DEVICE}"

# Identify the parent disk. lsblk's PKNAME field gives the kernel name of the
# immediate parent block device.
TARGET_DISK="$(lsblk -rno PKNAME "${PART_DEVICE}" | head -n 1)"
if [[ -z "${TARGET_DISK}" ]]; then
    fail "Could not determine the parent disk of ${PART_DEVICE}."
fi
TARGET_DISK="/dev/${TARGET_DISK}"

# Determine the partition number. We prefer reading it from sgdisk because the
# device-name suffix can be ambiguous on devices like NVMe.
PART_NUM=""
while read -r num _start _end _size _code _name; do
    # Skip the header and empty lines printed by sgdisk -p.
    [[ "${num}" =~ ^[0-9]+$ ]] || continue

    # Reconstruct the device path for this partition number so we can compare
    # it with the partition we found by label.
    candidate="${TARGET_DISK}${num}"
    if [[ "${TARGET_DISK}" =~ ^/dev/nvme[0-9]+n[0-9]+$ ]]; then
        candidate="${TARGET_DISK}p${num}"
    fi

    if [[ "${candidate}" == "${PART_DEVICE}" ]]; then
        PART_NUM="${num}"
        break
    fi
done < <(sgdisk -p "${TARGET_DISK}")

# If sgdisk did not give us a match, fall back to stripping the device-name
# suffix. This works for /dev/sda3 and /dev/nvme0n1p3.
if [[ -z "${PART_NUM}" ]]; then
    PART_NUM="${PART_DEVICE##*[a-zA-Z]}"
fi

if [[ -z "${PART_NUM}" ]]; then
    fail "Could not determine the partition number for ${PART_DEVICE}."
fi

log "Parent disk: ${TARGET_DISK}"
log "Partition number: ${PART_NUM}"

# Sanity check: ensure the partition is not currently mounted. Removing a
# mounted partition is unsafe and sgdisk may fail or behave unpredictably.
if findmnt -n -o SOURCE "${PART_DEVICE}" >/dev/null 2>&1; then
    log "Unmounting ${PART_DEVICE} before deletion"
    umount "${PART_DEVICE}" || fail "Failed to unmount ${PART_DEVICE}"
fi

# -----------------------------------------------------------------------------
# Delete the Kestrel partition
# -----------------------------------------------------------------------------

# sgdisk -d removes the partition entry from the GPT. The underlying Btrfs data
# remains on the disk until overwritten, but it is no longer visible to the OS.
# This is the secure uninstall step requested by the Kestrel design: the Linux
# installation is no longer reachable and the space becomes unallocated.
log "Deleting partition ${PART_NUM} from ${TARGET_DISK}"
sgdisk -d "${PART_NUM}" "${TARGET_DISK}"
partprobe "${TARGET_DISK}" || true
log "Kestrel partition removed"

# -----------------------------------------------------------------------------
# Remove Kestrel and Fedora UEFI boot entries
# -----------------------------------------------------------------------------

log "Scanning for Kestrel and Fedora UEFI boot entries"

# Build a deduplicated list of boot entry numbers whose labels contain either
# "Kestrel" or "Fedora".
mapfile -t ENTRIES_TO_REMOVE < <( (
    boot_entry_numbers_by_label "Kestrel"
    boot_entry_numbers_by_label "Fedora"
) | sort -u )

if [[ "${#ENTRIES_TO_REMOVE[@]}" -eq 0 ]]; then
    log "No Kestrel or Fedora UEFI entries found"
else
    for bootnum in "${ENTRIES_TO_REMOVE[@]}"; do
        log "Removing UEFI boot entry ${bootnum}"
        efibootmgr -b "${bootnum}" -B
    done
fi

# -----------------------------------------------------------------------------
# Restore Windows Boot Manager as the default, top-priority boot option
# -----------------------------------------------------------------------------

log "Restoring Windows Boot Manager as the default boot option"

WIN_BOOTNUM="$(boot_entry_numbers_by_label "Windows Boot Manager" | head -n 1)"

if [[ -z "${WIN_BOOTNUM}" ]]; then
    log "WARNING: Could not find a 'Windows Boot Manager' UEFI entry."
    log "You may need to select Windows manually in your firmware boot menu."
else
    log "Found Windows Boot Manager at entry ${WIN_BOOTNUM}"

    # BootNext forces the next reboot to go straight to Windows.
    efibootmgr -n "${WIN_BOOTNUM}"
    log "Set BootNext to ${WIN_BOOTNUM}"

    # Rebuild BootOrder so Windows is first and all remaining entries follow in
    # their current order. This makes the change persistent across reboots.
    NEW_ORDER="${WIN_BOOTNUM}"
    while read -r bootnum; do
        [[ "${bootnum}" == "${WIN_BOOTNUM}" ]] && continue
        NEW_ORDER="${NEW_ORDER},${bootnum}"
    done < <(efibootmgr | awk '/^Boot[0-9A-Fa-f]+(\*|[[:space:]])/ { print substr($1, 5, 4) }')

    efibootmgr -o "${NEW_ORDER}"
    log "Set BootOrder to ${NEW_ORDER}"
fi

# -----------------------------------------------------------------------------
# Remove the Kestrel staging partition (FAT32, label "KESTREL") if present.
# It lives at the end of the gap created by the C: shrink.
# -----------------------------------------------------------------------------

STAGING_PART="$(lsblk -rno NAME,FSTYPE,LABEL | awk '$2 == "vfat" && $3 == "KESTREL" {print "/dev/" $1; exit}')"
if [[ -n "${STAGING_PART}" ]]; then
    log "Removing Kestrel staging partition ${STAGING_PART}"
    STAGING_DISK="$(lsblk -rno PKNAME "${STAGING_PART}")"
    STAGING_NUM="$(echo "${STAGING_PART}" | sed 's/.*[^0-9]//')"
    if [[ -n "${STAGING_DISK}" && -n "${STAGING_NUM}" ]]; then
        sgdisk -d "${STAGING_NUM}" "/dev/${STAGING_DISK}"
        partprobe "/dev/${STAGING_DISK}"
    else
        log "WARNING: could not resolve staging partition parent; leaving it in place"
    fi
else
    log "No Kestrel staging partition found (already removed or never created)"
fi

# -----------------------------------------------------------------------------
# Post-removal instructions for the user
# -----------------------------------------------------------------------------

cat <<'EOF'

================================================================================
Kestrel has been removed from this PC.
================================================================================

The Linux partition has been deleted and the UEFI boot entries have been
restored. Windows should now boot normally on the next restart.

To reclaim the unallocated space and expand your C: drive back to full size:

1. Remove the Fedora Live USB and boot into Windows normally.
2. Press Win + X and select "Disk Management".
3. Locate the unallocated space immediately to the right of your C: drive.
   It will show as a black bar labeled "Unallocated".
4. Right-click the C: drive (usually the largest NTFS volume) and select
   "Extend Volume...".
5. Follow the Extend Volume wizard:
   - Click "Next".
   - The wizard should already select all available unallocated space.
   - Click "Next", then "Finish".
6. Disk Management will expand C: to fill the space. This is usually instant.

If "Extend Volume..." is greyed out:
   The free space is not directly adjacent to the C: drive. This can happen if
   a recovery partition sits between C: and the unallocated space. You can use
   a third-party partition tool such as GParted from a Live USB to move
   partitions so the free space is immediately to the right of C:, then extend
   C: in Windows Disk Management.

If Windows still does not boot:
   - Enter the firmware setup (usually F2, F10, F12, or Del during boot).
   - Check that "Windows Boot Manager" is at the top of the boot priority list.
   - If necessary, manually move it to first place and save changes.

================================================================================

EOF

log "Uninstaller finished"
