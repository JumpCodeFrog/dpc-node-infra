#!/usr/bin/env bash
# 03-install-seeder.sh — Build and install dpowcore-project/generic-seeder in
# crawler + Cloudflare API mode (no public UDP/53 needed). Idempotent.
#
# Usage:
#   sudo ./scripts/03-install-seeder.sh
#       Install deps, build dnsseed, create venv, render settings.conf with
#       placeholders, install systemd units and start the crawler.
#
#   sudo CF_DOMAIN=example.com ./scripts/03-install-seeder.sh --configure-cloudflare
#       Prompt for a Cloudflare API token (hidden input, or piped via stdin),
#       write it into settings.conf and enable the 30-minute DNS upload timer.
#
#   sudo SEED_HOST=dpcseed.example.com SEED_NS=dpcnode.example.com ./scripts/03-install-seeder.sh --configure-local-dns
#       Run generic-seeder's built-in UDP/53 DNS server as the unprivileged 'seeder'
#       user (via CAP_NET_BIND_SERVICE) bound to the node's public IPv4 (so
#       systemd-resolved on 127.0.0.53:53 is untouched) and open 53/udp in UFW.
#
# Optional environment overrides:
#   SEEDER_DIR=/opt/generic-seeder
#   SEEDER_REPO=https://github.com/dpowcore-project/generic-seeder.git
#   NODE_PUBLIC_IP=<auto-detected>
#   CF_PREFIX=seed
#   SEED_MBOX=hostmaster.<SEED_NS>

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

SEEDER_DIR="${SEEDER_DIR:-/opt/generic-seeder}"
SEEDER_REPO="${SEEDER_REPO:-https://github.com/dpowcore-project/generic-seeder.git}"
SETTINGS="${SEEDER_DIR}/settings.conf"
TEMPLATE="${REPO_ROOT}/configs/generic-seeder.settings.conf.template"
CF_PREFIX="${CF_PREFIX:-seed}"
MODE="${1:-install}"

log() { printf '\n[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"; }
die() { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }

[[ "${EUID}" -eq 0 ]] || die "Run as root."

has_placeholders() {
    grep -q '__CF_DOMAIN__\|__CF_API_TOKEN__\|__NODE_PUBLIC_IP__' "${SETTINGS}"
}

# Replace KEY="..." in settings.conf without passing the value via argv.
set_setting() {
    local key="$1"
    SETTING_VALUE="$2" python3 - "${SETTINGS}" "${key}" <<'PY'
import os, re, sys
path, key = sys.argv[1], sys.argv[2]
value = os.environ["SETTING_VALUE"]
if '"' in value or "\n" in value:
    sys.exit("invalid characters in value")
text = open(path, encoding="utf-8").read()
pattern = re.compile(r'^(' + re.escape(key) + r'\s*=\s*)"[^"]*"', re.M)
if not pattern.search(text):
    sys.exit(f"key {key} not found in {path}")
text = pattern.sub(lambda m: m.group(1) + '"' + value + '"', text, count=1)
open(path, "w", encoding="utf-8").write(text)
PY
}

install_seeder() {
    log "1/6 Installing build dependencies..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y --no-install-recommends \
        build-essential git libboost-all-dev libssl-dev libcurl4-openssl-dev \
        libconfig++-dev python3 python3-venv

    log "2/6 Creating system user 'seeder'..."
    if ! id -u seeder >/dev/null 2>&1; then
        useradd --system --user-group --home-dir "${SEEDER_DIR}" \
            --no-create-home --shell /usr/sbin/nologin seeder
    fi

    log "3/6 Fetching ${SEEDER_REPO} into ${SEEDER_DIR}..."
    if [[ -d "${SEEDER_DIR}/.git" ]]; then
        git config --global --add safe.directory "${SEEDER_DIR}" || true
        git -C "${SEEDER_DIR}" pull --ff-only
    else
        git clone "${SEEDER_REPO}" "${SEEDER_DIR}"
    fi
    chown -R seeder:seeder "${SEEDER_DIR}"

    log "4/6 Building dnsseed..."
    runuser -u seeder -- make -C "${SEEDER_DIR}" -j"$(nproc)"
    [[ -x "${SEEDER_DIR}/dnsseed" ]] || die "dnsseed binary was not produced."

    log "5/6 Creating Python venv with cloudflare library..."
    if [[ ! -x "${SEEDER_DIR}/cf-venv/bin/python3" ]]; then
        runuser -u seeder -- python3 -m venv "${SEEDER_DIR}/cf-venv"
    fi
    runuser -u seeder -- "${SEEDER_DIR}/cf-venv/bin/pip" install --quiet --upgrade pip
    runuser -u seeder -- "${SEEDER_DIR}/cf-venv/bin/pip" install --quiet 'cloudflare>=3,<6'

    log "6/6 Rendering settings.conf and installing systemd units..."
    if [[ ! -f "${SETTINGS}" ]]; then
        install -o root -g seeder -m 0640 "${TEMPLATE}" "${SETTINGS}"
    fi
    chown root:seeder "${SETTINGS}"
    chmod 0640 "${SETTINGS}"

    if grep -q '__NODE_PUBLIC_IP__' "${SETTINGS}"; then
        local ip="${NODE_PUBLIC_IP:-}"
        if [[ -z "${ip}" ]]; then
            ip="$(curl -4 -fsS --max-time 8 https://api.ipify.org || true)"
        fi
        [[ "${ip}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Could not detect public IPv4; set NODE_PUBLIC_IP."
        set_setting seed_1 "${ip}"
        log "seed_1 set to this node's public IP ${ip}."
    fi

    for unit in dpow-seeder.service dpow-seeder-cf.service dpow-seeder-cf.timer; do
        install -m 0644 "${REPO_ROOT}/systemd/${unit}" "/etc/systemd/system/${unit}"
    done
    systemctl daemon-reload

    # The crawler does not need Cloudflare credentials; start it right away so
    # it builds up peer reliability statistics while DNS is being prepared.
    systemctl enable --now dpow-seeder.service

    if has_placeholders; then
        log "Crawler started. Cloudflare upload is NOT enabled yet (placeholders remain)."
        echo "Next: sudo CF_DOMAIN=<your-domain> $0 --configure-cloudflare"
    else
        systemctl enable --now dpow-seeder-cf.timer
        log "Crawler and Cloudflare upload timer are enabled."
    fi
}

configure_cloudflare() {
    [[ -f "${SETTINGS}" ]] || die "${SETTINGS} not found; run $0 first."
    [[ -n "${CF_DOMAIN:-}" ]] || die "Set CF_DOMAIN, e.g. CF_DOMAIN=example.com"
    [[ "${CF_DOMAIN}" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "Invalid CF_DOMAIN: ${CF_DOMAIN}"
    [[ "${CF_PREFIX}" =~ ^[A-Za-z0-9-]+$ ]] || die "Invalid CF_PREFIX: ${CF_PREFIX}"

    local token=""
    if [[ -t 0 ]]; then
        read -r -s -p "Cloudflare API token (Zone:DNS:Edit for ${CF_DOMAIN}): " token
        echo
    else
        IFS= read -r token || true
    fi
    token="${token//[[:space:]]/}"
    [[ -n "${token}" ]] || die "Empty token."
    [[ "${token}" =~ ^[A-Za-z0-9_-]+$ ]] || die "Token contains unexpected characters."

    log "Verifying token against Cloudflare API..."
    local verify
    verify="$(curl -fsS --max-time 15 -H "Authorization: Bearer ${token}" \
        https://api.cloudflare.com/client/v4/user/tokens/verify || true)"
    if ! grep -q '"status":"active"' <<< "${verify}"; then
        die "Cloudflare token verification failed (not active or wrong token)."
    fi

    set_setting cf_domain "${CF_DOMAIN}"
    set_setting cf_domain_prefix "${CF_PREFIX}"
    set_setting cf_api_key "${token}"
    unset token
    chown root:seeder "${SETTINGS}"
    chmod 0640 "${SETTINGS}"

    has_placeholders && die "settings.conf still contains placeholders."

    systemctl enable --now dpow-seeder-cf.timer
    log "Cloudflare upload enabled for ${CF_PREFIX}.${CF_DOMAIN} (every 30 min)."
    echo "Test now:  sudo systemctl start dpow-seeder-cf.service && journalctl -u dpow-seeder-cf.service -n 30"
}

configure_local_dns() {
    [[ -x "${SEEDER_DIR}/dnsseed" ]] || die "${SEEDER_DIR}/dnsseed not found; run $0 first."
    [[ -n "${SEED_HOST:-}" ]] || die "Set SEED_HOST, e.g. SEED_HOST=dpcseed.example.com"
    [[ -n "${SEED_NS:-}" ]] || die "Set SEED_NS (A-record pointing to this VPS), e.g. SEED_NS=dpcnode.example.com"
    [[ "${SEED_HOST}" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "Invalid SEED_HOST: ${SEED_HOST}"
    [[ "${SEED_NS}" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "Invalid SEED_NS: ${SEED_NS}"

    local mbox="${SEED_MBOX:-hostmaster.${SEED_NS}}"
    local ip="${NODE_PUBLIC_IP:-}"
    if [[ -z "${ip}" ]]; then
        ip="$(curl -4 -fsS --max-time 8 https://api.ipify.org || true)"
    fi
    [[ "${ip}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Could not detect public IPv4; set NODE_PUBLIC_IP."

    log "Configuring systemd drop-in for local UDP/53 DNS mode on ${ip}:53..."
    install -d -m 0755 /etc/systemd/system/dpow-seeder.service.d
    cat > /etc/systemd/system/dpow-seeder.service.d/local-dns.conf <<EOF
[Service]
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
ExecStart=
ExecStart=${SEEDER_DIR}/dnsseed -a ::ffff:${ip} -p 53 -h ${SEED_HOST} -n ${SEED_NS} -m ${mbox}
EOF

    if ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow 53/udp comment 'Dpowcoin DNS Seeder'
    fi

    systemctl disable --now dpow-seeder-cf.timer 2>/dev/null || true
    systemctl daemon-reload
    systemctl restart dpow-seeder.service
    sleep 2
    systemctl is-active --quiet dpow-seeder.service || die "dpow-seeder.service failed to start."

    log "Local DNS seeder active on ${ip}:53 (host=${SEED_HOST}, ns=${SEED_NS})."
    echo "Ensure NS record '${SEED_HOST} -> ${SEED_NS}' exists in your DNS provider, then test:"
    echo "  dig @${ip} ${SEED_HOST} A"
}

case "${MODE}" in
    install)                install_seeder ;;
    --configure-cloudflare) configure_cloudflare ;;
    --configure-local-dns)  configure_local_dns ;;
    *)                      die "Unknown mode: ${MODE}" ;;
esac
