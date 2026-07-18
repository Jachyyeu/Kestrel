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
# Log the full partition table before any changes
# -----------------------------------------------------------------------------

log "Current partition table on ${TARGET_DISK}:"
sgdisk -p "${TARGET_DISK}" | while IFS= read -r line; do
    log "  ${line}"
done
lsblk -f "${TARGET_DISK}" | while IFS= read -r line; do
    log "  ${line}"
done

# -----------------------------------------------------------------------------
# Locate and validate critical partitions
# -----------------------------------------------------------------------------

ESP_NUM="$(sgdisk -p "${TARGET_DISK}" | awk '/EF00/ {print $1; exit}')"
if [[ -z "${ESP_NUM}" ]]; then
    fail "Could not locate the EFI System Partition. Aborting."
fi
log "EFI System Partition identified as ${TARGET_DISK} partition ${ESP_NUM}"

# The Windows C: drive is assumed to be the largest NTFS partition on the disk.
# This matches real Windows layouts where the main OS volume dwarfs the WinRE
# recovery partition and any other NTFS volumes.
CANDIDATES="$(lsblk -rbo NAME,FSTYPE,SIZE "${TARGET_DISK}" | awk '$2 == "ntfs" {print $1 " " $3}')"
if [[ -z "${CANDIDATES}" ]]; then
    fail "Could not locate any NTFS partition on ${TARGET_DISK}. Aborting."
fi

C_ENTRY="$(echo "${CANDIDATES}" | sort -k2 -n | tail -n 1)"
C_NAME="$(echo "${C_ENTRY}" | awk '{print $1}')"
C_NUM="$(echo "${C_NAME}" | sed 's/.*[^0-9]//')"
C_SIZE_BYTES="$(echo "${C_ENTRY}" | awk '{print $2}')"
if [[ -z "${C_NUM}" ]]; then
    fail "Could not determine the Windows C: drive partition number. Aborting."
fi
log "Windows C: partition identified as ${TARGET_DISK} partition ${C_NUM} (${C_SIZE_BYTES} bytes)"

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
# Inspect unallocated space adjacent to the Windows C: drive
# -----------------------------------------------------------------------------
#
# Real Windows 11 layouts place the unallocated region between the C: drive and
# the small WinRE recovery partition. We deliberately key on the gap immediately
# after C: rather than the largest or last free region.

log "Inspecting unallocated space adjacent to the Windows C: drive"

C_END_SECTOR="$(sgdisk -i "${C_NUM}" "${TARGET_DISK}" | awk '/Last sector/{print $3}')"
if [[ -z "${C_END_SECTOR}" ]]; then
    fail "Could not read the end sector of the Windows C: drive."
fi

NEXT_NUM="$(sgdisk -p "${TARGET_DISK}" | awk -v cnum="${C_NUM}" '
    NR > 5 && $1 ~ /^[0-9]+$/ && $1 > cnum { print $1; exit }
')"

if [[ -n "${NEXT_NUM}" ]]; then
    FREE_END_SECTOR="$(sgdisk -i "${NEXT_NUM}" "${TARGET_DISK}" | awk '/First sector/{print $3}')"
else
    FREE_END_SECTOR="$(sgdisk -E "${TARGET_DISK}")"
fi

FREE_START_SECTOR=$((C_END_SECTOR + 1))

log "  C: drive ends at sector ${C_END_SECTOR}; next region starts at sector ${FREE_END_SECTOR}"

if [[ "${FREE_START_SECTOR}" -ge "${FREE_END_SECTOR}" ]]; then
    fail "No unallocated space found immediately after the Windows C: drive. Did the shrink step run?"
fi

# -----------------------------------------------------------------------------
# Create the new Linux partition
# -----------------------------------------------------------------------------
#
# sgdisk flags:
#   -n 0:${start}:${end}  Create a new partition in the identified gap.
#   -t 0:8300            Set the partition type to Linux filesystem (8300).
#   -c 0:NAME            Set the partition name so we can identify it later.

log "Creating new Kestrel partition in the gap after C: (sectors ${FREE_START_SECTOR}-${FREE_END_SECTOR})"

sgdisk -n "0:${FREE_START_SECTOR}:${FREE_END_SECTOR}" -t "0:8300" -c "0:${KESTREL_PARTNAME}" "${TARGET_DISK}"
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
