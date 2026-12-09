#!/usr/bin/env bash
# healthcheck.sh — Check sync status, P2P inbound/outbound peers, Tor onion address,
# explorer height drift, disk space, and memory on a Dpowcoin Core VPS node.
#
# Usage:
#   sudo ./scripts/healthcheck.sh
# Optional environment overrides:
#   CLI_CONF=/etc/dpowcoin/cli.conf
#   EXPLORER_API=https://explorer.dpowcore.org/api/getblockcount

set -euo pipefail

CLI_CONF="${CLI_CONF:-/etc/dpowcoin/cli.conf}"
EXPLORER_API="${EXPLORER_API:-https://explorer.dpowcore.org/api/getblockcount}"
DATADIR="${DATADIR:-/var/lib/dpowcoin}"

for bin in dpowcoin-cli jq curl; do
    command -v "${bin}" >/dev/null 2>&1 || { echo "[FAIL] Missing binary: ${bin}" >&2; exit 1; }
done

CLI_ARGS=()
if [[ -r "${CLI_CONF}" ]]; then
    CLI_ARGS+=("-conf=${CLI_CONF}")
else
    CLI_ARGS+=("-conf=/etc/dpowcoin/dpowcoin.conf" "-datadir=${DATADIR}")
fi

echo "=== Dpowcoin Node Health Check ($(date -u +'%Y-%m-%d %H:%M:%S UTC')) ==="

if ! systemctl is-active --quiet dpowcoind; then
    echo "[FAIL] systemd service dpowcoind is NOT active!"
    exit 1
fi
echo "[OK]   systemd: dpowcoind is active"

if systemctl is-active --quiet tor 2>/dev/null; then
    echo "[OK]   systemd: tor is active"
else
    echo "[WARN] systemd: tor is NOT active"
fi

CHAIN_JSON="$(dpowcoin-cli "${CLI_ARGS[@]}" getblockchaininfo)" || {
    echo "[FAIL] RPC getblockchaininfo failed. Check ${CLI_CONF} credentials." >&2
    exit 1
}
NET_JSON="$(dpowcoin-cli "${CLI_ARGS[@]}" getnetworkinfo)"
PEERS_JSON="$(dpowcoin-cli "${CLI_ARGS[@]}" getpeerinfo)"
EXPLORER_HEIGHT="$(curl -fsS --max-time 8 "${EXPLORER_API}" 2>/dev/null || true)"

BLOCKS="$(jq -r '.blocks' <<< "${CHAIN_JSON}")"
HEADERS="$(jq -r '.headers' <<< "${CHAIN_JSON}")"
IBD="$(jq -r '.initialblockdownload' <<< "${CHAIN_JSON}")"
PROG="$(jq -r '(.verificationprogress * 10000 | round) / 100' <<< "${CHAIN_JSON}")"
SIZE_GB="$(jq -r '(.size_on_disk / 1073741824 * 100 | round) / 100' <<< "${CHAIN_JSON}")"

SUBVER="$(jq -r '.subversion' <<< "${NET_JSON}")"
CONN_TOTAL="$(jq -r '.connections' <<< "${NET_JSON}")"
CONN_IN="$(jq -r '.connections_in' <<< "${NET_JSON}")"
CONN_OUT="$(jq -r '.connections_out' <<< "${NET_JSON}")"
ONION_ADDRS="$(jq -r '[.localaddresses[]? | select(.address | endswith(".onion")) | "\(.address):\(.port)"] | join(", ")' <<< "${NET_JSON}")"
CLEAR_ADDRS="$(jq -r '[.localaddresses[]? | select(.address | endswith(".onion") | not) | "\(.address):\(.port)"] | join(", ")' <<< "${NET_JSON}")"

echo "Node:       ${SUBVER}"
echo "Sync:       blocks=${BLOCKS} / headers=${HEADERS} (${PROG}%), IBD=${IBD}, disk=${SIZE_GB} GiB"

# During initial header presync (anti-DoS PoW check before storing headers),
# getblockchaininfo reports headers=0. Show presync progress from peers instead.
PRESYNC="$(jq -r '[.[].presynced_headers // -1] | max // -1' <<< "${PEERS_JSON}")"
if [[ "${HEADERS}" -eq 0 && "${PRESYNC}" -gt 0 ]]; then
    PRESYNC_TARGET=0
    [[ "${EXPLORER_HEIGHT}" =~ ^[0-9]+$ ]] && PRESYNC_TARGET="${EXPLORER_HEIGHT}"
    if [[ "${PRESYNC_TARGET}" -gt 0 ]]; then
        PRESYNC_PCT="$(awk -v a="${PRESYNC}" -v b="${PRESYNC_TARGET}" 'BEGIN { printf "%.2f", a * 100 / b }')"
        echo "Presync:    headers ${PRESYNC} / ~${PRESYNC_TARGET} (${PRESYNC_PCT}%) — PoW anti-DoS stage, normal on first start"
    else
        echo "Presync:    headers ${PRESYNC} — PoW anti-DoS stage, normal on first start"
    fi
fi
echo "Peers:      total=${CONN_TOTAL} (in=${CONN_IN}, out=${CONN_OUT})"
echo "Clearnet:   ${CLEAR_ADDRS:-none detected yet}"
echo "Tor Onion:  ${ONION_ADDRS:-not announced yet}"

EXIT_CODE=0

if [[ "${CONN_IN}" -eq 0 ]]; then
    if [[ "${IBD}" == "true" ]]; then
        echo "[INFO] connections_in=0 — expected during initial sync; peers start connecting after IBD."
    else
        echo "[WARN] connections_in=0 — check UFW/provider firewall on 42003/tcp (or wait a few hours for addr propagation)."
    fi
fi

if [[ -z "${ONION_ADDRS}" ]]; then
    echo "[WARN] No .onion local address yet — verify tor.service, torrc ControlPort, and debian-tor group."
fi

if [[ "${EXPLORER_HEIGHT}" =~ ^[0-9]+$ ]]; then
    DIFF="$((EXPLORER_HEIGHT - BLOCKS))"
    echo "Explorer:   height=${EXPLORER_HEIGHT} (delta=${DIFF} blocks)"
    if [[ "${IBD}" == "false" && "${DIFF}" -gt 6 ]]; then
        echo "[WARN] Node is behind explorer.dpowcore.org by ${DIFF} blocks!"
        EXIT_CODE=2
    fi
else
    echo "Explorer:   unreachable (${EXPLORER_API})"
fi

echo "--- System resources ---"
df -h / "${DATADIR}" 2>/dev/null | awk 'NR==1 || !seen[$1]++'
free -h

exit "${EXIT_CODE}"
