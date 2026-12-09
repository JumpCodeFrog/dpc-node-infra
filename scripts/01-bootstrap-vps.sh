#!/usr/bin/env bash
# 01-bootstrap-vps.sh — Prepare an Ubuntu 24.04 LTS / Debian 12 VPS for a public Dpowcoin Core node + Tor.
# Idempotent: safe to re-run.
#
# Usage:
#   sudo ./scripts/01-bootstrap-vps.sh
# Optional environment overrides:
#   SSH_PORT=22                # Change if your SSH daemon listens on a custom port
#   SWAP_SIZE_GB=2             # Size of /swapfile to create if no swap exists (0 to skip)
#   OPEN_ELECTRUMX_PORTS=0     # Set to 1 to open 50002/tcp (SSL) in UFW now
#   HARDEN_SSH=0               # Set to 1 to disable SSH password login (only if authorized_keys exists)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

SSH_PORT="${SSH_PORT:-22}"
SWAP_SIZE_GB="${SWAP_SIZE_GB:-2}"
OPEN_ELECTRUMX_PORTS="${OPEN_ELECTRUMX_PORTS:-0}"
HARDEN_SSH="${HARDEN_SSH:-0}"

log()  { printf '\n[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"; }
warn() { printf '\n[WARN] %s\n' "$*" >&2; }
die()  { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }

[[ "${EUID}" -eq 0 ]] || die "Run as root (e.g. sudo $0)."

log "1/7 Updating packages and installing base dependencies..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get upgrade -y
apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    fail2ban \
    gnupg \
    jq \
    python3 \
    tor \
    ufw \
    unattended-upgrades

log "2/7 Configuring swap (${SWAP_SIZE_GB}G if none active)..."
if [[ "${SWAP_SIZE_GB}" -gt 0 ]]; then
    if [[ -z "$(swapon --show --noheadings)" ]]; then
        if [[ ! -f /swapfile ]]; then
            fallocate -l "${SWAP_SIZE_GB}G" /swapfile || dd if=/dev/zero of=/swapfile bs=1M count="$((SWAP_SIZE_GB * 1024))" status=progress
            chmod 600 /swapfile
            mkswap /swapfile
        fi
        swapon /swapfile
        grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
        sysctl -w vm.swappiness=10 >/dev/null
        echo 'vm.swappiness=10' > /etc/sysctl.d/99-dpowcoin-swap.conf
        log "Swap enabled: $(swapon --show --noheadings)"
    else
        log "Swap already active, skipping creation."
    fi
fi

log "3/7 Configuring UFW firewall (SSH=${SSH_PORT}/tcp, P2P=42003/tcp; RPC 42002 stays closed)..."
ufw default deny incoming
ufw default allow outgoing
ufw allow "${SSH_PORT}/tcp" comment 'SSH'
ufw allow 42003/tcp comment 'Dpowcoin P2P'
if [[ "${OPEN_ELECTRUMX_PORTS}" == "1" ]]; then
    ufw allow 50002/tcp comment 'ElectrumX SSL'
fi
ufw --force enable
ufw status verbose

log "4/7 Enabling fail2ban and unattended security upgrades..."
systemctl enable --now fail2ban
dpkg-reconfigure -f noninteractive unattended-upgrades || true

log "5/7 Creating system user 'dpowcoin' and directories..."
if ! id -u dpowcoin >/dev/null 2>&1; then
    useradd \
        --system \
        --user-group \
        --home-dir /var/lib/dpowcoin \
        --no-create-home \
        --shell /usr/sbin/nologin \
        dpowcoin
fi

install -d -o root -g dpowcoin -m 0750 /etc/dpowcoin
install -d -o dpowcoin -g dpowcoin -m 0710 /var/lib/dpowcoin

log "6/7 Configuring Tor control port and cookie auth for dpowcoin..."
TOR_GROUP="$(getent group | awk -F: '$1 == "debian-tor" || $1 == "_tor" || $1 == "tor" { print $1; exit }')"
if [[ -n "${TOR_GROUP}" ]]; then
    usermod -aG "${TOR_GROUP}" dpowcoin
    log "Added user 'dpowcoin' to group '${TOR_GROUP}'."
else
    warn "Could not detect Tor system group automatically; check /run/tor/control.authcookie group manually."
fi

install -d -m 0755 /etc/tor/torrc.d
install -m 0644 "${REPO_ROOT}/configs/torrc.dpowcoin.conf" /etc/tor/torrc.d/dpowcoin.conf
if ! grep -Eq '^\s*%include\s+/etc/tor/torrc\.d/\*\.conf' /etc/tor/torrc; then
    printf '\n%%include /etc/tor/torrc.d/*.conf\n' >> /etc/tor/torrc
fi

tor --verify-config >/dev/null
systemctl enable --now tor
systemctl restart tor

log "7/7 SSH hardening check..."
if [[ "${HARDEN_SSH}" == "1" ]]; then
    HAS_KEYS=0
    for f in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
        if [[ -s "$f" ]]; then
            HAS_KEYS=1
            break
        fi
    done
    if [[ "${HAS_KEYS}" -eq 1 ]]; then
        install -d -m 0755 /etc/ssh/sshd_config.d /run/sshd
        rm -f /etc/ssh/sshd_config.d/99-dpc-hardening.conf
        cat > /etc/ssh/sshd_config.d/01-dpc-hardening.conf <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
PubkeyAuthentication yes
EOF
        sshd -t
        systemctl reload ssh || systemctl reload sshd || true
        log "SSH password authentication disabled (key-only access enforced)."
    else
        warn "HARDEN_SSH=1 requested, but no non-empty authorized_keys file found. Skipping to avoid lockout!"
    fi
else
    log "SSH config untouched (re-run with HARDEN_SSH=1 after verifying SSH key login)."
fi

cat <<'EOF'

======================================================================
VPS bootstrap complete! Next steps:
  1. Install Dpowcoin Core binaries & systemd unit:
       sudo ./scripts/02-install-dpowcoin.sh 31.3
  2. Generate RPC auth credentials:
       ./scripts/gen-rpcauth.sh dpcnode
  3. Create /etc/dpowcoin/dpowcoin.conf from configs/dpowcoin.conf.template
     and /etc/dpowcoin/cli.conf (chmod 600, root:root) for admin CLI.
  4. Enable and start the node:
       sudo systemctl enable --now dpowcoind
  5. Check health:
       sudo ./scripts/healthcheck.sh
======================================================================
EOF
