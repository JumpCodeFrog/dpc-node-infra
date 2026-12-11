#!/usr/bin/env bash
# backup-node-keys.sh — Back up critical non-replaceable node identity & configs
# (Tor onion_v3_private_key, dpowcoin.conf, electrumx.conf, seeder settings, certbot hooks)
# WITHOUT blockchain data or RocksDB databases.
#
# Usage:
#   sudo ./scripts/backup-node-keys.sh [output_dir]
# Optional GPG encryption:
#   sudo GPG_RECIPIENT=you@example.com ./scripts/backup-node-keys.sh /root/backups

set -euo pipefail

[[ "${EUID}" -eq 0 ]] || { echo "[ERROR] Run as root (sudo $0)." >&2; exit 1; }

OUT_DIR="${1:-/root/dpc-backups}"
GPG_RECIPIENT="${GPG_RECIPIENT:-}"
STAMP="$(date -u +'%Y%m%d-%H%M%SZ')"
HOST_SHORT="$(hostname -s 2>/dev/null || echo dpcnode)"
ARCHIVE="${OUT_DIR}/dpc-node-keys-${HOST_SHORT}-${STAMP}.tar.gz"

mkdir -p "${OUT_DIR}"
chmod 0700 "${OUT_DIR}"

CANDIDATES=(
    "/var/lib/dpowcoin/onion_v3_private_key"
    "/etc/dpowcoin/dpowcoin.conf"
    "/etc/dpowcoin/cli.conf"
    "/etc/dpowcoin/healthcheck-alert.env"
    "/etc/tor/torrc.d/dpowcoin.conf"
    "/etc/electrumx.conf"
    "/etc/electrumx/banner.txt"
    "/opt/generic-seeder/settings.conf"
    "/etc/letsencrypt/renewal-hooks/deploy"
)

EXISTING=()
for p in "${CANDIDATES[@]}"; do
    if [[ -e "${p}" ]]; then
        EXISTING+=("${p#/}")
    fi
done

if [[ "${#EXISTING[@]}" -eq 0 ]]; then
    echo "[ERROR] No node identity or config files found to back up." >&2
    exit 1
fi

umask 0077
tar -C / -czf "${ARCHIVE}" "${EXISTING[@]}"
chmod 0600 "${ARCHIVE}"

echo "Created backup (${#EXISTING[@]} items): ${ARCHIVE}"
printf '  /%s\n' "${EXISTING[@]}"

if [[ -n "${GPG_RECIPIENT}" ]]; then
    command -v gpg >/dev/null 2>&1 || { echo "[ERROR] gpg not found for encryption." >&2; exit 1; }
    gpg --yes --encrypt --recipient "${GPG_RECIPIENT}" -o "${ARCHIVE}.gpg" "${ARCHIVE}"
    chmod 0600 "${ARCHIVE}.gpg"
    shred -u "${ARCHIVE}" 2>/dev/null || rm -f "${ARCHIVE}"
    echo "Encrypted with GPG for ${GPG_RECIPIENT}: ${ARCHIVE}.gpg"
fi

echo "Copy this archive to an offline machine and remove old copies from the VPS."
