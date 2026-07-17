#!/usr/bin/env bash
#
# first-boot.sh
#
# Kestrel first-boot setup payload.
#
# This script runs autonomously the first time the user logs into the KDE Plasma
# desktop. It is launched via a KDE autostart .desktop entry that is removed at
# the end of this script.
#
# Responsibilities (Pillar 7):
#   - Connect to the user's home Wi-Fi network using credentials scraped from
#     Windows during the staging phase.
#   - Apply the Breeze Dark global theme and disable welcome/telemetry/crash
#     reporting.
#   - Mount the Windows NTFS partition and add a Dolphin bookmark for it.
#   - Install the curated Flatpak software pack selected in the wizard.
#   - Self-destruct the autostart entry and notify the user.
#
# This script is intended to run as the standard user, not as root.

set -e
set -o pipefail

# ------------------------------------------------------------------------------
# Configuration
# ------------------------------------------------------------------------------

# Install configuration persisted by bootstrap.sh. Paths inside the installed
# system use the standard user directories.
readonly CONFIG_PATH="${HOME}/.config/kestrel/install-config.json"
readonly AUTOSTART_FILE="${HOME}/.config/autostart/first-boot.desktop"

# Curated Flatpak application IDs for each software pack.
GAMING_APPS=(
    com.valvesoftware.Steam
    net.lutris.Lutris
    com.heroicgameslauncher.hgl
    com.discordapp.Discord
)

CREATIVITY_APPS=(
    org.kde.kdenlive
    org.blender.Blender
    org.gimp.GIMP
    com.obsproject.Studio
)

PRIVACY_APPS=(
    com.github.micahflee.torbrowser-launcher
)

# ------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------

log() {
    echo "[first-boot] $*"
}

notify() {
    if command -v notify-send >/dev/null 2>&1; then
        notify-send "Kestrel" "$*" || true
    fi
}

# Install a list of Flatpak application IDs from the flathub remote.
# Failures are logged but do not abort the rest of the setup.
install_flatpak_apps() {
    local apps=("$@")

    if ! command -v flatpak >/dev/null 2>&1; then
        log "flatpak not found; skipping application installation"
        return
    fi

    # Ensure the flathub user remote is configured.
    if ! flatpak remote-list --user 2>/dev/null | grep -q '^flathub'; then
        log "Adding flathub remote"
        flatpak remote-add --user --if-not-exists \
            flathub https://flathub.org/repo/flathub.flatpakrepo
    fi

    for app in "${apps[@]}"; do
        log "Installing ${app}"
        if flatpak install --user -y flathub "${app}"; then
            log "Installed ${app}"
        else
            log "Failed to install ${app}; continuing"
        fi
    done
}

# Add a Dolphin bookmark pointing to the mounted Windows drive.
add_dolphin_bookmark() {
    local mount_point="$1"
    local title="Windows Drive"
    local places_file="${HOME}/.local/share/user-places.xbel"

    mkdir -p "$(dirname "${places_file}")"

    # Create a fresh XBEL file if the user has none yet.
    if [[ ! -f "${places_file}" ]]; then
        cat > "${places_file}" <<'XBEL'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE xbel>
<xbel version="1.0">
</xbel>
XBEL
    fi

    # Avoid duplicate bookmarks.
    if grep -qF "${mount_point}" "${places_file}"; then
        log "Dolphin bookmark already exists"
        return
    fi

    if ! command -v python3 >/dev/null 2>&1; then
        log "python3 not found; cannot add Dolphin bookmark automatically"
        return
    fi

    python3 - <<PY
import xml.etree.ElementTree as ET

path = "${places_file}"
href = "file://${mount_point}"

tree = ET.parse(path)
root = tree.getroot()

ET.register_namespace(
    "bookmark", "http://freedesktop.org/standards/desktop-bookmarks"
)

bm = ET.SubElement(root, "bookmark", {"href": href})
ET.SubElement(bm, "title").text = "${title}"
info = ET.SubElement(bm, "info")
meta = ET.SubElement(info, "metadata", {"owner": "http://freedesktop.org"})
ET.SubElement(
    meta,
    "{http://freedesktop.org/standards/desktop-bookmarks}icon",
    {"name": "drive-harddisk"},
)

tree.write(path, encoding="UTF-8", xml_declaration=True)
PY

    log "Added Dolphin bookmark for ${mount_point}"
}

# ------------------------------------------------------------------------------
# Load install config
# ------------------------------------------------------------------------------

log "Starting Kestrel first-boot setup"

if [[ ! -f "${CONFIG_PATH}" ]]; then
    log "Config not found at ${CONFIG_PATH}; skipping personalized setup"
    notify "Kestrel setup could not find its configuration file."
    rm -f "${AUTOSTART_FILE}"
    exit 0
fi

SSID="$(jq -re '.wifiSSID // empty' "${CONFIG_PATH}" 2>/dev/null || true)"
PASSWORD="$(jq -re '.wifiPassword // empty' "${CONFIG_PATH}" 2>/dev/null || true)"
SOFTWARE_PACK="$(jq -re '.softwarePack // empty' "${CONFIG_PATH}" 2>/dev/null || true)"

log "Software pack: ${SOFTWARE_PACK:-none}"

# ------------------------------------------------------------------------------
# Wi-Fi bridge
# ------------------------------------------------------------------------------

if [[ -n "${SSID}" ]] && command -v nmcli >/dev/null 2>&1; then
    log "Attempting to connect to Wi-Fi network '${SSID}'"
    # nmcli is allowed to fail gracefully if the network is out of range or the
    # interface is not ready yet.
    if nmcli device wifi connect "${SSID}" password "${PASSWORD}"; then
        log "Connected to '${SSID}'"
    else
        log "Could not connect to '${SSID}' (network may be out of range); continuing"
    fi
else
    log "No Wi-Fi credentials or nmcli unavailable; skipping Wi-Fi setup"
fi

# ------------------------------------------------------------------------------
# KDE Plasma aesthetics and privacy
# ------------------------------------------------------------------------------

if command -v kwriteconfig6 >/dev/null 2>&1; then
    log "Applying KDE Plasma dark theme and privacy settings"

    # Force the global Breeze Dark look-and-feel package and color scheme.
    kwriteconfig6 --file kcmfonts \
        --group General --key LookAndFeelPackage "org.kde.breezedark.desktop"
    kwriteconfig6 --file kdeglobals \
        --group General --key ColorScheme "BreezeDark"
    kwriteconfig6 --file kcmfonts \
        --group General --key widgetStyle "Breeze"
    kwriteconfig6 --file kwinrc \
        --group org.kde.kdecoration2 --key theme "Breeze"

    # Disable the first-run Plasma welcome / onboarding screen.
    kwriteconfig6 --file plasma-welcomerc \
        --group General --key FirstRun false

    # Disable KDE telemetry (KUserFeedback).
    kwriteconfig6 --file kuserfeedbackrc \
        --group Global --key FeedbackLevel 0

    # Disable the DrKonqi crash-reporting popup.
    kwriteconfig6 --file kcrashrc \
        --group General --key DisableErrorPopup true

    log "KDE settings applied"
else
    log "kwriteconfig6 not found; skipping KDE theme/privacy configuration"
fi

# ------------------------------------------------------------------------------
# Panel layout placeholder
# ------------------------------------------------------------------------------
#
# A fully automated bottom-centered dock in Plasma 6 requires editing
# ~/.config/plasmashellrc to replace the default panel containment with a dock
# containment. That is fragile to script across Plasma versions and screen
# geometries, so the detailed layout is left as a manual post-install step.
#
# The high-level recipe is:
#
#   1. Right-click the desktop and choose "Enter Edit Mode".
#   2. Drag the default panel to the bottom edge if it is not already there.
#   3. Open Panel Settings → set Height to 44 px and Alignment to Center.
#   4. Add/remove widgets (Kickoff, Task Manager, System Tray, Digital Clock).
#   5. For a macOS-style dock, install Latte Dock from Flathub:
#        flatpak install --user flathub org.kde.latte-dock
#
# The kwriteconfig6 commands above at least ensure the desktop launches in dark
# mode with welcome, telemetry, and crash reporting disabled.

# ------------------------------------------------------------------------------
# Windows drive bookmark
# ------------------------------------------------------------------------------

if command -v udisksctl >/dev/null 2>&1 && command -v lsblk >/dev/null 2>&1; then
    log "Looking for the Windows NTFS partition"

    mapfile -t NTFS_PARTS < <(lsblk -rno NAME,FSTYPE | awk '$2 == "ntfs" { print "/dev/" $1 }')

    WIN_PART=""
    if [[ "${#NTFS_PARTS[@]}" -gt 0 ]]; then
        # Prefer a partition whose label contains "Windows".
        for part in "${NTFS_PARTS[@]}"; do
            label="$(lsblk -rno LABEL "${part}" | head -n 1)"
            if [[ "${label,,}" == *"windows"* ]]; then
                WIN_PART="${part}"
                break
            fi
        done

        # Fall back to the first discovered NTFS partition.
        if [[ -z "${WIN_PART}" ]]; then
            WIN_PART="${NTFS_PARTS[0]}"
        fi
    fi

    if [[ -z "${WIN_PART}" ]]; then
        log "No NTFS partition found; skipping Windows drive bookmark"
    else
        log "Mounting Windows partition ${WIN_PART}"
        if udisksctl mount -b "${WIN_PART}"; then
            # Give udisksctl a moment to update the mount table.
            sleep 2
            MOUNT_POINT="$(findmnt -n -o TARGET "${WIN_PART}" 2>/dev/null || true)"
            if [[ -n "${MOUNT_POINT}" ]]; then
                log "Windows partition mounted at ${MOUNT_POINT}"
                add_dolphin_bookmark "${MOUNT_POINT}"
            else
                log "Could not determine mount point for ${WIN_PART}"
            fi
        else
            log "Failed to mount ${WIN_PART}; skipping bookmark"
        fi
    fi
else
    log "udisksctl or lsblk not available; skipping Windows drive bookmark"
fi

# ------------------------------------------------------------------------------
# Flatpak orchestration
# ------------------------------------------------------------------------------

case "${SOFTWARE_PACK}" in
    gaming)
        log "Installing Gaming pack"
        install_flatpak_apps "${GAMING_APPS[@]}"
        ;;
    creativity)
        log "Installing Creativity pack"
        install_flatpak_apps "${CREATIVITY_APPS[@]}"
        ;;
    privacy)
        log "Installing Privacy pack"
        install_flatpak_apps "${PRIVACY_APPS[@]}"
        ;;
    all|ultimate)
        log "Installing all curated applications"
        install_flatpak_apps "${GAMING_APPS[@]}" "${CREATIVITY_APPS[@]}" "${PRIVACY_APPS[@]}"
        ;;
    free)
        log "Free/Home pack selected; no premium Flatpaks to install"
        ;;
    "")
        log "No software pack selected; skipping Flatpak installation"
        ;;
    *)
        log "Unknown software pack '${SOFTWARE_PACK}'; skipping Flatpak installation"
        ;;
esac

# ------------------------------------------------------------------------------
# Self-destruct and notify
# ------------------------------------------------------------------------------

log "First-boot setup complete; removing autostart entry"
rm -f "${AUTOSTART_FILE}"

notify-send "Kestrel System Setup Complete" || true

log "Kestrel first-boot setup finished"
