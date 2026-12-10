# dpc-node-infra — Публичная 24/7 нода Dpowcoin Core + Tor + DNS-сид + ElectrumX

Подпроект для развёртывания отказоустойчивого публичного узла сети **Dpowcoin (DPC)** на Linux VPS.

## Зачем это нужно проекту

По состоянию на декабрь 2026 года у сети Dpowcoin критически узкая инфраструктура:
- На главном эксплорере `explorer.dpowcore.org` подключено около **15 пиров**.
- Из 11 DNS-сидов, зашитых в клиент, стабильно отдают IP-адреса только 2 (`seed.dpowcore.org` — 3 IP, `seed1.dpowcore.org` — 1 IP), а большинство узлов всё ещё работают на `31.2.0` вместо `31.3.0`.
- Сервера ElectrumX и бэкенд `web-wallet` завязаны на инфраструктуру одного мейнтейнера.

Даже **один стабильный VPS 24/7** с открытым портом `42003`, Tor-адресом, независимым DNS-сидом и ElectrumX ощутимо повышает живучесть и децентрализацию сети.

## Состав стека

| Сервис | Репозиторий | Назначение | Порты |
| --- | --- | --- | --- |
| **Dpowcoin Core v31.3** | `dpowcore-project/dpowcoin` | Полная валидирующая нода (`txindex=1`, `listen=1`, P2P v2) | `42003/tcp` (P2P, public), `42002/tcp` (RPC, localhost only) |
| **Tor Daemon** | `tor` | Приватный `.onion` P2P-вход и исходящие onion-соединения | `9050/tcp` (SOCKS, localhost), `9051/tcp` (control, localhost) |
| **generic-seeder** | `dpowcore-project/generic-seeder` | Краулер сети Dpowcoin + DNS-сид (встроенный DNS или Cloudflare API) | `53/udp,tcp` (или без открытого порта в режиме Cloudflare API) |
| **ElectrumX** | `dpowcore-project/electrumx` | Индексатор адресов для лёгких кошельков и `web-wallet` | `50001/tcp` (TCP), `50002/tcp` (SSL/TLS) |
| **dpc-dashboard** | `../dpc-dashboard` | Мониторинг состояния ноды и пиров | `8080/tcp` (через reverse proxy или SSH-туннель) |

## Рекомендуемые требования к VPS

- **CPU:** 2–4 vCPU (для первичной Argon2id-синхронизации заголовков и индексации ElectrumX).
- **RAM:** 4 ГБ (минимум 2 ГБ + 2 ГБ swap, если запускать только ноду без ElectrumX).
- **Диск:** 40 ГБ NVMe/SSD (блокчейн ~5–6 ГБ + `txindex` + база ElectrumX + запас на рост).
- **ОС:** Ubuntu 24.04 LTS или Debian 12.
- **Сеть:** выделенный статический IPv4 (желательно также IPv6), без ограничений на P2P-трафик.

## Структура репозитория

```text
dpc-node-infra/
├── README.md
├── ARCHITECTURE.md
├── RUNBOOK.md
├── configs/
│   ├── dpowcoin.conf.template                # Конфиг публичной ноды (dual-stack clearnet + Tor)
│   ├── torrc.dpowcoin.conf                   # Drop-in Tor (ControlPort + cookie auth)
│   ├── generic-seeder.settings.conf.template # Краулер + Cloudflare DNS API (исправлен explorer.dpowcore.org)
│   └── electrumx.conf.template               # ElectrumX (rocksdb, uvloop, SSL/WSS)
├── systemd/
│   ├── dpowcoind.service                     # Hardened Type=notify юнит для dpowcoind
│   ├── dpow-seeder.service                   # Краулер generic-seeder
│   ├── dpow-seeder-cf.service                # Загрузчик dnsseed.dump в Cloudflare
│   ├── dpow-seeder-cf.timer                  # Таймер обновления DNS каждые 30 минут
│   └── electrumx.service                     # Hardened юнит для ElectrumX
└── scripts/
    ├── 01-bootstrap-vps.sh                   # Базовая подготовка Ubuntu 24.04 / Debian 12 + UFW + swap + Tor
    ├── 02-install-dpowcoin.sh                # Установка и обновление dpowcoind (GPG + SHA256SUMS, x86_64/arm64)
    ├── 03-install-seeder.sh                  # Сборка generic-seeder, venv, юниты, ввод Cloudflare-токена
    ├── 04-install-electrumx.sh               # Установка ElectrumX (RocksDB, uvloop, SSL Let's Encrypt)
    ├── setup-swap.sh                         # Увеличение /swapfile до SWAP_SIZE_GB (по умолчанию 2 GB)
    ├── gen-rpcauth.sh                        # Генератор rpcauth (HMAC-SHA256) и cli.conf
    └── healthcheck.sh                        # Проверка синхронизации, пиров, Tor .onion и отставания от эксплорера
```

## Документация подпроекта

- [ARCHITECTURE.md](./ARCHITECTURE.md) — сетевая топология, порты, конфиги и правила безопасности.
- [RUNBOOK.md](./RUNBOOK.md) — пошаговый деплой с нуля, обновления версий (`31.3` → `32.x`), проверка здоровья и регистрация DNS-сида в комьюнити.

## Быстрый план внедрения

1. Сгенерировать SSH-ключ (`ed25519`) и арендовать VPS (2–4 vCPU, 4 GB RAM, 40 GB SSD, Ubuntu 24.04 LTS).
2. Скопировать репозиторий на VPS и запустить `sudo ./scripts/01-bootstrap-vps.sh` (UFW, fail2ban, swap 2 GB, Tor, юзер `dpowcoin`).
3. Установить `dpowcoind` v31.3 с проверкой GPG и SHA256: `sudo ./scripts/02-install-dpowcoin.sh 31.3`.
4. Сгенерировать RPC-учётку (`./scripts/gen-rpcauth.sh dpcnode`), заполнить `/etc/dpowcoin/dpowcoin.conf` и `/etc/dpowcoin/cli.conf`, запустить `dpowcoind` и проверить `sudo ./scripts/healthcheck.sh` (`connections_in > 0` и `.onion`).
5. *(Опционально, при наличии домена на Cloudflare)* Поднять `generic-seeder` в режиме Cloudflare API на `seed.<yourdomain>`.
6. *(После 100% синхронизации)* Развернуть `ElectrumX` с TLS-сертификатом Let's Encrypt и подключить `dpc-dashboard` для мониторинга.
