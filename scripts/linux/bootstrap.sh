#!/usr/bin/env bash
#
# bootstrap.sh
#
# Deploy Fedora Kinoite onto the Btrfs partition prepared by disk.sh,
# configure the user account, and set the hostname.
#
# This script runs inside the Fedora Live ramdisk and expects to be called
# from live-bridge.sh with the username and password as arguments.

set -e
set -o pipefail

# -----------------------------------------------------------------------------
# Configuration
# -----------------------------------------------------------------------------

# Btrfs filesystem label set by disk.sh; used to locate the target partition.
readonly BTRFS_LABEL="kestrel-root"

# Mount point for the target sysroot.
readonly SYSROOT="/mnt/sysroot"

# OSTree stateroot / OS name.
readonly OS_NAME="fedora"

# Fedora version and architecture to deploy. Adjust the version to match the
# Kinoite ref you want to install.
readonly FEDORA_VERSION="41"
readonly FEDORA_ARCH="$(uname -m)"
readonly OSTREE_REF="fedora/${FEDORA_VERSION}/${FEDORA_ARCH}/kinoite"

# Remote configuration. The URL and GPG key are the standard Fedora OSTree
# values. If you are using a local mirror, change these accordingly.
readonly OSTREE_REMOTE_URL="https://ostree.fedoraproject.org"
readonly GPG_KEY="/etc/pki/rpm-gpg/RPM-GPG-KEY-fedora-${FEDORA_VERSION}-${FEDORA_ARCH}"

# Directory where this script lives; used to locate sibling payload files
# regardless of the working directory.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

log() {
    printf '[bootstrap] %s\n' "$*"
}

fail() {
    printf '[bootstrap] FATAL: %s\n' "$*" >&2
    exit 1
}

# Clean up mounts on exit, including error exits. Keeps the Live environment
# tidy and avoids stale bind mounts.
cleanup() {
    local rc=$?
    if [[ "${rc}" -ne 0 ]]; then
        log "Cleaning up mounts on failure"

        if [[ -n "${DEPLOYMENT_DIR:-}" ]] && mountpoint -q "${DEPLOYMENT_DIR}/home" 2>/dev/null; then
            umount "${DEPLOYMENT_DIR}/home" || true
        fi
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
        if mountpoint -q "${SYSROOT}/home" 2>/dev/null; then
            umount "${SYSROOT}/home" || true
        fi
        if mountpoint -q "${SYSROOT}" 2>/dev/null; then
            umount "${SYSROOT}" || true
        fi
    else
        # On success, only clean up virtual filesystems so subsequent scripts can run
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
    fi

    exit "${rc}"
}
trap cleanup EXIT

# -----------------------------------------------------------------------------
# Argument handling
# -----------------------------------------------------------------------------

if [[ "$#" -ne 2 ]]; then
    fail "Usage: $0 <username> <password>"
fi

USERNAME="$1"
PASSWORD="$2"

log "Starting Fedora Kinoite bootstrap"
log "Username: ${USERNAME}"

# -----------------------------------------------------------------------------
# Preflight
# -----------------------------------------------------------------------------

if [[ "${EUID}" -ne 0 ]]; then
    fail "This script must run as root."
fi

for cmd in ostree btrfs mkfs.btrfs mount umount chroot; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        fail "Required tool '${cmd}' is not installed."
    fi
done

# -----------------------------------------------------------------------------
# Locate and mount the target partition
# -----------------------------------------------------------------------------

log "Locating Kestrel Btrfs partition by label '${BTRFS_LABEL}'"

PART_DEVICE=""
if command -v blkid >/dev/null 2>&1; then
    PART_DEVICE="$(blkid -L "${BTRFS_LABEL}" 2>/dev/null || true)"
fi

if [[ -z "${PART_DEVICE}" ]]; then
    PART_DEVICE="$(lsblk -rno NAME,LABEL | awk -v label="${BTRFS_LABEL}" '$2 == label { print "/dev/" $1; exit }')"
fi

if [[ -z "${PART_DEVICE}" ]]; then
    fail "Could not find a Btrfs partition labeled '${BTRFS_LABEL}'. Run disk.sh first."
fi

log "Target partition: ${PART_DEVICE}"

# Mount the root subvolume (@) onto the sysroot staging directory.
mkdir -p "${SYSROOT}"
log "Mounting Btrfs subvolume @ at ${SYSROOT}"
mount -o subvol=@ "${PART_DEVICE}" "${SYSROOT}"

# -----------------------------------------------------------------------------
# Initialize and populate the OSTree sysroot
# -----------------------------------------------------------------------------

log "Initializing OSTree sysroot at ${SYSROOT}"
ostree admin init-fs "${SYSROOT}"

log "Adding Fedora Kinoite OSTree remote"
ostree remote add \
    --sysroot="${SYSROOT}" \
    --if-not-exists \
    "${OS_NAME}" \
    "${OSTREE_REMOTE_URL}" \
    --set="gpgkeypath=${GPG_KEY}" \
    --set="contenturl=mirrorlist=https://ostree.fedoraproject.org/mirrorlist"

log "Pulling ref ${OSTREE_REF} (this may take several minutes)"
ostree pull --repo="${SYSROOT}/ostree/repo" "${OS_NAME}:${OSTREE_REF}"

log "Initializing OSTree stateroot '${OS_NAME}'"
ostree admin os-init --sysroot="${SYSROOT}" "${OS_NAME}"

log "Deploying ${OSTREE_REF}"
ostree admin deploy \
    --sysroot="${SYSROOT}" \
    --os="${OS_NAME}" \
    "${OS_NAME}:${OSTREE_REF}"

# -----------------------------------------------------------------------------
# Locate the deployment directory
# -----------------------------------------------------------------------------
#
# After deploy, the active deployment lives at:
#   /mnt/sysroot/ostree/deploy/<osname>/deploy/<checksum>.<index>
# We find the newest directory under that path.

DEPLOYMENT_DIR="$(find "${SYSROOT}/ostree/deploy/${OS_NAME}/deploy" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
if [[ -z "${DEPLOYMENT_DIR}" ]]; then
    fail "Could not locate the OSTree deployment directory."
fi

log "Deployment directory: ${DEPLOYMENT_DIR}"

# -----------------------------------------------------------------------------
# Prepare the chroot environment
# -----------------------------------------------------------------------------

# Mount the @home subvolume so useradd creates the home directory in the right
# place, not inside the root subvolume.
log "Mounting Btrfs subvolume @home at ${SYSROOT}/home"
mkdir -p "${SYSROOT}/home"
mount -o subvol=@home "${PART_DEVICE}" "${SYSROOT}/home"

# The deployment's /home should mirror the sysroot's /home.
log "Bind mounting /home into the deployment"
home_target="${DEPLOYMENT_DIR}/home"
if [[ -L "${home_target}" ]]; then
    home_target="${DEPLOYMENT_DIR}/$(readlink "${home_target}")"
fi
mkdir -p "${home_target}"
mount --bind "${SYSROOT}/home" "${home_target}"

# Bind mount kernel virtual filesystems so tools inside the chroot behave.
log "Binding /dev, /proc, /sys, and /run into the deployment"
mount --bind /dev "${DEPLOYMENT_DIR}/dev"
mount --bind /proc "${DEPLOYMENT_DIR}/proc"
mount --bind /sys "${DEPLOYMENT_DIR}/sys"
mount --bind /run "${DEPLOYMENT_DIR}/run"

# -----------------------------------------------------------------------------
# Configure user and hostname inside the deployment
# -----------------------------------------------------------------------------

log "Creating user '${USERNAME}' with wheel privileges"
chroot "${DEPLOYMENT_DIR}" useradd -m -G wheel "${USERNAME}"

log "Setting password for '${USERNAME}'"
printf '%s:%s\n' "${USERNAME}" "${PASSWORD}" | chroot "${DEPLOYMENT_DIR}" chpasswd

log "Setting hostname to 'kestrel-pc'"
printf 'kestrel-pc\n' > "${DEPLOYMENT_DIR}/etc/hostname"

# Optional: ensure correct SELinux contexts if the deployment uses SELinux.
# This is best-effort; restorecon may not be available in every commit.
if chroot "${DEPLOYMENT_DIR}" command -v restorecon >/dev/null 2>&1; then
    log "Relabeling /etc and /home"
    chroot "${DEPLOYMENT_DIR}" restorecon -Rv /etc /home || true
fi

# -----------------------------------------------------------------------------
# Install first-boot payload and autostart entry
# -----------------------------------------------------------------------------
#
# first-boot.sh runs autonomously the first time the user logs into KDE Plasma.
# It applies aesthetics, mounts the Windows drive, installs Flatpaks, and then
# removes its own autostart entry. The install config is persisted so the script
# can read the Wi-Fi credentials and software pack selected in the wizard.

log "Installing first-boot payload for ${USERNAME}"

FIRST_BOOT_SRC="${SCRIPT_DIR}/first-boot.sh"
DESKTOP_SRC="${SCRIPT_DIR}/first-boot.desktop"
CONFIG_SRC="/tmp/kestrel/install-config.json"
USER_HOME="${DEPLOYMENT_DIR}/home/${USERNAME}"
FIRST_BOOT_DEST_DIR="${USER_HOME}/.config/kestrel"
AUTOSTART_DIR="${USER_HOME}/.config/autostart"

mkdir -p "${FIRST_BOOT_DEST_DIR}" "${AUTOSTART_DIR}"

if [[ -f "${CONFIG_SRC}" ]]; then
    cp "${CONFIG_SRC}" "${FIRST_BOOT_DEST_DIR}/install-config.json"
    chmod 600 "${FIRST_BOOT_DEST_DIR}/install-config.json"
else
    log "WARNING: install config not found at ${CONFIG_SRC}; first-boot will be limited"
fi

if [[ -f "${FIRST_BOOT_SRC}" ]]; then
    cp "${FIRST_BOOT_SRC}" "${FIRST_BOOT_DEST_DIR}/first-boot.sh"
    chmod 755 "${FIRST_BOOT_DEST_DIR}/first-boot.sh"
else
    fail "first-boot payload not found at ${FIRST_BOOT_SRC}"
fi

if [[ -f "${DESKTOP_SRC}" ]]; then
    # The .desktop file contains a placeholder for the username so the Exec
    # path resolves correctly inside the user's home directory.
    sed "s|@USERNAME@|${USERNAME}|g" "${DESKTOP_SRC}" > "${AUTOSTART_DIR}/first-boot.desktop"
    chmod 644 "${AUTOSTART_DIR}/first-boot.desktop"
else
    fail "first-boot .desktop file not found at ${DESKTOP_SRC}"
fi

# Recursively fix ownership of the user home directory inside the chroot
chroot "${DEPLOYMENT_DIR}" chown -R "${USERNAME}:${USERNAME}" "/home/${USERNAME}"

log "First-boot payload installed"

log "Bootstrap complete. The system is ready for driver layering."
