#!/usr/bin/env bash
# gen-rpcauth.sh — Generate a salted HMAC-SHA256 rpcauth line for dpowcoin.conf
# Compatible with Bitcoin Core / Dpowcoin Core share/rpcauth/rpcauth.py.
#
# Usage:
#   ./scripts/gen-rpcauth.sh [USERNAME]

set -euo pipefail

RPC_USER="${1:-dpcnode}"

if [[ ! "${RPC_USER}" =~ ^[a-zA-Z0-9._-]+$ ]]; then
    echo "Error: username must match ^[a-zA-Z0-9._-]+$" >&2
    exit 1
fi

command -v python3 >/dev/null 2>&1 || {
    echo "Error: python3 is required." >&2
    exit 1
}

python3 - "${RPC_USER}" <<'PY'
import hmac
import secrets
import sys

username = sys.argv[1]
salt = secrets.token_hex(16)
password = secrets.token_urlsafe(32)
digest = hmac.new(salt.encode("utf-8"), password.encode("utf-8"), "SHA256").hexdigest()

print("# Paste this line into /etc/dpowcoin/dpowcoin.conf:")
print(f"rpcauth={username}:{salt}${digest}")
print()
print("# Save these client credentials into /etc/dpowcoin/cli.conf (chmod 600, root:root)")
print("# or your ElectrumX DAEMON_URL (NEVER commit them to git):")
print(f"rpcuser={username}")
print(f"rpcpassword={password}")
print("rpcport=42002")
PY
