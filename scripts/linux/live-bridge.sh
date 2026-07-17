#!/usr/bin/env bash
#
# live-bridge.sh
#
# Master orchestrator for the Kestrel Linux installation phase.
# Runs inside the Fedora Live ramdisk after the PC has rebooted from Windows.
# Responsibilities:
#   - Validate the runtime environment (root, jq, install-config.json).
#   - Parse the Windows-side install payload.
#   - Hand off to the disk partitioning engine.
#
# This script now also orchestrates OS deployment, driver layering, and
# bootloader configuration.

set -e
set -o pipefail

# -----------------------------------------------------------------------------
# Configuration
# -----------------------------------------------------------------------------

# Path to the JSON payload written by the Windows-side Rust backend.
# In a real deployment this path is synchronized between the two stages.
readonly CONFIG_PATH="/tmp/kestrel/install-config.json"

# Directory where this script lives; used to locate sibling scripts regardless
# of the working directory from which live-bridge.sh is invoked.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

log() {
    printf '[live-bridge] %s\n' "$*"
}

fail() {
    printf '[live-bridge] FATAL: %s\n' "$*" >&2
    exit 1
}

# -----------------------------------------------------------------------------
# Preflight checks
# -----------------------------------------------------------------------------

log "Starting Kestrel Linux staging orchestrator"

if [[ "${EUID}" -ne 0 ]]; then
    fail "This script must run as root inside the Fedora Live environment."
fi

if ! command -v jq >/dev/null 2>&1; then
    fail "jq is required but not installed. Install it with: dnf install -y jq"
fi

if [[ ! -f "${CONFIG_PATH}" ]]; then
    fail "Install config not found at ${CONFIG_PATH}. Cannot continue."
fi

log "Loaded install config: ${CONFIG_PATH}"

# -----------------------------------------------------------------------------
# Parse install payload
# -----------------------------------------------------------------------------

# Use jq with -e so missing fields produce a non-zero exit and -r for raw
# strings. Quoting defends against spaces or special characters in values.
INSTALL_TYPE="$(jq -re '.installType' "${CONFIG_PATH}")" || fail "Missing or invalid installType"
SOFTWARE_PACK="$(jq -re '.softwarePack' "${CONFIG_PATH}")" || fail "Missing or invalid softwarePack"
USERNAME="$(jq -re '.credentials.username' "${CONFIG_PATH}")" || fail "Missing or invalid credentials.username"
PASSWORD="$(jq -re '.credentials.password' "${CONFIG_PATH}")" || fail "Missing or invalid credentials.password"
GPU_VENDOR="$(jq -re '.gpuVendor' "${CONFIG_PATH}")" || GPU_VENDOR="Unknown"

log "----------------------------------------"
log "Install type : ${INSTALL_TYPE}"
log "Software pack: ${SOFTWARE_PACK}"
log "Username     : ${USERNAME}"
log "GPU vendor   : ${GPU_VENDOR}"
log "----------------------------------------"

# -----------------------------------------------------------------------------
# Hand off to the disk engine
# -----------------------------------------------------------------------------

log "Handing off to disk partitioning engine"

# Pass the install type so disk.sh can branch in the future (e.g. replace vs
# alongside) even though this step only creates a new partition in free space.
"${SCRIPT_DIR}/disk.sh" "${INSTALL_TYPE}"

log "Disk partitioning completed successfully"

# -----------------------------------------------------------------------------
# Deploy Fedora Kinoite and configure the user
# -----------------------------------------------------------------------------

log "Handing off to OS bootstrap engine"
"${SCRIPT_DIR}/bootstrap.sh" "${USERNAME}" "${PASSWORD}"

log "OS bootstrap completed successfully"

# -----------------------------------------------------------------------------
# Layer hardware-specific drivers
# -----------------------------------------------------------------------------

log "Handing off to driver layering engine"
"${SCRIPT_DIR}/drivers.sh" "${GPU_VENDOR}"

log "Driver layering completed successfully"

# -----------------------------------------------------------------------------
# Configure the bootloader for Secure Boot and Windows dual-boot
# -----------------------------------------------------------------------------

log "Handing off to bootloader configuration engine"
"${SCRIPT_DIR}/bootloader.sh"

log "Bootloader configuration completed successfully"
log "Kestrel installation is complete"
