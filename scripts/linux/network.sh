#!/usr/bin/env bash
#
# network.sh
#
# Bring up networking inside the Fedora Live environment using the Wi-Fi
# credentials scraped from Windows. Ethernet/DHCP machines are already
# online and pass through instantly. Runs before the ostree pull.

set -e
set -o pipefail

SSID="${1:-}"
PSK="${2:-}"

log() {
    printf '[network] %s\n' "$*"
}

# Already online (ethernet or pre-associated wifi)? Nothing to do.
if nmcli -t -f TYPE,STATE dev status 2>/dev/null | grep -qE '^(ethernet|wifi):connected$'; then
    log "Already online"
    exit 0
fi

if [[ -z "${SSID}" ]]; then
    log "No Wi-Fi credentials in the install config; continuing offline."
    log "NOTE: the ostree pull requires connectivity and will fail without it."
    exit 0
fi

log "Connecting to Wi-Fi network '${SSID}'"
nmcli radio wifi on || true

attempt=1
until [[ ${attempt} -gt 3 ]]; do
    if nmcli dev wifi connect "${SSID}" password "${PSK}"; then
        break
    fi
    log "Wi-Fi connect attempt ${attempt} failed; retrying"
    attempt=$((attempt + 1))
    sleep 5
done

log "Waiting for internet reachability"
tries=1
until [[ ${tries} -gt 30 ]]; do
    if curl -fsS -m 5 https://ostree.fedoraproject.org >/dev/null 2>&1; then
        log "Online"
        exit 0
    fi
    tries=$((tries + 1))
    sleep 2
done

log "WARNING: no internet connectivity after 60s; bootstrap may fail"
exit 0
