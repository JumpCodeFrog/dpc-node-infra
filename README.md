# dpc-node-infra

[Русская версия](./README.ru.md)

Production-tested scripts, hardened `systemd` units, configuration templates, and operations runbook for deploying a public 24/7 **Dpowcoin Core (DPC)** infrastructure stack on a Linux VPS:

- **Dpowcoin Core `v31.3+`** full validating node (`txindex=1`, `coinstatsindex=1`, `disablewallet=1`, BIP324 P2P v2, GPG + SHA256 verified)
- **Tor v3** dual-stack `.onion` hidden service (keeps clearnet IPv4/IPv6 P2P active)
- **ElectrumX 2.0** (`RocksDB` + `uvloop`) with Let's Encrypt TLS (`50002` SSL / `50004` WSS) and automatic renewal hook
- **generic-seeder** network crawler (supports both Cloudflare DNS API mode and local UDP/53 DNS mode)
- **Full-stack monitoring & alerts**: zero-RAM-overhead `systemd` timer running `healthcheck.sh` across `dpowcoind`, `tor`, `electrumx`, TLS expiry, and `generic-seeder`, with state-tracked Telegram alerts and identity key backups

## Stack & Ports

| Service | Upstream Repo | Purpose | Ports |
| --- | --- | --- | --- |
| **Dpowcoin Core v31.3+** | `dpowcore-project/dpowcoin` | Full validating node (`txindex=1`, `listen=1`, `disablewallet=1`) | `42003/tcp` (P2P public), `42002/tcp` (RPC localhost only) |
| **Tor Daemon** | `tor` | `.onion` v3 P2P hidden service & onion peers | `9050/tcp` (SOCKS localhost), `9051/tcp` (control localhost) |
| **ElectrumX 2.0** | `dpowcore-project/electrumx` | Address indexer for light wallets & `webwallet-api-server` | `50002/tcp` (SSL), `50004/tcp` (WSS), `8000/tcp` (RPC localhost only) |
| **generic-seeder** | `dpowcore-project/generic-seeder` | P2P crawler & DNS seed (Cloudflare API or local UDP/53) | None in Cloudflare mode, or `53/udp` in local DNS mode |
| **Healthcheck Timer** | `scripts/healthcheck-alert.sh` | 15-min full-stack probe + Telegram alert on state change | Outbound HTTPS only |

> **Compatibility with `webwallet-api-server`:** `dpowcore-project/webwallet-api-server` connects to ElectrumX over standard JSON-RPC over TLS (`ELECTRUM_HOST=<domain>`, `ELECTRUM_PORT=50002`, `ELECTRUM_VERIFY_SSL=true`).

## Recommended VPS Specs

- **CPU:** 2–4 vCPU (Argon2id header presync + ElectrumX indexing)
- **RAM:** 4 GB + 2 GB swap (all services ship with `systemd` `MemoryHigh`/`MemoryMax` and `OOMScoreAdjust` guardrails)
- **Disk:** 20–40 GB SSD/NVMe (mainnet chain is currently ~120 MiB + `txindex` + ElectrumX RocksDB + growth headroom)
- **OS:** Ubuntu 24.04 LTS or Debian 12
- **Network:** static IPv4 (IPv6 optional), unrestricted P2P port `42003/tcp`

## Repository Layout

```text
dpc-node-infra/
├── README.md                                 # Overview (EN)
├── README.ru.md                              # Overview (RU)
├── ARCHITECTURE.md                           # Topology, security model, ports, config reference
├── RUNBOOK.md                                # Step-by-step zero-to-production deployment & upgrade guide
├── LICENSE                                   # MIT
├── configs/
│   ├── dpowcoin.conf.template                # Public node config (dual-stack clearnet + Tor, rpcauth)
│   ├── torrc.dpowcoin.conf                   # Tor ControlPort + cookie auth drop-in
│   ├── generic-seeder.settings.conf.template # Crawler + Cloudflare API config (explorer.dpowcore.org)
│   ├── electrumx.conf.template               # ElectrumX (RocksDB, uvloop, SSL 50002 / WSS 50004)
│   ├── electrumx.banner.txt                  # Optional client greeting banner
│   └── healthcheck-alert.env.template        # Optional Telegram alert settings
├── systemd/
│   ├── dpowcoind.service                     # Hardened Type=notify unit with OOM protection
│   ├── electrumx.service                     # Hardened unit with MemoryHigh/MemoryMax limits
│   ├── dpow-seeder.service                   # generic-seeder crawler unit
│   ├── dpow-seeder-cf.service                # Cloudflare dnsseed.dump uploader
│   ├── dpow-seeder-cf.timer                  # 30-minute Cloudflare DNS sync timer
│   ├── dpc-healthcheck.service               # Oneshot full-stack healthcheck + Telegram alert
│   └── dpc-healthcheck.timer                 # 15-minute monitoring timer
└── scripts/
    ├── 01-bootstrap-vps.sh                   # Ubuntu 24.04 / Debian 12 hardening, UFW, fail2ban, swap, Tor
    ├── 02-install-dpowcoin.sh                # GPG + SHA256 verified dpowcoind install & upgrade (x86_64/arm64)
    ├── 03-install-seeder.sh                  # generic-seeder build, Cloudflare API or local UDP/53 setup
    ├── 04-install-electrumx.sh               # ElectrumX + RocksDB + Let's Encrypt TLS deploy hook
    ├── setup-swap.sh                         # Create/resize /swapfile (default 2 GB)
    ├── gen-rpcauth.sh                        # HMAC-SHA256 rpcauth + /etc/dpowcoin/cli.conf generator
    ├── healthcheck.sh                        # Full-stack check (dpowcoind, Tor, ElectrumX, TLS expiry, seeder, disk)
    ├── healthcheck-alert.sh                  # State-tracked Telegram alerting wrapper around healthcheck.sh
    └── backup-node-keys.sh                   # Encrypted/tar backup of .onion private key & configs only
```

## Quick Start

1. Provision an Ubuntu 24.04 LTS / Debian 12 VPS with an `ed25519` SSH key.
2. Clone the repository to `/opt/dpc-node-infra` and bootstrap the host:
   ```bash
   chmod +x scripts/*.sh
   sudo ./scripts/01-bootstrap-vps.sh
   ```
3. Install `dpowcoind` v31.3 with strict GPG (`23B3D882F805A5D1F0A12A2535A7538B1C816E49`) + `SHA256SUMS` verification:
   ```bash
   sudo ./scripts/02-install-dpowcoin.sh 31.3
   ```
4. Generate `rpcauth` credentials (`./scripts/gen-rpcauth.sh dpcnode`), populate `/etc/dpowcoin/dpowcoin.conf` and `/etc/dpowcoin/cli.conf`, start `dpowcoind`, and verify with `sudo ./scripts/healthcheck.sh`.
5. Deploy `generic-seeder` (`sudo ./scripts/03-install-seeder.sh`) and, after 100% sync (`IBD=false`, `txindex.synced=true`), deploy ElectrumX (`sudo ELECTRUM_DOMAIN=<domain> ./scripts/04-install-electrumx.sh`).
6. Enable periodic healthcheck alerts (`dpc-healthcheck.timer`) and take an offline backup of your `.onion` key & configs (`sudo ./scripts/backup-node-keys.sh`).

See [ARCHITECTURE.md](./ARCHITECTURE.md) and [RUNBOOK.md](./RUNBOOK.md) for complete instructions.
