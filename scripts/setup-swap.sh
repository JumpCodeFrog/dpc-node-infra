#!/usr/bin/env bash
# setup-swap.sh — Ensure /swapfile exists with at least SWAP_SIZE_GB and sane swappiness.
# Resizes an existing smaller /swapfile (e.g. 512M provider default). Idempotent.
#
# Usage:
#   sudo ./scripts/setup-swap.sh            # default 2 GB
#   sudo SWAP_SIZE_GB=4 ./scripts/setup-swap.sh

set -euo pipefail

SWAP_SIZE_GB="${SWAP_SIZE_GB:-2}"
SWAPFILE="${SWAPFILE:-/swapfile}"
SWAPPINESS="${SWAPPINESS:-10}"

log() { printf '[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"; }
die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

[[ "${EUID}" -eq 0 ]] || die "Run as root."
[[ "${SWAP_SIZE_GB}" =~ ^[0-9]+$ ]] || die "SWAP_SIZE_GB must be an integer."

if [[ "${SWAP_SIZE_GB}" -eq 0 ]]; then
    log "SWAP_SIZE_GB=0, skipping swap setup."
    exit 0
fi

TARGET_BYTES=$((SWAP_SIZE_GB * 1024 * 1024 * 1024))
CURRENT_BYTES=0
[[ -f "${SWAPFILE}" ]] && CURRENT_BYTES="$(stat -c '%s' "${SWAPFILE}")"

if [[ "${CURRENT_BYTES}" -ge "${TARGET_BYTES}" ]]; then
    log "${SWAPFILE} already ${CURRENT_BYTES} bytes (>= ${SWAP_SIZE_GB}G)."
else
    if swapon --show=NAME --noheadings | grep -qx "${SWAPFILE}"; then
        USED_KB="$(awk -v f="${SWAPFILE}" '$1 == f { print $4 }' /proc/swaps)"
        AVAIL_KB="$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)"
        [[ "${AVAIL_KB}" -gt $((USED_KB + 262144)) ]] \
            || die "Not enough free RAM to safely swapoff ${SWAPFILE} (used ${USED_KB} KB)."
        log "Disabling existing ${SWAPFILE} (${CURRENT_BYTES} bytes, used ${USED_KB} KB)..."
        swapoff "${SWAPFILE}"
    fi
    rm -f "${SWAPFILE}"
    log "Creating ${SWAP_SIZE_GB}G ${SWAPFILE}..."
    fallocate -l "${SWAP_SIZE_GB}G" "${SWAPFILE}" \
        || dd if=/dev/zero of="${SWAPFILE}" bs=1M count="$((SWAP_SIZE_GB * 1024))" status=none
    chmod 600 "${SWAPFILE}"
    mkswap "${SWAPFILE}" >/dev/null
fi

if ! swapon --show=NAME --noheadings | grep -qx "${SWAPFILE}"; then
    swapon "${SWAPFILE}"
fi

if ! grep -Eq "^${SWAPFILE}[[:space:]]" /etc/fstab; then
    echo "${SWAPFILE} none swap sw 0 0" >> /etc/fstab
fi

echo "vm.swappiness=${SWAPPINESS}" > /etc/sysctl.d/99-dpowcoin-swap.conf
sysctl -q -w "vm.swappiness=${SWAPPINESS}"

log "Swap active:"
swapon --show
