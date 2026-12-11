#!/usr/bin/env bash
# 04-install-electrumx.sh — Build, configure, and start dpowcore-project/electrumx
# with RocksDB, uvloop, dedicated dpowcoind rpcauth, and Let's Encrypt TLS.
# Idempotent: safe to re-run for upgrades or certificate updates.
#
# Prerequisites:
#   - dpowcoind must be 100% synced (IBD=false) with txindex=1 synced.
#   - ELECTRUM_DOMAIN must resolve to this VPS's public IPv4 (for standalone HTTP-01)
#     or have Cloudflare DNS-01 credentials in /etc/letsencrypt/cloudflare.ini.
#
# Usage:
#   sudo ELECTRUM_DOMAIN=electrum.example.com ./scripts/04-install-electrumx.sh
#
# Optional environment overrides:
#   TLS_MODE=standalone|cloudflare     (default: standalone, uses port 80 HTTP-01)
#   CERTBOT_EMAIL=you@example.com      (default: empty -> register without email)
#   CERTBOT_STAGING=0                  (set to 1 to test against Let's Encrypt staging)
#   ELECTRUMX_DIR=/opt/electrumx
#   ELECTRUMX_REPO=https://github.com/dpowcore-project/electrumx.git
#   ELECTRUM_SSL_PORT=50002
#   ELECTRUM_WSS_PORT=50004
#   CLI_CONF=/etc/dpowcoin/cli.conf
#   DPOWCOIN_CONF=/etc/dpowcoin/dpowcoin.conf

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

ELECTRUM_DOMAIN="${ELECTRUM_DOMAIN:-}"
TLS_MODE="${TLS_MODE:-standalone}"
CERTBOT_EMAIL="${CERTBOT_EMAIL:-}"
CERTBOT_STAGING="${CERTBOT_STAGING:-0}"
ELECTRUMX_DIR="${ELECTRUMX_DIR:-/opt/electrumx}"
ELECTRUMX_REPO="${ELECTRUMX_REPO:-https://github.com/dpowcore-project/electrumx.git}"
ELECTRUM_SSL_PORT="${ELECTRUM_SSL_PORT:-50002}"
ELECTRUM_WSS_PORT="${ELECTRUM_WSS_PORT:-50004}"
CLI_CONF="${CLI_CONF:-/etc/dpowcoin/cli.conf}"
DPOWCOIN_CONF="${DPOWCOIN_CONF:-/etc/dpowcoin/dpowcoin.conf}"
ELECTRUMX_CONF="/etc/electrumx.conf"
SSL_DIR="/etc/electrumx/ssl"
DB_DIR="/var/lib/electrumx/db"

log()  { printf '\n[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"; }
warn() { printf '\n[WARN] %s\n' "$*" >&2; }
die()  { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }

[[ "${EUID}" -eq 0 ]] || die "Run as root (e.g. sudo ELECTRUM_DOMAIN=... $0)."
[[ -n "${ELECTRUM_DOMAIN}" ]] || die "Set ELECTRUM_DOMAIN, e.g. ELECTRUM_DOMAIN=electrum.example.com"
[[ "${ELECTRUM_DOMAIN}" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "Invalid ELECTRUM_DOMAIN: ${ELECTRUM_DOMAIN}"
[[ "${TLS_MODE}" == "standalone" || "${TLS_MODE}" == "cloudflare" ]] || die "TLS_MODE must be 'standalone' or 'cloudflare'."
[[ -f "${DPOWCOIN_CONF}" ]] || die "Missing ${DPOWCOIN_CONF}. Deploy and sync dpowcoind first."

for bin in curl jq dpowcoin-cli python3 git; do
    command -v "${bin}" >/dev/null 2>&1 || die "Required tool not found: ${bin}"
done

log "1/7 Checking dpowcoind sync and txindex readiness..."
systemctl is-active --quiet dpowcoind || die "dpowcoind is not running."
CLI_ARGS=("-conf=${DPOWCOIN_CONF}" "-datadir=/var/lib/dpowcoin")
[[ -r "${CLI_CONF}" ]] && CLI_ARGS=("-conf=${CLI_CONF}")

CHAIN_JSON="$(dpowcoin-cli "${CLI_ARGS[@]}" getblockchaininfo)" || die "Failed to query dpowcoind RPC."
IBD="$(jq -r '.initialblockdownload' <<< "${CHAIN_JSON}")"
BLOCKS="$(jq -r '.blocks' <<< "${CHAIN_JSON}")"
[[ "${IBD}" == "false" ]] || die "dpowcoind is still in initial block download (blocks=${BLOCKS}). Wait until 100% synced."

IDX_JSON="$(dpowcoin-cli "${CLI_ARGS[@]}" getindexinfo)"
TXINDEX_SYNCED="$(jq -r '.txindex.synced // false' <<< "${IDX_JSON}")"
[[ "${TXINDEX_SYNCED}" == "true" ]] || die "dpowcoind txindex is not synced (txindex.synced=${TXINDEX_SYNCED})."
log "dpowcoind ready: blocks=${BLOCKS}, IBD=false, txindex.synced=true."

log "2/7 Installing ElectrumX, RocksDB, and Certbot packages..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
PKGS=(
    build-essential certbot git libbz2-dev libgflags-dev libleveldb-dev
    librocksdb-dev libsnappy-dev pkg-config python3-dev python3-venv zlib1g-dev
)
[[ "${TLS_MODE}" == "cloudflare" ]] && PKGS+=(python3-certbot-dns-cloudflare)
apt-get install -y --no-install-recommends "${PKGS[@]}"

log "3/7 Creating system user 'electrumx' and directories..."
if ! id -u electrumx >/dev/null 2>&1; then
    useradd --system --user-group --home-dir /var/lib/electrumx \
        --no-create-home --shell /usr/sbin/nologin electrumx
fi
install -d -o electrumx -g electrumx -m 0750 /var/lib/electrumx "${DB_DIR}"
install -d -o root -g electrumx -m 0750 /etc/electrumx "${SSL_DIR}"

log "4/7 Fetching ${ELECTRUMX_REPO} and installing Python venv..."
if [[ -d "${ELECTRUMX_DIR}/.git" ]]; then
    git config --global --add safe.directory "${ELECTRUMX_DIR}" || true
    git -C "${ELECTRUMX_DIR}" pull --ff-only
else
    git clone "${ELECTRUMX_REPO}" "${ELECTRUMX_DIR}"
fi
chown -R electrumx:electrumx "${ELECTRUMX_DIR}"

if [[ ! -x "${ELECTRUMX_DIR}/venv/bin/python3" ]]; then
    runuser -u electrumx -- python3 -m venv "${ELECTRUMX_DIR}/venv"
fi
runuser -u electrumx -- "${ELECTRUMX_DIR}/venv/bin/pip" install --quiet --upgrade pip setuptools wheel
runuser -u electrumx -- "${ELECTRUMX_DIR}/venv/bin/pip" install --quiet "${ELECTRUMX_DIR}"
[[ -x "${ELECTRUMX_DIR}/venv/bin/electrumx_server" ]] || die "electrumx_server entrypoint missing after pip install."

log "5/7 Configuring dedicated dpowcoind rpcauth and ${ELECTRUMX_CONF}..."
NEED_NEW_CREDS=0
if [[ ! -f "${ELECTRUMX_CONF}" ]] || grep -q 'REPLACE_WITH_RPCPASSWORD' "${ELECTRUMX_CONF}"; then
    NEED_NEW_CREDS=1
fi

if [[ "${NEED_NEW_CREDS}" -eq 1 ]]; then
    python3 - "${REPO_ROOT}/configs/electrumx.conf.template" "${ELECTRUMX_CONF}" "${DPOWCOIN_CONF}" \
        "${ELECTRUM_SSL_PORT}" "${ELECTRUM_WSS_PORT}" <<'PY'
import hmac
import re
import secrets
import sys
from pathlib import Path

tmpl_path, ex_conf_path, dpc_conf_path, ssl_port, wss_port = sys.argv[1:6]

salt = secrets.token_hex(16)
password = secrets.token_urlsafe(32)
digest = hmac.new(salt.encode("utf-8"), password.encode("utf-8"), "SHA256").hexdigest()
rpcauth_line = f"rpcauth=electrumx:{salt}${digest}"

dpc_text = Path(dpc_conf_path).read_text(encoding="utf-8")
dpc_lines = [l for l in dpc_text.splitlines() if not l.startswith("rpcauth=electrumx:")]
dpc_lines.append(rpcauth_line)
Path(dpc_conf_path).write_text("\n".join(dpc_lines) + "\n", encoding="utf-8")

ex_text = Path(tmpl_path).read_text(encoding="utf-8")
ex_text = ex_text.replace("REPLACE_WITH_RPCPASSWORD", password)
ex_text = re.sub(
    r"^SERVICES=.*$",
    f"SERVICES=ssl://:{ssl_port},wss://:{wss_port},rpc://127.0.0.1:8000",
    ex_text,
    flags=re.M,
)
Path(ex_conf_path).write_text(ex_text, encoding="utf-8")
PY
    chown root:dpowcoin "${DPOWCOIN_CONF}"
    chmod 0640 "${DPOWCOIN_CONF}"
    chown root:electrumx "${ELECTRUMX_CONF}"
    chmod 0640 "${ELECTRUMX_CONF}"

    log "Restarting dpowcoind to load new electrumx rpcauth credentials..."
    systemctl restart dpowcoind
    # Wait up to 60s for RPC to come back after restart
    for _ in $(seq 1 30); do
        if dpowcoin-cli "${CLI_ARGS[@]}" getblockcount >/dev/null 2>&1; then
            break
        fi
        sleep 2
    done
    dpowcoin-cli "${CLI_ARGS[@]}" getblockcount >/dev/null || die "dpowcoind RPC did not come back in time."
else
    log "${ELECTRUMX_CONF} already configured; preserving existing RPC credentials."
fi

log "6/7 Issuing / checking Let's Encrypt TLS certificate for ${ELECTRUM_DOMAIN} (${TLS_MODE})..."
install -d -m 0755 /etc/letsencrypt/renewal-hooks/deploy
cat > /etc/letsencrypt/renewal-hooks/deploy/electrumx-ssl.sh <<EOF
#!/usr/bin/env bash
set -euo pipefail
LIVE="/etc/letsencrypt/live/${ELECTRUM_DOMAIN}"
if [[ -f "\${LIVE}/fullchain.pem" && -f "\${LIVE}/privkey.pem" ]]; then
    install -o root -g electrumx -m 0640 "\${LIVE}/fullchain.pem" "${SSL_DIR}/fullchain.pem"
    install -o root -g electrumx -m 0640 "\${LIVE}/privkey.pem" "${SSL_DIR}/privkey.pem"
    systemctl try-restart electrumx || true
fi
EOF
chmod 0755 /etc/letsencrypt/renewal-hooks/deploy/electrumx-ssl.sh

CERT_ARGS=(
    certonly --non-interactive --agree-tos --keep-until-expiring
    -d "${ELECTRUM_DOMAIN}"
)
if [[ -n "${CERTBOT_EMAIL}" ]]; then
    CERT_ARGS+=(--email "${CERTBOT_EMAIL}")
else
    CERT_ARGS+=(--register-unsafely-without-email)
fi
[[ "${CERTBOT_STAGING}" == "1" ]] && CERT_ARGS+=(--staging)

if [[ "${TLS_MODE}" == "standalone" ]]; then
    if ss -tln | grep -qE ':80\b'; then
        die "Port 80 is currently in use; stop the HTTP server or use TLS_MODE=cloudflare."
    fi
    CERT_ARGS+=(--standalone)
    if ufw status 2>/dev/null | grep -q "Status: active" && ! ufw status | grep -qE '^80/tcp\b'; then
        CERT_ARGS+=(
            --pre-hook "ufw allow 80/tcp comment 'Certbot HTTP-01'"
            --post-hook "ufw delete allow 80/tcp || true"
        )
    fi
else
    CF_INI="/etc/letsencrypt/cloudflare.ini"
    [[ -f "${CF_INI}" ]] || die "Missing ${CF_INI} (dns_cloudflare_api_token = ...)."
    chmod 0600 "${CF_INI}"
    CERT_ARGS+=(--dns-cloudflare --dns-cloudflare-credentials "${CF_INI}" --dns-cloudflare-propagation-seconds 60)
fi

certbot "${CERT_ARGS[@]}"

LIVE_DIR="/etc/letsencrypt/live/${ELECTRUM_DOMAIN}"
[[ -f "${LIVE_DIR}/fullchain.pem" && -f "${LIVE_DIR}/privkey.pem" ]] \
    || die "Certificate files missing in ${LIVE_DIR}."
CERT_CHANGED=0
if ! cmp -s "${LIVE_DIR}/fullchain.pem" "${SSL_DIR}/fullchain.pem" 2>/dev/null \
    || ! cmp -s "${LIVE_DIR}/privkey.pem" "${SSL_DIR}/privkey.pem" 2>/dev/null; then
    CERT_CHANGED=1
fi
install -o root -g electrumx -m 0640 "${LIVE_DIR}/fullchain.pem" "${SSL_DIR}/fullchain.pem"
install -o root -g electrumx -m 0640 "${LIVE_DIR}/privkey.pem" "${SSL_DIR}/privkey.pem"

log "7/7 Opening ElectrumX UFW ports (${ELECTRUM_SSL_PORT}/tcp, ${ELECTRUM_WSS_PORT}/tcp) and starting electrumx.service..."
if ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${ELECTRUM_SSL_PORT}/tcp" comment 'ElectrumX SSL'
    ufw allow "${ELECTRUM_WSS_PORT}/tcp" comment 'ElectrumX WSS'
fi

install -m 0644 "${REPO_ROOT}/systemd/electrumx.service" /etc/systemd/system/electrumx.service
systemctl daemon-reload
systemctl enable electrumx
if [[ "${CERT_CHANGED}" -eq 1 ]] || ! systemctl is-active --quiet electrumx; then
    systemctl restart electrumx
fi
sleep 3
systemctl --no-pager -l status electrumx | head -n 20

cat <<EOF

======================================================================
ElectrumX installed and started for ${ELECTRUM_DOMAIN}!
  SSL endpoint: ssl://${ELECTRUM_DOMAIN}:${ELECTRUM_SSL_PORT}
  WSS endpoint: wss://${ELECTRUM_DOMAIN}:${ELECTRUM_WSS_PORT}

Useful checks:
  sudo journalctl -u electrumx -f
  sudo /opt/electrumx/venv/bin/electrumx_rpc -p 8000 getinfo
  openssl s_client -connect ${ELECTRUM_DOMAIN}:${ELECTRUM_SSL_PORT} -servername ${ELECTRUM_DOMAIN} </dev/null
======================================================================
EOF
