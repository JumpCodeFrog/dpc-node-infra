#!/usr/bin/env bash
# 02-install-dpowcoin.sh — Download, cryptographically verify (GPG + SHA256), and install/upgrade Dpowcoin Core.
# Works for both initial install (v31.3) and future upgrades (e.g. v32.x).
#
# Usage:
#   sudo ./scripts/02-install-dpowcoin.sh [VERSION]
# Examples:
#   sudo ./scripts/02-install-dpowcoin.sh 31.3
#   sudo ./scripts/02-install-dpowcoin.sh v32.0

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

RAW_VER="${1:-${DPOWCOIN_VERSION:-31.3}}"
VER="${RAW_VER#v}"

# Official Dpowcoin Core release signing key fingerprint (https://dpowcore.org/en/wallets/full-node/)
GPG_FPR="23B3D882F805A5D1F0A12A2535A7538B1C816E49"

log() { printf '\n[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"; }
die() { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }

[[ "${EUID}" -eq 0 ]] || die "Run as root (e.g. sudo $0 ${VER})."

for bin in curl gpg sha256sum tar install; do
    command -v "${bin}" >/dev/null 2>&1 || die "Required tool not found: ${bin}"
done

ARCH_RAW="$(uname -m)"
case "${ARCH_RAW}" in
    x86_64|amd64)  ARCH_TRIPLE="x86_64-linux-gnu" ;;
    aarch64|arm64) ARCH_TRIPLE="aarch64-linux-gnu" ;;
    *)             die "Unsupported architecture: ${ARCH_RAW}" ;;
esac

TAR="dpowcoin-${VER}-${ARCH_TRIPLE}.tar.gz"
BASE_URL="https://github.com/dpowcore-project/dpowcoin/releases/download/v${VER}"

WORKDIR="$(mktemp -d -t dpowcoin-install.XXXXXX)"
trap 'rm -rf "${WORKDIR}"' EXIT
cd "${WORKDIR}"

export GNUPGHOME="${WORKDIR}/gnupg"
mkdir -p "${GNUPGHOME}"
chmod 700 "${GNUPGHOME}"

log "1/6 Downloading Dpowcoin Core v${VER} (${ARCH_TRIPLE}) and checksums..."
curl -fSLO --retry 3 --retry-delay 2 "${BASE_URL}/${TAR}"
curl -fSLO --retry 3 --retry-delay 2 "${BASE_URL}/SHA256SUMS"
curl -fSLO --retry 3 --retry-delay 2 "${BASE_URL}/SHA256SUMS.asc"

log "2/6 Importing pinned maintainer GPG key (${GPG_FPR}) into isolated keyring..."
KEY_IMPORTED=0
for ks in "keys.openpgp.org" "keyserver.ubuntu.com" "pgp.mit.edu"; do
    if gpg --batch --keyserver "hkps://${ks}" --recv-keys "${GPG_FPR}" >/dev/null 2>&1; then
        KEY_IMPORTED=1
        log "Imported key from ${ks}."
        break
    fi
done
[[ "${KEY_IMPORTED}" -eq 1 ]] || die "Failed to fetch GPG key ${GPG_FPR} from keyservers."

log "3/6 Verifying GPG signature on SHA256SUMS..."
GPG_STATUS="$(gpg --batch --status-fd=1 --verify SHA256SUMS.asc SHA256SUMS 2>&1)" || {
    printf '%s\n' "${GPG_STATUS}" >&2
    die "GPG signature verification FAILED!"
}
if ! grep -Eq "^\[GNUPG:\] VALIDSIG (${GPG_FPR}([[:space:]]|$)|.*[[:space:]]${GPG_FPR}([[:space:]]|$))" <<< "${GPG_STATUS}"; then
    printf '%s\n' "${GPG_STATUS}" >&2
    die "Signature did not match pinned primary fingerprint ${GPG_FPR}!"
fi
log "GPG signature OK (primary fingerprint ${GPG_FPR})."

log "4/6 Verifying SHA256 checksum for ${TAR}..."
grep -E "[[:space:]]${TAR}$" SHA256SUMS > "${WORKDIR}/expected.sha256" \
    || die "${TAR} not found in SHA256SUMS!"
sha256sum -c "${WORKDIR}/expected.sha256"

log "5/6 Extracting archive..."
tar -xzf "${TAR}"
BIN_DIR="$(dirname "$(find "${WORKDIR}" -maxdepth 3 -type f -path '*/bin/dpowcoind' | head -n 1)")"
[[ -x "${BIN_DIR}/dpowcoind" && -x "${BIN_DIR}/dpowcoin-cli" ]] \
    || die "Could not locate dpowcoind / dpowcoin-cli inside extracted archive."

WAS_ACTIVE=0
if systemctl is-active --quiet dpowcoind 2>/dev/null; then
    WAS_ACTIVE=1
    log "Stopping running dpowcoind service cleanly before upgrading binaries..."
    systemctl stop dpowcoind
fi

log "6/6 Installing binaries to /usr/local/bin and systemd unit..."
install -m 0755 "${BIN_DIR}/dpowcoind" /usr/local/bin/dpowcoind
install -m 0755 "${BIN_DIR}/dpowcoin-cli" /usr/local/bin/dpowcoin-cli
for extra in dpowcoin-tx dpowcoin-util; do
    if [[ -x "${BIN_DIR}/${extra}" ]]; then
        install -m 0755 "${BIN_DIR}/${extra}" "/usr/local/bin/${extra}"
    fi
done

if [[ -f "${REPO_ROOT}/systemd/dpowcoind.service" ]]; then
    install -m 0644 "${REPO_ROOT}/systemd/dpowcoind.service" /etc/systemd/system/dpowcoind.service
    systemctl daemon-reload
fi

INSTALLED_VER="$(/usr/local/bin/dpowcoind --version | head -n 1)"
log "Installed: ${INSTALLED_VER}"

if [[ "${WAS_ACTIVE}" -eq 1 ]]; then
    log "Restarting dpowcoind service..."
    systemctl start dpowcoind
    systemctl --no-pager -l status dpowcoind | head -n 20
else
    log "dpowcoind was not running. Ensure /etc/dpowcoin/dpowcoin.conf is configured, then run:"
    echo "  sudo systemctl enable --now dpowcoind"
fi
