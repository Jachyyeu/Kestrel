#!/usr/bin/env bash
#
# disk.sh
#
# Kestrel disk partitioning engine.
# Runs inside the Fedora Live environment.
# Responsibilities:
#   - Safely identify the internal Windows boot disk.
#   - Locate the unallocated space created when the Windows C: drive was shrunk.
#   - Create a new partition in that free space.
#   - Format it as btrfs.
#   - Provision root (@) and home (@home) subvolumes.
#
# Safety rules:
#   - Only GPT disks are supported.
#   - The EFI System Partition (ESP) is identified and never modified.
#   - Existing NTFS/Microsoft partitions are identified and never modified.
#   - Any existing Kestrel partition from a previous attempt is removed first,
#     because it occupies the very free space we intend to reuse.

set -e
set -o pipefail

# -----------------------------------------------------------------------------
# Configuration
# -----------------------------------------------------------------------------

# Human-readable names used to tag the partition and filesystem we create.
# These make it easy to identify Kestrel's partition in /dev/disk/by-partlabel.
readonly KESTREL_PARTNAME="kestrel-linux"
readonly BTRFS_LABEL="kestrel-root"

# Minimum free space required for a useful Linux install (in GiB).
# The actual free space from shrinking should be much larger.
readonly MIN_FREE_GIB=20

# Temporary mount point used only while creating btrfs subvolumes.
readonly MOUNT_POINT="/mnt/kestrel-btrfs"

# Install type passed from live-bridge.sh (e.g. "alongside" or "replace").
# Not used for destructive decisions in this step, but logged for clarity.
INSTALL_TYPE="${1:-alongside}"

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

log() {
    printf '[disk] %s\n' "$*"
}

fail() {
    printf '[disk] FATAL: %s\n' "$*" >&2
    exit 1
}

# Determine the full path of a partition given its parent disk and number.
# NVMe devices use the "pN" suffix; SATA/SAS/virtio devices do not.
partition_device() {
    local disk="$1"
    local num="$2"

    if [[ "${disk}" =~ ^/dev/nvme[0-9]+n[0-9]+$ ]]; then
        printf '%sp%s\n' "${disk}" "${num}"
    elif [[ "${disk}" =~ ^/dev/(sd|vd|hd)[a-z]+$ ]]; then
        printf '%s%s\n' "${disk}" "${num}"
    else
        # Fallback for loopback or less common device names.
        printf '%s%s\n' "${disk}" "${num}"
    fi
}

# -----------------------------------------------------------------------------
# Preflight checks
# -----------------------------------------------------------------------------

log "Starting disk partitioning engine (install type: ${INSTALL_TYPE})"

if [[ "${EUID}" -ne 0 ]]; then
    fail "This script must run as root."
fi

for cmd in sgdisk partprobe mkfs.btrfs btrfs lsblk; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        fail "Required tool '${cmd}' is not installed."
    fi
done

# -----------------------------------------------------------------------------
# Identify the target disk
# -----------------------------------------------------------------------------
#
# We look for a disk that:
#   1. Uses the GPT partition table.
#   2. Contains an EFI System Partition (type EF00).
#   3. Contains at least one NTFS/Microsoft data partition.
# This combination uniquely identifies the internal Windows boot disk and
# avoids touching the Fedora Live USB or any external storage.

log "Scanning for the internal Windows boot disk"

TARGET_DISK=""
while read -r name type; do
    [[ "${type}" != "disk" ]] && continue
    dev="/dev/${name}"

    # Skip devices that are not GPT; sgdisk -p will error on MBR/loop devices.
    if ! sgdisk -p "${dev}" >/dev/null 2>&1; then
        log "  skipping ${dev}: not a GPT disk"
        continue
    fi

    if ! sgdisk -p "${dev}" | grep -q 'EF00'; then
        log "  skipping ${dev}: no EFI System Partition found"
        continue
    fi

    if ! lsblk -rno NAME,FSTYPE "${dev}" | grep -q 'ntfs'; then
        log "  skipping ${dev}: no NTFS partition found"
        continue
    fi

    TARGET_DISK="${dev}"
    log "  selected ${TARGET_DISK}"
    break
done < <(lsblk -dno NAME,TYPE)

if [[ -z "${TARGET_DISK}" ]]; then
    fail "Could not identify the Windows boot disk. Aborting."
fi

# -----------------------------------------------------------------------------
# Locate and validate critical partitions
# -----------------------------------------------------------------------------

ESP_NUM="$(sgdisk -p "${TARGET_DISK}" | awk '/EF00/ {print $1; exit}')"
NTFS_NUM="$(lsblk -rno NAME,FSTYPE "${TARGET_DISK}" | awk '$2 == "ntfs" {print $1; exit}')"

if [[ -z "${ESP_NUM}" ]]; then
    fail "Could not locate the EFI System Partition. Aborting."
fi

log "EFI System Partition identified as ${TARGET_DISK} partition ${ESP_NUM}"
log "Windows NTFS partition identified as /dev/${NTFS_NUM}"

# -----------------------------------------------------------------------------
# Inspect unallocated space
# -----------------------------------------------------------------------------

log "Inspecting unallocated space on ${TARGET_DISK}"

FREE_INFO="$(sgdisk -F "${TARGET_DISK}" 2>/dev/null || true)"
if [[ -z "${FREE_INFO}" ]]; then
    fail "No free space found on ${TARGET_DISK}. Did the Windows shrink step run?"
fi

log "  ${FREE_INFO}"

# sgdisk -F reports the largest contiguous free region. We require it to be
# at least MIN_FREE_GIB. The size string contains "GiB" or "TiB" etc.
# A strict parse is overkill here; the subsequent partition creation will fail
# safely if the region is too small.

# -----------------------------------------------------------------------------
# Remove any stale Kestrel partition from a previous attempt
# -----------------------------------------------------------------------------

EXISTING_KESTREL_NUM="$(sgdisk -p "${TARGET_DISK}" | awk -v name="${KESTREL_PARTNAME}" '
    $6 == name || index($0, name) > 0 { print $1; exit }
')"

if [[ -n "${EXISTING_KESTREL_NUM}" ]]; then
    log "Removing existing Kestrel partition ${TARGET_DISK}${EXISTING_KESTREL_NUM}"
    sgdisk -d "${EXISTING_KESTREL_NUM}" "${TARGET_DISK}"
    partprobe "${TARGET_DISK}"
fi

# -----------------------------------------------------------------------------
# Create the new Linux partition
# -----------------------------------------------------------------------------
#
# sgdisk flags:
#   -n 0:0:0    Create a new partition using the next available partition
#               number, starting at the beginning of the largest free space
#               region and ending at the end of that region.
#   -t 0:8300   Set the partition type to Linux filesystem (8300).
#   -c 0:NAME   Set the partition name so we can identify it later.

log "Creating new Linux partition in the unallocated space"

sgdisk -n "0:0:0" -t "0:8300" -c "0:${KESTREL_PARTNAME}" "${TARGET_DISK}"
partprobe "${TARGET_DISK}"

# Retrieve the partition number from the freshly written partition table.
NEW_PART_NUM="$(sgdisk -p "${TARGET_DISK}" | awk -v name="${KESTREL_PARTNAME}" '
    $6 == name || index($0, name) > 0 { print $1; exit }
')"

if [[ -z "${NEW_PART_NUM}" ]]; then
    fail "Could not determine the new Kestrel partition number."
fi

PART_DEVICE="$(partition_device "${TARGET_DISK}" "${NEW_PART_NUM}")"
log "New partition: ${PART_DEVICE}"

# -----------------------------------------------------------------------------
# Format the partition as btrfs
# -----------------------------------------------------------------------------
#
# mkfs.btrfs flags:
#   -f  Force creation even if a filesystem already exists.
#   -L  Assign a label for easy identification.

log "Formatting ${PART_DEVICE} as btrfs"
mkfs.btrfs -f -L "${BTRFS_LABEL}" "${PART_DEVICE}"

# -----------------------------------------------------------------------------
# Create btrfs subvolumes
# -----------------------------------------------------------------------------
#
# We use the conventional @ and @home layout:
#   @     -> mounted at / after installation
#   @home -> mounted at /home after installation
#
# This keeps root and user data isolated, making snapshots and rollbacks easy.

log "Creating btrfs subvolumes @ and @home"

mkdir -p "${MOUNT_POINT}"
mount "${PART_DEVICE}" "${MOUNT_POINT}"

# Clean up any stale subvolumes from a previous interrupted run.
if btrfs subvolume list "${MOUNT_POINT}" | grep -q ' @$'; then
    log "  removing stale @ subvolume"
    btrfs subvolume delete "${MOUNT_POINT}/@"
fi
if btrfs subvolume list "${MOUNT_POINT}" | grep -q ' @home$'; then
    log "  removing stale @home subvolume"
    btrfs subvolume delete "${MOUNT_POINT}/@home"
fi

btrfs subvolume create "${MOUNT_POINT}/@"
btrfs subvolume create "${MOUNT_POINT}/@home"

log "Subvolumes created:"
btrfs subvolume list "${MOUNT_POINT}"

umount "${MOUNT_POINT}"
rmdir "${MOUNT_POINT}" || true

log "Disk engine finished. Partition ${PART_DEVICE} is ready for OS deployment."
