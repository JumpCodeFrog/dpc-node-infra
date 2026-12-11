# Архитектура `dpc-node-infra`

## Схема взаимодействия компонентов

```
                    Internet (IPv4 / IPv6 / Tor)
                                 │
          ┌──────────────────────┼──────────────────────┐
          │ :42003 (P2P v1/v2)   │ :50002 SSL / :50004 WSS  │ Cloudflare API (or :53/udp)
          ▼                      ▼                      ▼
┌───────────────────┐   ┌──────────────────┐   ┌────────────────────┐
│  dpowcoind v31.3  │◄──┤  ElectrumX 2.0   │   │   generic-seeder   │
│  (Full Node)      │   │ (RocksDB+uvloop) │   │   (Network Crawler)│
│  txindex=1        │   │  RPC :8000 (lo)  │   └────────────────────┘
│  RPC :42002 (lo)  │   └────────┬─────────┘
└────────┬──────────┘            │
         │ 127.0.0.1:42002       │ 127.0.0.1:8000
         ▼                       ▼
┌──────────────────────────────────────────┐
│  dpc-healthcheck.timer (every 15 min)    │ ──► Telegram Bot API (on state change)
│  scripts/healthcheck-alert.sh (0 RAM)    │
└──────────────────────────────────────────┘
```

## Принципы безопасности

1. **Никакого горячего кошелька на публичной ноде:** запускать с `disablewallet=1`. Публичный сервер служит только сети и индексаторам; средства хранятся отдельно.
2. **JSON-RPC строго на `127.0.0.1`:** `rpcbind=127.0.0.1`, `rpcallowip=127.0.0.1`, авторизация через `rpcauth` (HMAC-SHA256 вместо открытого `rpcpassword`).
3. **Минимальная поверхность атаки (UFW):**
   - `22/tcp` — SSH (только ключи, `PasswordAuthentication no`).
   - `42003/tcp` — публичный P2P Dpowcoin.
   - `50002/tcp` и `50004/tcp` — ElectrumX SSL и WSS (plaintext `50001` закрыт).
   - `53/udp` — только при использовании локального DNS-режима `generic-seeder` (в режиме Cloudflare API закрыт).
   - `80/tcp` — временно открывается certbot только при HTTP-01 продлении Let's Encrypt.
   - Порты `42002/tcp` (RPC ноды) и `8000/tcp` (RPC ElectrumX) **никогда** не открываются наружу.
4. **Непривилегированные системные пользователи и OOM-защита:** отдельные Linux-пользователи `dpowcoin`, `electrumx`, `seeder` с изоляцией `systemd` (`ProtectSystem=full`, `NoNewPrivileges=true`) и лимитами `MemoryHigh`/`MemoryMax` + `OOMScoreAdjust=-500` на `dpowcoind.service`.

## Целевой `dpowcoin.conf` для публичной VPS-ноды

```ini
# Сеть и P2P
server=1
listen=1
port=42003
maxconnections=125
disablewallet=1

# Индексы (обязательно для ElectrumX и расширенных RPC)
txindex=1
coinstatsindex=1

# Производительность (под VPS с 4 GB RAM)
dbcache=1024
maxmempool=300
headerpowcachesize=128

# Локальный JSON-RPC (генерация rpcauth: share/rpcauth/rpcauth.py)
rpcbind=127.0.0.1
rpcallowip=127.0.0.1
rpcport=42002
rpcauth=dpcnode:<salt>$<hmac_hash>

# Tor dual-stack (clearnet IPv4/IPv6 + .onion hidden service)
# Важно: используется именно onion=, а не proxy=, чтобы clearnet-соединения
# оставались открытыми, а Tor использовался для .onion-пиров и скрытого сервиса.
onion=127.0.0.1:9050
listenonion=1
torcontrol=127.0.0.1:9051
```

Готовые шаблоны лежат в `configs/dpowcoin.conf.template`, `configs/torrc.dpowcoin.conf` и `systemd/dpowcoind.service` (юнит `Type=notify` с изоляцией `systemd`, `TimeoutStopSec=600` и правами `dpowcoin` в группе `debian-tor` для cookie-авторизации Tor).

> **Примечание по RPC и `dpowcoin-cli`:** когда в `dpowcoin.conf` задан `rpcauth=`, `dpowcoind` не создаёт `.cookie`-файл. Поэтому для локального администрирования через `dpowcoin-cli` и `scripts/healthcheck.sh` используется отдельный файл `/etc/dpowcoin/cli.conf` (`chmod 600`, `root:root`) с `rpcuser`, `rpcpassword` и `rpcport=42002`.

## Параметры `generic-seeder`

- Репозиторий: `https://github.com/dpowcore-project/generic-seeder`
- Шаблон в этом репо: `configs/generic-seeder.settings.conf.template` (исправлен URL эксплорера с устаревшего `explorer.dpowcoin.org` на `https://explorer.dpowcore.org/api/getblockcount`), юниты: `systemd/dpow-seeder.service` + `systemd/dpow-seeder-cf.{service,timer}`.
- Рекомендуемый режим: **Cloudflare API mode** — краулер периодически проверяет доступные ноды Dpowcoin на порту `42003` и сам обновляет A/AAAA-записи поддомена `seed.<your-domain>` через Cloudflare API. Это избавляет от необходимости администрировать открытый DNS-сервер на порту 53 и защищает от DNS amplification DDoS.

## Параметры `ElectrumX`

- Репозиторий: `https://github.com/dpowcore-project/electrumx`
- Официальная инструкция настройки: `HowToSetup.rst` в корне репозитория.
- Шаблон в этом репо: `configs/electrumx.conf.template` и `systemd/electrumx.service`.
- Ключевые переменные среды:
  - `COIN=Dpowcoin`, `NET=mainnet`, `DB_ENGINE=rocksdb`, `EVENT_LOOP_POLICY=uvloop`
  - `DAEMON_URL=http://electrumx:<rpcpass>@127.0.0.1:42002/` (отдельная запись `rpcauth` в `dpowcoin.conf`)
  - `SERVICES=ssl://:50002,wss://:50004,rpc://127.0.0.1:8000` (полностью совместимо с `dpowcore-project/webwallet-api-server` через `ELECTRUM_HOST=<domain>`, `ELECTRUM_PORT=50002`, `ELECTRUM_VERIFY_SSL=true`; RPC строго на `127.0.0.1`)
  - `SSL_CERTFILE=/etc/electrumx/ssl/fullchain.pem` / `SSL_KEYFILE=/etc/electrumx/ssl/privkey.pem` — копируются из Let's Encrypt через certbot deploy-hook с правами `0640` (`root:electrumx`).
  - `BANNER_FILE=/etc/electrumx/banner.txt` — опциональный баннер приветствия (`configs/electrumx.banner.txt`).
