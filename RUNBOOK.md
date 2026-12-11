# Runbook: деплой и эксплуатация `dpc-node-infra`

Пошаговое руководство по развёртыванию с нуля на **Ubuntu 24.04 LTS** или **Debian 12**.

## 0. Подготовка локально (до аренды VPS)

Сгенерируй отдельный SSH-ключ `ed25519` (на Windows — в PowerShell):

```powershell
ssh-keygen -t ed25519 -C "dpc-node-vps" -f "$HOME\.ssh\id_ed25519_dpc"
Get-Content "$HOME\.ssh\id_ed25519_dpc.pub"
```

Публичный ключ (`*.pub`) вставь в панель хостера при создании VPS. Для Этапа 1 (публичная нода + Tor) свой домен **не обязателен** — достаточно статического IPv4 (и желательно IPv6).

## 1. Доставка репозитория и базовая настройка VPS

Подключись к серверу по SSH и скопируй файлы `dpc-node-infra` (через `git clone` или `scp`):

```bash
chmod +x scripts/*.sh
sudo ./scripts/01-bootstrap-vps.sh
```

Скрипт идемпотентно выполнит:
- обновление пакетов и установку `ufw`, `fail2ban`, `curl`, `gnupg`, `tor`, `jq`, `python3`, `unattended-upgrades`;
- создание swap 2 ГБ (если swap отсутствует) с `vm.swappiness=10`;
- настройку UFW: открыты только SSH (`22/tcp`) и P2P (`42003/tcp`); RPC (`42002/tcp`) закрыт;
- создание системного пользователя `dpowcoin` и добавление его в группу `debian-tor`;
- установку `/etc/tor/torrc.d/dpowcoin.conf` (`ControlPort 9051`, cookie auth) и перезапуск `tor`.

После проверки входа по SSH-ключу в новой сессии закрой парольный вход:

```bash
sudo HARDEN_SSH=1 ./scripts/01-bootstrap-vps.sh
```

## 2. Установка Dpowcoin Core v31.3 (с проверкой GPG и SHA256)

```bash
sudo ./scripts/02-install-dpowcoin.sh 31.3
```

Скрипт сам определяет архитектуру (`x86_64` / `aarch64`), скачивает релиз, проверяет GPG-подпись в изолированном keyring строго по отпечатку `23B3D882F805A5D1F0A12A2535A7538B1C816E49`, сверяет `SHA256SUMS`, ставит бинарники в `/usr/local/bin/` и устанавливает hardened `systemd`-юнит `systemd/dpowcoind.service` (`Type=notify`, `TimeoutStopSec=600`).

## 3. Конфигурация `dpowcoin.conf` и запуск ноды

1. Сгенерируй пару `rpcauth` (хэш для ноды + пароль для локального CLI):

```bash
./scripts/gen-rpcauth.sh dpcnode
```

2. Создай конфиг ноды из шаблона и вставь туда строку `rpcauth=...`:

```bash
sudo install -o root -g dpowcoin -m 0640 configs/dpowcoin.conf.template /etc/dpowcoin/dpowcoin.conf
sudo nano /etc/dpowcoin/dpowcoin.conf
```

3. Создай локальный клиентский конфиг для `dpowcoin-cli` и `healthcheck.sh` (`rpcauth` отключает генерацию `.cookie`, поэтому для админских команд нужен отдельный файл с правами `600`):

```bash
sudo install -o root -g root -m 0600 /dev/null /etc/dpowcoin/cli.conf
sudo nano /etc/dpowcoin/cli.conf
# Вставь rpcuser=..., rpcpassword=..., rpcport=42002 из вывода gen-rpcauth.sh
```

4. Включи и запусти `dpowcoind`:

```bash
sudo systemctl enable --now dpowcoind
journalctl -u dpowcoind -f
```

## 4. Проверки после запуска

```bash
sudo ./scripts/healthcheck.sh
```

Целевые показатели после синхронизации (10–20 минут после старта):
- `IBD=false`, `delta=0` относительно `explorer.dpowcore.org`;
- `connections_in > 0` (входящие P2P на `42003/tcp` принимаются);
- в `Tor Onion` появился твой `.onion:42003` адрес.

Ручные команды:

```bash
sudo dpowcoin-cli -conf=/etc/dpowcoin/cli.conf getblockchaininfo
sudo dpowcoin-cli -conf=/etc/dpowcoin/cli.conf -netinfo 4
```

## 5. Этап 2: `generic-seeder` (Cloudflare API mode)

Требует свой домен, перенесённый на бесплатный тариф Cloudflare, и API-токен с правами **только** `Zone → DNS → Edit` на нужную зону.

Краулер не зависит от Cloudflare и от синхронизации ноды, поэтому его можно поставить сразу:

```bash
sudo ./scripts/03-install-seeder.sh
```

Скрипт ставит зависимости, создаёт пользователя `seeder`, клонирует и собирает `dnsseed` в `/opt/generic-seeder`, создаёт venv с библиотекой `cloudflare`, рендерит `settings.conf` (в `seed_1` подставляется публичный IP ноды) и запускает `dpow-seeder.service`.

Когда домен активен в Cloudflare, подключи токен (ввод скрытый, токен проверяется через API и не попадает в историю shell):

```bash
sudo CF_DOMAIN=dpcnode.cv ./scripts/03-install-seeder.sh --configure-cloudflare
```

После этого включается `dpow-seeder-cf.timer` (выгрузка каждые 30 минут).

Если используешь не Cloudflare, а обычного DNS-провайдера с поддержкой `NS`-записи (например FreeDNS): создай A-запись `dpcnode.example.com → <IP_VPS>` и `NS`-запись `dpcseed.example.com → dpcnode.example.com`, затем включи встроенный UDP/53-сервер:

```bash
sudo SEED_HOST=dpcseed.example.com SEED_NS=dpcnode.example.com ./scripts/03-install-seeder.sh --configure-local-dns
```

*(Сервер биндится строго на публичный IPv4 `::ffff:<IP_VPS>:53` под пользователем `seeder` с `CAP_NET_BIND_SERVICE` и не конфликтует с `systemd-resolved` на `127.0.0.53:53`.)*

<details>
<summary>Ручная установка (то же самое, что делает скрипт)</summary>

```bash
sudo apt-get install -y build-essential libboost-all-dev libssl-dev libcurl4-openssl-dev libconfig++-dev python3-venv git
sudo useradd --system --user-group --home-dir /opt/generic-seeder --shell /usr/sbin/nologin seeder || true
sudo git clone https://github.com/dpowcore-project/generic-seeder.git /opt/generic-seeder
sudo chown -R seeder:seeder /opt/generic-seeder

# Конфиг из шаблона (замени YOUR_DOMAIN_HERE и Cloudflare API token)
sudo install -o root -g seeder -m 0640 configs/generic-seeder.settings.conf.template /opt/generic-seeder/settings.conf
sudo nano /opt/generic-seeder/settings.conf

# Сборка dnsseed и установка python-зависимости cloudflare в venv
sudo -u seeder make -C /opt/generic-seeder
sudo -u seeder python3 -m venv /opt/generic-seeder/cf-venv
sudo -u seeder /opt/generic-seeder/cf-venv/bin/pip install cloudflare

# Включение systemd-сервиса краулера и таймера выгрузки каждые 30 мин
sudo install -m 0644 systemd/dpow-seeder.service /etc/systemd/system/
sudo install -m 0644 systemd/dpow-seeder-cf.service /etc/systemd/system/
sudo install -m 0644 systemd/dpow-seeder-cf.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now dpow-seeder.service dpow-seeder-cf.timer
```

</details>

Проверка: спустя 3–5 минут выполни `sudo systemctl start dpow-seeder-cf.service`, проверь `journalctl -u dpow-seeder-cf.service` и `nslookup seed.<your-domain>`.

## 6. Этап 3: `ElectrumX` (после 100% синхронизации `dpowcoind`)

После того как `dpowcoind` полностью синхронизировался (`IBD=false`, `txindex.synced=true`), а домен или поддомен указывает A-записью на IP сервера:

```bash
sudo ELECTRUM_DOMAIN=electrum.example.com ./scripts/04-install-electrumx.sh
```

Скрипт:
1. Проверит готовность `dpowcoind` и `txindex`.
2. Поставит системные зависимости (`librocksdb-dev`, `certbot` и др.), соберёт `dpowcore-project/electrumx` в `/opt/electrumx/venv`.
3. Создаст отдельную RPC-учётку `electrumx` в `/etc/dpowcoin/dpowcoin.conf` и конфиг `/etc/electrumx.conf` (`CACHE_MB=400`, `DB_ENGINE=rocksdb`).
4. Выпустит TLS-сертификат Let's Encrypt (по умолчанию `TLS_MODE=standalone` через порт `80/tcp`, с авто-хуком копирования в `/etc/electrumx/ssl/`; для Cloudflare DNS-01 передай `TLS_MODE=cloudflare` при наличии `/etc/letsencrypt/cloudflare.ini`).
5. Откроет порты `50002/tcp` (SSL) и `50004/tcp` (WSS) в UFW, установит `systemd/electrumx.service` и запустит индексацию.

Проверка после запуска:

```bash
sudo journalctl -u electrumx -f
sudo /opt/electrumx/venv/bin/electrumx_rpc -p 8000 getinfo
openssl s_client -connect electrum.example.com:50002 -servername electrum.example.com </dev/null
```

## 7. Мониторинг (Telegram-алерты) и бэкап ключей ноды

### Автоматические проверки раз в 15 минут (`dpc-healthcheck.timer`)

`scripts/healthcheck.sh` проверяет весь стек целиком (`dpowcoind`, `tor`, `electrumx`, отставание высоты, срок действия TLS-сертификата за 14 дней, `generic-seeder` и заполнение диска), а `scripts/healthcheck-alert.sh` отправляет уведомление в Telegram только при переходе в `WARN`/`FAIL` и при восстановлении `RECOVERED`:

```bash
sudo install -o root -g root -m 0600 configs/healthcheck-alert.env.template /etc/dpowcoin/healthcheck-alert.env
sudo nano /etc/dpowcoin/healthcheck-alert.env   # TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID, NODE_LABEL

sudo install -m 0644 systemd/dpc-healthcheck.service /etc/systemd/system/
sudo install -m 0644 systemd/dpc-healthcheck.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now dpc-healthcheck.timer
sudo systemctl start dpc-healthcheck.service    # тестовый запуск
```

### Офлайн-бэкап `.onion` ключа и конфигов (без блокчейна)

Чтобы при переезде на новый VPS сохранить постоянный `.onion`-адрес и настройки без переноса блокчейна:

```bash
sudo ./scripts/backup-node-keys.sh /root/dpc-backups
# Скопируй полученный tar.gz (chmod 600) на офлайн-машину через scp и удали копию с VPS
```

## 8. Обновление `dpowcoind` на новую версию (например, `32.x`)

1. Проверь release notes на `https://github.com/dpowcore-project/dpowcoin/releases` (особенно при мажорном переходе `31.x` → `32.x` — не требуется ли удалить `mempool.dat` или сделать реиндекс).
2. Запусти единую команду обновления:

```bash
sudo ./scripts/02-install-dpowcoin.sh 32.0
```

Скрипт сам проверит GPG + SHA256, аккуратно остановит `dpowcoind`, обновит бинарники в `/usr/local/bin/` и снова запустит сервис.
3. Проверь статус: `sudo ./scripts/healthcheck.sh` и `journalctl -u dpowcoind -n 50`.

## 9. Как передать пользу сообществу

1. После 2+ недель стабильного аптайма (99%+) открой issue/PR в `dpowcore-project/dpowcoin` или напиши в Telegram (`@dpowcore` / `@dpowcoin`) / Discord с предложением добавить твой DNS-сид в `src/kernel/chainparams.cpp`.
2. Поделись публичным `.onion`-адресом ноды и эндпоинтом `ElectrumX`.
3. К выходу `32.x` можно подключиться к воспроизводимым сборкам в `dpowcore-project/guix.sigs`.
