#!/usr/bin/env bash
#
# live-bridge.sh
#
# Master orchestrator for the Kestrel Linux installation phase.
# Runs inside the Fedora Live environment (started by kestrel-setup.service,
# which mounts the KESTREL staging partition at /opt/kestrel and copies the
# install config to /tmp/kestrel/install-config.json first).

set -e
set -o pipefail

readonly CONFIG_PATH="/tmp/kestrel/install-config.json"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() {
    printf '[live-bridge] %s\n' "$*"
}

fail() {
    printf '[live-bridge] FATAL: %s\n' "$*" >&2
    exit 1
}

log "Starting Kestrel Linux staging orchestrator"

if [[ "${EUID}" -ne 0 ]]; then
    fail "This script must run as root inside the Fedora Live environment."
fi

if ! command -v jq >/dev/null 2>&1; then
    fail "jq is required but not installed."
fi

if [[ ! -f "${CONFIG_PATH}" ]]; then
    fail "Install config not found at ${CONFIG_PATH}. Cannot continue."
fi

log "Loaded install config: ${CONFIG_PATH}"

INSTALL_TYPE="$(jq -re '.installType' "${CONFIG_PATH}")" || fail "Missing or invalid installType"
SOFTWARE_PACK="$(jq -re '.softwarePack' "${CONFIG_PATH}")" || fail "Missing or invalid softwarePack"
USERNAME="$(jq -re '.credentials.username' "${CONFIG_PATH}")" || fail "Missing or invalid credentials.username"
PASSWORD="$(jq -re '.credentials.password' "${CONFIG_PATH}")" || fail "Missing or invalid credentials.password"
GPU_VENDOR="$(jq -re '.gpuVendor' "${CONFIG_PATH}")" || GPU_VENDOR="Unknown"
WIFI_SSID="$(jq -re '.wifiSSID' "${CONFIG_PATH}")" || WIFI_SSID=""
WIFI_PASSWORD="$(jq -re '.wifiPassword' "${CONFIG_PATH}")" || WIFI_PASSWORD=""

log "----------------------------------------"
log "Install type : ${INSTALL_TYPE}"
log "Software pack: ${SOFTWARE_PACK}"
log "Username     : ${USERNAME}"
log "GPU vendor   : ${GPU_VENDOR}"
log "WiFi SSID    : ${WIFI_SSID:-<none>}"
log "----------------------------------------"

# -----------------------------------------------------------------------------
# Bring up networking FIRST: the ostree pull in bootstrap.sh needs it, and on
# wifi-only machines nothing else will provide it.
# -----------------------------------------------------------------------------

log "Handing off to network setup"
"${SCRIPT_DIR}/network.sh" "${WIFI_SSID}" "${WIFI_PASSWORD}"

# -----------------------------------------------------------------------------
# Proven pipeline, unchanged from VM validation.
# -----------------------------------------------------------------------------

log "Handing off to disk partitioning engine"
"${SCRIPT_DIR}/disk.sh" "${INSTALL_TYPE}"
log "Disk partitioning completed successfully"

log "Handing off to OS bootstrap engine"
"${SCRIPT_DIR}/bootstrap.sh" "${USERNAME}" "${PASSWORD}"
log "OS bootstrap completed successfully"

log "Handing off to driver layering engine"
"${SCRIPT_DIR}/drivers.sh" "${GPU_VENDOR}"
log "Driver layering completed successfully"

log "Handing off to bootloader configuration engine"
"${SCRIPT_DIR}/bootloader.sh"
log "Bootloader configuration completed successfully"

log "Kestrel installation is complete — rebooting into the new system"
sleep 5
systemctl reboot
