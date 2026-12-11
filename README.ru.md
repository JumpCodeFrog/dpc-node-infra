# dpc-node-infra — Публичная 24/7 нода Dpowcoin Core + Tor + DNS-сид + ElectrumX

[English version](./README.md)

Проверенные в продакшне скрипты установки, hardened `systemd`-юниты, шаблоны конфигов и эксплуатационный runbook для развёртывания отказоустойчивого публичного узла сети **Dpowcoin (DPC)** на Linux VPS.

## Зачем это нужно проекту

По состоянию на декабрь 2026 года у сети Dpowcoin узкая публичная инфраструктура:
- На эксплорере `explorer.dpowcore.org` подключено около **15 пиров**.
- Из 11 DNS-сидов, зашитых в клиент, стабильно отдают IP-адреса только 2 (`seed.dpowcore.org`, `seed1.dpowcore.org`), а часть сети всё ещё работает на `31.2.0` вместо `31.3.0`.
- Сервера ElectrumX и бэкенд `web-wallet` завязаны на инфраструктуру одного мейнтейнера.

Даже **один стабильный VPS 24/7** с открытым портом `42003`, Tor v3 `.onion`-адресом, независимым DNS-сидом и ElectrumX (SSL + WSS) ощутимо повышает живучесть и децентрализацию сети.

## Состав стека и порты

| Сервис | Репозиторий | Назначение | Порты |
| --- | --- | --- | --- |
| **Dpowcoin Core v31.3+** | `dpowcore-project/dpowcoin` | Полная валидирующая нода (`txindex=1`, `coinstatsindex=1`, `disablewallet=1`, P2P v2) | `42003/tcp` (P2P public), `42002/tcp` (RPC localhost only) |
| **Tor Daemon** | `tor` | Приватный `.onion` v3 P2P-вход и исходящие onion-соединения | `9050/tcp` (SOCKS localhost), `9051/tcp` (control localhost) |
| **ElectrumX 2.0** | `dpowcore-project/electrumx` | Индексатор адресов (RocksDB + uvloop) для лёгких кошельков и `webwallet-api-server` | `50002/tcp` (SSL), `50004/tcp` (WSS), `8000/tcp` (RPC localhost only) |
| **generic-seeder** | `dpowcore-project/generic-seeder` | Краулер сети и DNS-сид (Cloudflare API или локальный UDP/53) | Без порта в режиме Cloudflare API, либо `53/udp` в локальном DNS-режиме |
| **Healthcheck Timer** | `scripts/healthcheck-alert.sh` | Проверка всего стека раз в 15 минут + Telegram-алерты при смене статуса | Только исходящий HTTPS |

> **Совместимость с `webwallet-api-server`:** официальный `dpowcore-project/webwallet-api-server` подключается к ElectrumX по JSON-RPC over TLS (`ELECTRUM_HOST=<domain>`, `ELECTRUM_PORT=50002`, `ELECTRUM_VERIFY_SSL=true`).

## Рекомендуемые требования к VPS

- **CPU:** 2–4 vCPU (для первичной Argon2id-синхронизации заголовков и индексации ElectrumX).
- **RAM:** 4 ГБ + 2 ГБ swap (в `systemd`-юнитах настроены `MemoryHigh`/`MemoryMax` и `OOMScoreAdjust`, чтобы защитить `dpowcoind`).
- **Диск:** 20–40 ГБ NVMe/SSD (актуальный блокчейн ~120 МБ + `txindex` + RocksDB ElectrumX + запас на рост).
- **ОС:** Ubuntu 24.04 LTS или Debian 12.
- **Сеть:** выделенный статический IPv4 (желательно также IPv6), без ограничений на порт `42003/tcp`.

## Структура репозитория

```text
dpc-node-infra/
├── README.md                                 # Обзор (EN)
├── README.ru.md                              # Обзор (RU)
├── ARCHITECTURE.md                           # Сетевая топология, порты, модель безопасности
├── RUNBOOK.md                                # Пошаговый деплой с нуля, обновления и мониторинг
├── LICENSE                                   # MIT
├── configs/
│   ├── dpowcoin.conf.template                # Конфиг публичной ноды (dual-stack clearnet + Tor)
│   ├── torrc.dpowcoin.conf                   # Drop-in Tor (ControlPort + cookie auth)
│   ├── generic-seeder.settings.conf.template # Краулер + Cloudflare DNS API (explorer.dpowcore.org)
│   ├── electrumx.conf.template               # ElectrumX (RocksDB, uvloop, SSL 50002 / WSS 50004)
│   ├── electrumx.banner.txt                  # Опциональный баннер сервера для Electrum-клиентов
│   └── healthcheck-alert.env.template        # Шаблон настроек Telegram-алертов
├── systemd/
│   ├── dpowcoind.service                     # Hardened Type=notify юнит с OOM-защитой
│   ├── electrumx.service                     # Hardened юнит с лимитами памяти
│   ├── dpow-seeder.service                   # Краулер generic-seeder
│   ├── dpow-seeder-cf.service                # Загрузчик dnsseed.dump в Cloudflare
│   ├── dpow-seeder-cf.timer                  # Таймер обновления DNS каждые 30 минут
│   ├── dpc-healthcheck.service               # Oneshot-проверка всего стека + Telegram-алерт
│   └── dpc-healthcheck.timer                 # Таймер мониторинга каждые 15 минут
└── scripts/
    ├── 01-bootstrap-vps.sh                   # Базовая подготовка Ubuntu 24.04 / Debian 12 + UFW + swap + Tor
    ├── 02-install-dpowcoin.sh                # Установка и обновление dpowcoind (GPG + SHA256SUMS, x86_64/arm64)
    ├── 03-install-seeder.sh                  # Сборка generic-seeder, venv, юниты, Cloudflare или UDP/53
    ├── 04-install-electrumx.sh               # Установка ElectrumX (RocksDB, uvloop, Let's Encrypt TLS)
    ├── setup-swap.sh                         # Создание/увеличение /swapfile (по умолчанию 2 GB)
    ├── gen-rpcauth.sh                        # Генератор rpcauth (HMAC-SHA256) и cli.conf
    ├── healthcheck.sh                        # Проверка dpowcoind, Tor, ElectrumX, срока TLS, seeder и диска
    ├── healthcheck-alert.sh                  # Обёртка с Telegram-алертами при смене статуса и восстановлении
    └── backup-node-keys.sh                   # Бэкап onion_v3_private_key и конфигов (без блокчейна)
```

## Документация подпроекта

- [ARCHITECTURE.md](./ARCHITECTURE.md) — сетевая топология, порты, конфиги и правила безопасности.
- [RUNBOOK.md](./RUNBOOK.md) — пошаговый деплой с нуля, обновления (`31.3` → `32.x`), настройка алертов, бэкапа ключей и регистрация сервисов в комьюнити.

## Быстрый план внедрения

1. Сгенерировать SSH-ключ (`ed25519`) и арендовать VPS (2–4 vCPU, 4 GB RAM, 20–40 GB SSD, Ubuntu 24.04 LTS).
2. Разместить репозиторий в `/opt/dpc-node-infra` и выполнить `sudo ./scripts/01-bootstrap-vps.sh` (UFW, fail2ban, swap 2 GB, Tor, юзер `dpowcoin`).
3. Установить `dpowcoind` v31.3 с проверкой GPG и SHA256: `sudo ./scripts/02-install-dpowcoin.sh 31.3`.
4. Сгенерировать RPC-учётку (`./scripts/gen-rpcauth.sh dpcnode`), заполнить `/etc/dpowcoin/dpowcoin.conf` и `/etc/dpowcoin/cli.conf`, запустить `dpowcoind` и проверить `sudo ./scripts/healthcheck.sh`.
5. Поднять `generic-seeder` (`sudo ./scripts/03-install-seeder.sh`) и после 100% синхронизации развернуть `ElectrumX` (`sudo ELECTRUM_DOMAIN=<domain> ./scripts/04-install-electrumx.sh`).
6. Включить `dpc-healthcheck.timer` с Telegram-алертами и сохранить офлайн-бэкап ключей ноды (`sudo ./scripts/backup-node-keys.sh`).
