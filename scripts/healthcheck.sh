#!/usr/bin/env bash
# healthcheck.sh — Full-stack health check for a Dpowcoin Core VPS node:
#   - dpowcoind service, sync/presync status, P2P inbound/outbound, Tor .onion, explorer height drift
#   - ElectrumX service, local RPC db_height lag, and TLS certificate expiration (< 14 days warning)
#   - generic-seeder service, dnsseed.dump live peer count, Cloudflare timer or local UDP/53 DNS
#   - Disk space and memory
#
# Exit codes:
#   0 = all checked components healthy
#   1 = critical failure (core service down, RPC failed, cert expired)
#   2 = warning (sync lag, missing .onion, cert expiring soon, seeder stale)
#
# Usage:
#   sudo ./scripts/healthcheck.sh
# Optional environment overrides:
#   CLI_CONF=/etc/dpowcoin/cli.conf
#   EXPLORER_API=https://explorer.dpowcore.org/api/getblockcount
#   ELECTRUMX_RPC_PORT=8000
#   ELECTRUMX_SSL_CERT=/etc/electrumx/ssl/fullchain.pem
#   CERT_WARN_DAYS=14
#   SEEDER_DIR=/opt/generic-seeder

set -euo pipefail

CLI_CONF="${CLI_CONF:-/etc/dpowcoin/cli.conf}"
EXPLORER_API="${EXPLORER_API:-https://explorer.dpowcore.org/api/getblockcount}"
DATADIR="${DATADIR:-/var/lib/dpowcoin}"
ELECTRUMX_RPC_PORT="${ELECTRUMX_RPC_PORT:-8000}"
ELECTRUMX_RPC_BIN="${ELECTRUMX_RPC_BIN:-/opt/electrumx/venv/bin/electrumx_rpc}"
ELECTRUMX_SSL_CERT="${ELECTRUMX_SSL_CERT:-/etc/electrumx/ssl/fullchain.pem}"
CERT_WARN_DAYS="${CERT_WARN_DAYS:-14}"
SEEDER_DIR="${SEEDER_DIR:-/opt/generic-seeder}"

for bin in dpowcoin-cli jq curl; do
    command -v "${bin}" >/dev/null 2>&1 || { echo "[FAIL] Missing binary: ${bin}" >&2; exit 1; }
done

EXIT_CODE=0
mark_warn() { [[ "${EXIT_CODE}" -eq 0 ]] && EXIT_CODE=2 || true; }
mark_fail() { EXIT_CODE=1; }

CLI_ARGS=()
if [[ -r "${CLI_CONF}" ]]; then
    CLI_ARGS+=("-conf=${CLI_CONF}")
else
    CLI_ARGS+=("-conf=/etc/dpowcoin/dpowcoin.conf" "-datadir=${DATADIR}")
fi

echo "=== Dpowcoin Node Full-Stack Health Check ($(date -u +'%Y-%m-%d %H:%M:%S UTC')) ==="

# ---------------------------------------------------------------------------
# 1. Dpowcoin Core + Tor
# ---------------------------------------------------------------------------
if ! systemctl is-active --quiet dpowcoind; then
    echo "[FAIL] systemd: dpowcoind is NOT active!"
    exit 1
fi
echo "[OK]   systemd: dpowcoind is active"

if systemctl is-active --quiet tor 2>/dev/null; then
    echo "[OK]   systemd: tor is active"
else
    echo "[WARN] systemd: tor is NOT active"
    mark_warn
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
SIZE_MB="$(jq -r '(.size_on_disk / 1048576 * 10 | round) / 10' <<< "${CHAIN_JSON}")"

SUBVER="$(jq -r '.subversion' <<< "${NET_JSON}")"
CONN_TOTAL="$(jq -r '.connections' <<< "${NET_JSON}")"
CONN_IN="$(jq -r '.connections_in' <<< "${NET_JSON}")"
CONN_OUT="$(jq -r '.connections_out' <<< "${NET_JSON}")"
ONION_ADDRS="$(jq -r '[.localaddresses[]? | select(.address | endswith(".onion")) | "\(.address):\(.port)"] | join(", ")' <<< "${NET_JSON}")"
CLEAR_ADDRS="$(jq -r '[.localaddresses[]? | select(.address | endswith(".onion") | not) | "\(.address):\(.port)"] | join(", ")' <<< "${NET_JSON}")"

echo "Node:       ${SUBVER}"
echo "Sync:       blocks=${BLOCKS} / headers=${HEADERS} (${PROG}%), IBD=${IBD}, disk=${SIZE_MB} MiB"

# During initial header presync (Argon2id anti-DoS check before storing headers),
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

if [[ "${CONN_IN}" -eq 0 ]]; then
    if [[ "${IBD}" == "true" ]]; then
        echo "[INFO] connections_in=0 — expected during initial sync; peers start connecting after IBD."
    else
        echo "[WARN] connections_in=0 — check UFW/provider firewall on 42003/tcp (or wait for addr propagation)."
        mark_warn
    fi
fi

if [[ -z "${ONION_ADDRS}" ]]; then
    echo "[WARN] No .onion local address yet — verify tor.service, torrc ControlPort, and debian-tor group."
    mark_warn
fi

if [[ "${EXPLORER_HEIGHT}" =~ ^[0-9]+$ ]]; then
    DIFF="$((EXPLORER_HEIGHT - BLOCKS))"
    echo "Explorer:   height=${EXPLORER_HEIGHT} (delta=${DIFF} blocks)"
    if [[ "${IBD}" == "false" && "${DIFF}" -gt 6 ]]; then
        echo "[WARN] Node is behind explorer.dpowcore.org by ${DIFF} blocks!"
        mark_warn
    fi
else
    echo "Explorer:   unreachable (${EXPLORER_API})"
fi

# ---------------------------------------------------------------------------
# 2. ElectrumX + TLS certificate expiry (if installed)
# ---------------------------------------------------------------------------
if systemctl list-unit-files electrumx.service --no-legend 2>/dev/null | grep -q '^electrumx\.service'; then
    echo "--- ElectrumX ---"
    if systemctl is-active --quiet electrumx; then
        echo "[OK]   systemd: electrumx is active"
        if [[ -x "${ELECTRUMX_RPC_BIN}" ]]; then
            EX_JSON="$("${ELECTRUMX_RPC_BIN}" -p "${ELECTRUMX_RPC_PORT}" getinfo 2>/dev/null || true)"
            if [[ -n "${EX_JSON}" ]] && jq -e . >/dev/null 2>&1 <<< "${EX_JSON}"; then
                EX_VER="$(jq -r '.version // "unknown"' <<< "${EX_JSON}")"
                EX_DB_H="$(jq -r '.["db height"] // .db_height // -1' <<< "${EX_JSON}")"
                EX_SESS="$(jq -r 'if (.sessions | type) == "object" then (.sessions.count // 0) else (.sessions // 0) end' <<< "${EX_JSON}")"
                EX_UP="$(jq -r '.uptime // ""' <<< "${EX_JSON}")"
                echo "ElectrumX:  ${EX_VER}, db_height=${EX_DB_H}, sessions=${EX_SESS}${EX_UP:+, uptime=${EX_UP}}"
                if [[ "${EX_DB_H}" =~ ^[0-9]+$ && "${IBD}" == "false" ]]; then
                    EX_DIFF="$((BLOCKS - EX_DB_H))"
                    if [[ "${EX_DIFF}" -gt 6 ]]; then
                        echo "[WARN] ElectrumX db_height lags dpowcoind by ${EX_DIFF} blocks!"
                        mark_warn
                    fi
                fi
            else
                echo "[WARN] ElectrumX local RPC on 127.0.0.1:${ELECTRUMX_RPC_PORT} did not return valid JSON."
                mark_warn
            fi
        fi
    else
        echo "[FAIL] systemd: electrumx is NOT active!"
        mark_fail
    fi

    if [[ -r "${ELECTRUMX_SSL_CERT}" ]] && command -v openssl >/dev/null 2>&1; then
        CERT_END="$(openssl x509 -enddate -noout -in "${ELECTRUMX_SSL_CERT}" 2>/dev/null | cut -d= -f2 || true)"
        WARN_SECS="$((CERT_WARN_DAYS * 86400))"
        if ! openssl x509 -checkend 0 -noout -in "${ELECTRUMX_SSL_CERT}" >/dev/null 2>&1; then
            echo "[FAIL] ElectrumX TLS certificate is EXPIRED (${CERT_END})!"
            mark_fail
        elif ! openssl x509 -checkend "${WARN_SECS}" -noout -in "${ELECTRUMX_SSL_CERT}" >/dev/null 2>&1; then
            echo "[WARN] ElectrumX TLS certificate expires within ${CERT_WARN_DAYS} days (${CERT_END})!"
            mark_warn
        else
            echo "[OK]   TLS cert valid until: ${CERT_END}"
        fi
    fi
fi

# ---------------------------------------------------------------------------
# 3. generic-seeder (if installed)
# ---------------------------------------------------------------------------
if systemctl list-unit-files dpow-seeder.service --no-legend 2>/dev/null | grep -q '^dpow-seeder\.service'; then
    echo "--- DNS Seeder ---"
    if systemctl is-active --quiet dpow-seeder; then
        echo "[OK]   systemd: dpow-seeder is active"
    else
        echo "[FAIL] systemd: dpow-seeder is NOT active!"
        mark_fail
    fi

    DUMP_FILE="${SEEDER_DIR}/dnsseed.dump"
    if [[ -r "${DUMP_FILE}" ]]; then
        GOOD_IPS="$(awk 'NR>1 && $2==1 {c++} END {print c+0}' "${DUMP_FILE}" 2>/dev/null || echo 0)"
        DUMP_AGE="$(( $(date +%s) - $(stat -c %Y "${DUMP_FILE}" 2>/dev/null || echo 0) ))"
        echo "Seeder:     good_nodes=${GOOD_IPS}, dump_age=${DUMP_AGE}s (${DUMP_FILE})"
        if [[ "${GOOD_IPS}" -eq 0 ]]; then
            echo "[WARN] generic-seeder dnsseed.dump currently lists 0 good nodes."
            mark_warn
        fi
        if [[ "${DUMP_AGE}" -gt 7200 ]]; then
            echo "[WARN] generic-seeder dnsseed.dump is older than 2 hours (${DUMP_AGE}s)."
            mark_warn
        fi
    else
        echo "[INFO] ${DUMP_FILE} not generated yet (initial crawl may still be running)."
    fi

    if systemctl is-enabled --quiet dpow-seeder-cf.timer 2>/dev/null; then
        if systemctl is-active --quiet dpow-seeder-cf.timer; then
            echo "[OK]   systemd: dpow-seeder-cf.timer is active"
        else
            echo "[WARN] systemd: dpow-seeder-cf.timer is enabled but NOT active"
            mark_warn
        fi
    fi
fi

# ---------------------------------------------------------------------------
# 4. System resources
# ---------------------------------------------------------------------------
echo "--- System resources ---"
df -h / "${DATADIR}" 2>/dev/null | awk 'NR==1 || !seen[$1]++'
ROOT_PCT="$(df -P / | awk 'NR==2 {gsub(/%/, "", $5); print $5}')"
if [[ "${ROOT_PCT}" =~ ^[0-9]+$ && "${ROOT_PCT}" -ge 85 ]]; then
    echo "[WARN] Root filesystem usage is ${ROOT_PCT}% (>= 85%)!"
    mark_warn
fi
free -h

exit "${EXIT_CODE}"
