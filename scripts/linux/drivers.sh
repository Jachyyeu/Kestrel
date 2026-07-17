#!/usr/bin/env bash
#
# drivers.sh
#
# Layer hardware-specific drivers onto the newly deployed Kinoite sysroot.
#
# This script runs inside the Fedora Live ramdisk and expects to be called
# from live-bridge.sh with the GPU vendor string produced by the Windows-side
# hardware audit (NVIDIA, AMD, Intel, or Unknown).

set -e
set -o pipefail

# -----------------------------------------------------------------------------
# Configuration
# -----------------------------------------------------------------------------

# Sysroot where the Kinoite deployment was staged by bootstrap.sh.
readonly SYSROOT="/mnt/sysroot"

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------

log() {
    printf '[drivers] %s\n' "$*"
}

fail() {
    printf '[drivers] FATAL: %s\n' "$*" >&2
    exit 1
}

# -----------------------------------------------------------------------------
# Argument handling
# -----------------------------------------------------------------------------

if [[ "$#" -ne 1 ]]; then
    fail "Usage: $0 <gpuVendor>"
fi

GPU_VENDOR="${1}"
log "Starting driver layer for GPU vendor: ${GPU_VENDOR}"

# -----------------------------------------------------------------------------
# Preflight
# -----------------------------------------------------------------------------

if [[ "${EUID}" -ne 0 ]]; then
    fail "This script must run as root."
fi

if ! mountpoint -q "${SYSROOT}"; then
    fail "Sysroot ${SYSROOT} is not mounted. Run bootstrap.sh first."
fi

if ! command -v rpm-ostree >/dev/null 2>&1; then
    fail "rpm-ostree is required but not installed."
fi

# -----------------------------------------------------------------------------
# Vendor-specific handling
# -----------------------------------------------------------------------------

case "${GPU_VENDOR}" in
    NVIDIA|Nvidia|nvidia)
        log "NVIDIA GPU detected; layering akmod-nvidia into ${SYSROOT}"
        log "  (this builds the kernel module against the deployed Kinoite kernel)"

        # rpm-ostree --sysroot performs package layering on an offline sysroot.
        # The package set may need to be adjusted for the exact Kinoite version.
        rpm-ostree install \
            --sysroot="${SYSROOT}" \
            akmod-nvidia

        log "NVIDIA driver layered successfully"
        ;;

    AMD|Amd|amd|ATI|Ati|ati)
        log "AMD GPU detected; open-source drivers (amdgpu, radeon) are part of the atomic base"
        log "No additional layering required"
        ;;

    INTEL|Intel|intel)
        log "Intel GPU detected; open-source drivers (i915, xe) are part of the atomic base"
        log "No additional layering required"
        ;;

    *)
        log "GPU vendor '${GPU_VENDOR}' is unknown or unsupported"
        log "Skipping driver layering; open-source modesetting drivers will be used"
        ;;
esac

log "Driver stage complete"
