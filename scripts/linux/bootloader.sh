#!/usr/bin/env bash
#
# bootloader.sh
#
# Configure the UEFI bootloader for Kestrel.
#
# This script runs inside the Fedora Live ramdisk and expects to be called
# from live-bridge.sh after OS deployment (bootstrap.sh) and driver layering
# (drivers.sh) have completed.
#
# Responsibilities:
#   - Safely locate the existing Windows EFI System Partition (ESP).
#   - Mount the ESP at ${SYSROOT}/boot/efi.
#   - Prepare the OSTree deployment chroot so GRUB tools see /boot and /boot/efi.
#   - Enable os-prober so the Windows Boot Manager is detected.
#   - Verify the Microsoft-signed shim (shimx64.efi) is present.
#   - Install the Kestrel recovery uninstaller onto the ESP.
#   - Generate the GRUB configuration.
#   - Register the Kestrel bootloader with the UEFI firmware via efibootmgr.

set -e
set -o pipefail

# -----------------------------------------------------------------------------
# Configuration
# -----------------------------------------------------------------------------

if grep -q "kestrel.testmode=1" /proc/cmdline 2>/dev/null; then
    KESTREL_TEST_MODE=1
fi

# Sysroot where the Kinoite deployment was staged by bootstrap.sh.
readonly SYSROOT="/mnt/sysroot"

# OSTree stateroot / OS name. Must match bootstrap.sh.
readonly OS_NAME="fedora"

# Directory on the ESP where the emergency uninstaller is placed.
readonly RECOVERY_DIR="/boot/efi/kestrel-recovery"
readonly UNINSTALLER_NAME="uninstaller.sh"

# Label used for the UEFI boot entry created for Kestrel.
readonly KESTREL_BOOT_LABEL="Kestrel"

# Directory where this script lives; used to locate the sibling uninstaller
# script regardless of the working directory.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

log() {
    echo "[bootloader] $*"
}

fail() {
    echo "[bootloader] FATAL: $*" >&2
    exit 1
}

run_efibootmgr() {
    if ! efibootmgr "$@"; then
        if [[ "${KESTREL_TEST_MODE:-0}" == "1" ]]; then
            log "WARNING: efibootmgr command failed in test mode (tolerated): efibootmgr $*"
        else
            fail "efibootmgr command failed: efibootmgr $*"
        fi
    fi
}

# Prints the 4-digit boot numbers of UEFI entries whose label contains the
# supplied substring. Matching is case-insensitive. Each number is printed on
# its own line.
boot_entry_numbers_by_label() {
    local pattern="$1"
    local line bootnum rest label

    local efiboot_list
    if ! efiboot_list="$(efibootmgr 2>/dev/null)"; then
        if [[ "${KESTREL_TEST_MODE:-0}" == "1" ]]; then
            log "WARNING: efibootmgr failed to query entries in test mode (tolerated)"
            return 0
        else
            fail "efibootmgr failed to query boot entries"
        fi
    fi

    echo "${efiboot_list}" | while IFS= read -r line; do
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

# Clean up mounts on exit, including error exits. Keeps the Live environment
# tidy and avoids stale bind mounts.
cleanup() {
    local rc=$?
    log "Cleaning up mounts"

    if [[ -n "${DEPLOYMENT_DIR:-}" ]] && mountpoint -q "${DEPLOYMENT_DIR}/run" 2>/dev/null; then
        umount "${DEPLOYMENT_DIR}/run" || true
    fi
    if [[ -n "${DEPLOYMENT_DIR:-}" ]] && mountpoint -q "${DEPLOYMENT_DIR}/sys" 2>/dev/null; then
        umount "${DEPLOYMENT_DIR}/sys" || true
    fi
    if [[ -n "${DEPLOYMENT_DIR:-}" ]] && mountpoint -q "${DEPLOYMENT_DIR}/proc" 2>/dev/null; then
        umount "${DEPLOYMENT_DIR}/proc" || true
    fi
    if [[ -n "${DEPLOYMENT_DIR:-}" ]] && mountpoint -q "${DEPLOYMENT_DIR}/dev" 2>/dev/null; then
        umount "${DEPLOYMENT_DIR}/dev" || true
    fi
    if [[ -n "${DEPLOYMENT_DIR:-}" ]] && mountpoint -q "${DEPLOYMENT_DIR}/sysroot" 2>/dev/null; then
        umount "${DEPLOYMENT_DIR}/sysroot" || true
    fi
    if mountpoint -q "${SYSROOT}/home" 2>/dev/null; then
        umount "${SYSROOT}/home" || true
    fi
    if mountpoint -q "${SYSROOT}/boot/efi" 2>/dev/null; then
        umount "${SYSROOT}/boot/efi" || true
    fi

    exit "${rc}"
}
trap cleanup EXIT

# -----------------------------------------------------------------------------
# Preflight checks
# -----------------------------------------------------------------------------

log "Starting bootloader configuration"

if [[ "${EUID}" -ne 0 ]]; then
    fail "This script must run as root."
fi

for cmd in sgdisk lsblk mount umount chroot efibootmgr blkid; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        fail "Required tool '${cmd}' is not installed."
    fi
done

if ! mountpoint -q "${SYSROOT}"; then
    fail "Sysroot ${SYSROOT} is not mounted. Run bootstrap.sh first."
fi

# -----------------------------------------------------------------------------
# Locate the OSTree deployment
# -----------------------------------------------------------------------------

# After deploy, the active deployment lives at:
#   /mnt/sysroot/ostree/deploy/<osname>/deploy/<checksum>.<index>
# Find the newest directory under that path.
DEPLOYMENT_DIR="$(find "${SYSROOT}/ostree/deploy/${OS_NAME}/deploy" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
if [[ -z "${DEPLOYMENT_DIR}" ]]; then
    fail "Could not locate the OSTree deployment directory."
fi
log "Deployment directory: ${DEPLOYMENT_DIR}"

# -----------------------------------------------------------------------------
# Locate the Windows boot disk and ESP
# -----------------------------------------------------------------------------

# The same heuristic used by disk.sh: a GPT disk with both an EF00 ESP and an
# NTFS partition is treated as the internal Windows boot disk.
log "Scanning for the internal Windows boot disk"

TARGET_DISK=""
while read -r name type; do
    [[ "${type}" != "disk" ]] && continue
    dev="/dev/${name}"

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

ESP_NUM="$(sgdisk -p "${TARGET_DISK}" | awk '$6 == "EF00" || index($0, "EF00") > 0 {print $1; exit}')"
if [[ -z "${ESP_NUM}" ]]; then
    fail "Could not locate the EFI System Partition. Aborting."
fi
log "EFI System Partition identified as ${TARGET_DISK} partition ${ESP_NUM}"

# Build the full device path for the ESP. NVMe devices use the "pN" suffix;
# SATA/SAS/virtio devices do not.
ESP_DEVICE="${TARGET_DISK}${ESP_NUM}"
if [[ "${TARGET_DISK}" =~ ^/dev/nvme[0-9]+n[0-9]+$ ]]; then
    ESP_DEVICE="${TARGET_DISK}p${ESP_NUM}"
fi

# -----------------------------------------------------------------------------
# Mount the ESP and bind filesystems into the deployment
# -----------------------------------------------------------------------------

log "Mounting ESP ${ESP_DEVICE} at ${SYSROOT}/boot/efi"
mkdir -p "${SYSROOT}/boot/efi"
mount -t vfat "${ESP_DEVICE}" "${SYSROOT}/boot/efi"

# Inside the OSTree deployment /sysroot is a symlink to the physical root
# filesystem. Bind the sysroot staging directory so /boot, /boot/efi, and /home
# resolve correctly inside the chroot.
log "Bind mounting sysroot into the deployment"
mkdir -p "${DEPLOYMENT_DIR}/sysroot"
mount --bind "${SYSROOT}" "${DEPLOYMENT_DIR}/sysroot"

# Re-mount the @home subvolume. It was unmounted when bootstrap.sh exited, but
# a populated /home is expected by many tools inside the chroot.
log "Locating Kestrel Btrfs partition by label 'kestrel-root'"
PART_DEVICE="$(blkid -L "kestrel-root" 2>/dev/null || true)"
if [[ -z "${PART_DEVICE}" ]]; then
    PART_DEVICE="$(lsblk -rno NAME,LABEL | awk -v label="kestrel-root" '$2 == label { print "/dev/" $1; exit }')"
fi
if [[ -z "${PART_DEVICE}" ]]; then
    fail "Could not find a Btrfs partition labeled 'kestrel-root'."
fi
log "Target partition: ${PART_DEVICE}"

log "Mounting Btrfs subvolume @home at ${SYSROOT}/home"
mkdir -p "${SYSROOT}/home"
mount -o subvol=@home "${PART_DEVICE}" "${SYSROOT}/home"

# Kernel virtual filesystems are required by GRUB and os-prober.
log "Binding /dev, /proc, /sys, and /run into the deployment"
mount --bind /dev "${DEPLOYMENT_DIR}/dev"
mount --bind /proc "${DEPLOYMENT_DIR}/proc"
mount --bind /sys "${DEPLOYMENT_DIR}/sys"
mount --bind /run "${DEPLOYMENT_DIR}/run"

# -----------------------------------------------------------------------------
# Populate ESP with EFI bootloader files from the deployment
# -----------------------------------------------------------------------------

log "Populating ESP with EFI bootloader files from deployment"
mkdir -p "${SYSROOT}/boot/efi/EFI"
if [[ -d "${DEPLOYMENT_DIR}/usr/lib/bootupd/updates/EFI/fedora" ]]; then
    cp -r "${DEPLOYMENT_DIR}/usr/lib/bootupd/updates/EFI/fedora" "${SYSROOT}/boot/efi/EFI/"
fi
if [[ -d "${DEPLOYMENT_DIR}/usr/lib/bootupd/updates/EFI/BOOT" ]]; then
    cp -r "${DEPLOYMENT_DIR}/usr/lib/bootupd/updates/EFI/BOOT" "${SYSROOT}/boot/efi/EFI/"
fi

# -----------------------------------------------------------------------------
# Ensure the Microsoft-signed shim is present
# -----------------------------------------------------------------------------

SHIM_PATH="${SYSROOT}/boot/efi/EFI/fedora/shimx64.efi"
log "Verifying Microsoft-signed shim at ${SHIM_PATH}"
if [[ ! -f "${SHIM_PATH}" ]]; then
    fail "shimx64.efi not found at ${SHIM_PATH}. The Secure Boot chain is broken."
fi
log "shimx64.efi is present"

# -----------------------------------------------------------------------------
# Install the recovery uninstaller onto the ESP
# -----------------------------------------------------------------------------

UNINSTALLER_SRC="${SCRIPT_DIR}/${UNINSTALLER_NAME}"
if [[ ! -f "${UNINSTALLER_SRC}" ]]; then
    fail "Recovery uninstaller not found at ${UNINSTALLER_SRC}"
fi

RECOVERY_DEST="${SYSROOT}${RECOVERY_DIR}"
log "Installing recovery uninstaller to ${RECOVERY_DEST}"
mkdir -p "${RECOVERY_DEST}"
cp "${UNINSTALLER_SRC}" "${RECOVERY_DEST}/${UNINSTALLER_NAME}"
chmod +x "${RECOVERY_DEST}/${UNINSTALLER_NAME}"
log "Recovery uninstaller installed"

# Configure serial console redirect in loader entries so the installed OS
# boots to serial console during boot verification.
log "Configuring serial console redirect in loader entries"
if ls "${SYSROOT}/boot/loader/entries/"*.conf >/dev/null 2>&1; then
    sed -i '/^options / s/$/ console=tty0 console=ttyS0/' "${SYSROOT}/boot/loader/entries/"*.conf
    log "Serial console redirect configured"
else
    log "No loader entries found to configure serial redirect"
fi

# -----------------------------------------------------------------------------
# Write the static GRUB menuentries to the ESP
# -----------------------------------------------------------------------------
# [PRODUCT] Ubuntu/openSUSE @-layout pattern. This replaces the former
# configfile/blscfg stub chain: GRUB's $root stays on the top-level Btrfs
# device (set by search --fs-uuid), and only the linux/initrd paths gain the
# /@/boot prefix because the BLS paths are relative to a separate /boot
# partition that does not exist in this layout. The initramfs locates and
# mounts the deployment via the added root=UUID + rootflags=subvol=@; the
# remaining kernel options are taken from the deployed BLS entry verbatim
# (including the serial redirect appended above).
log "Generating static GRUB menuentries from deployed BLS entry"

BLS_CONF="$(ls "${SYSROOT}"/boot/loader/entries/*.conf 2>/dev/null | head -n 1)"
if [[ -z "${BLS_CONF}" ]]; then
    fail "No BLS entry found under ${SYSROOT}/boot/loader/entries."
fi

BLS_LINUX="$(awk '/^linux /{print $2; exit}' "${BLS_CONF}")"
BLS_INITRD="$(awk '/^initrd /{print $2; exit}' "${BLS_CONF}")"
BLS_OPTIONS="$(sed -n 's/^options //p' "${BLS_CONF}" | head -n 1)"

if [[ -z "${BLS_LINUX}" ]] || [[ -z "${BLS_INITRD}" ]] || [[ -z "${BLS_OPTIONS}" ]]; then
    fail "BLS entry ${BLS_CONF} is missing linux/initrd/options lines."
fi
log "Using BLS entry: ${BLS_CONF}"

ROOT_UUID="$(blkid -s UUID -o value "${PART_DEVICE}")"
ESP_UUID="$(blkid -s UUID -o value "${ESP_DEVICE}")"

mkdir -p "${SYSROOT}/boot/efi/EFI/fedora"
mkdir -p "${SYSROOT}/boot/efi/EFI/BOOT"
cat <<EOF > "${SYSROOT}/boot/efi/EFI/fedora/grub.cfg"
insmod part_gpt
insmod btrfs
insmod fat

set timeout=5
set default=0

menuentry "Kestrel (Fedora Kinoite)" {
    search --no-floppy --fs-uuid --set=root ${ROOT_UUID}
    linux /@/boot${BLS_LINUX} root=UUID=${ROOT_UUID} rootflags=subvol=@ ${BLS_OPTIONS}
    initrd /@/boot${BLS_INITRD}
}

menuentry "Windows Boot Manager" {
    search --no-floppy --fs-uuid --set=root ${ESP_UUID}
    chainloader /EFI/Microsoft/Boot/bootmgfw.efi
}
EOF
cp "${SYSROOT}/boot/efi/EFI/fedora/grub.cfg" "${SYSROOT}/boot/efi/EFI/BOOT/grub.cfg"
log "Static GRUB configuration written to ESP"

# -----------------------------------------------------------------------------
# Register Kestrel with the UEFI firmware
# -----------------------------------------------------------------------------

log "Registering '${KESTREL_BOOT_LABEL}' UEFI boot entry"

# Remove any pre-existing Kestrel entry so we do not accumulate duplicates
# across repeated installer runs.
while read -r bootnum; do
    if [[ -n "${bootnum}" ]]; then
        log "  removing existing Kestrel boot entry ${bootnum}"
        run_efibootmgr -b "${bootnum}" -B
    fi
done < <(boot_entry_numbers_by_label "Kestrel")

# Create the new entry. The path uses UEFI-style backslashes.
run_efibootmgr -c \
    -d "${TARGET_DISK}" \
    -p "${ESP_NUM}" \
    -L "${KESTREL_BOOT_LABEL}" \
    -l '\\EFI\\fedora\\shimx64.efi'

log "Bootloader configuration complete"
