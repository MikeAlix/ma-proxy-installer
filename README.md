# MA Proxy Installer для Debian 13

Кратко, зачем каждый скрипт в репозитории:

- `ma-proxy-installer.sh` — основной установщик: разворачивает proxy-протоколы
  (Xray, Hysteria2, Mieru, NaiveProxy, AnyTLS и др.), выпускает TLS-сертификаты,
  генерирует клиентские файлы и публикует HTTPS-подписку.
- `ma-proxy-route-installer.sh` — автономный установщик входного route-узла:
  маршрутизирует российские домены/IP напрямую, остальной трафик — на
  зарубежный основной сервер; генерирует клиентские файлы и подписку для route-узла.
- `ma-proxy-nginx-front.sh` — настраивает внешний nginx-фронт: L4 `stream`-проброс
  портов Xray/Hysteria2 и HTTP/HTTPS-проксирование заглушки и подписки к
  Incus-контейнеру; при отсутствии `nginx` может установить `nginx` и
  `libnginx-mod-stream`.
- `ma-proxy-bridge-installer.sh` — самодостаточный общий установщик из трёх
  этапов: upstream (основной сервер) → route-узел → nginx-прокси. Внутри уже
  упакованы все три скрипта, а данные между этапами сохраняются в
  `/root/ma-proxy-handoff/` для копирования между серверами.

[![License: GPL v3](https://img.shields.io/badge/License-GPLv3-blue.svg)](LICENSE)
![Debian 13](https://img.shields.io/badge/Debian-13%20trixie-A81D33?logo=debian&logoColor=white)
[![MA Proxy](https://img.shields.io/badge/MA%20Proxy-client%20project-2F7BFF)](https://github.com/MikeAlix/MA-Proxy)

`ma-proxy-installer.sh` устанавливает proxy-протоколы, выпускает TLS-сертификаты,
генерирует клиентские файлы и может публиковать HTTPS-подписку.

Серверная часть проекта **MA Proxy**, развивается отдельно от клиентского
приложения [MikeAlix/MA-Proxy](https://github.com/MikeAlix/MA-Proxy).

Скрипт **не меняет SSH-порты, sudo-пользователей, root-логин и fail2ban**.
Настройка ОС, firewall и SSH-hardening в этот проект не входят — здесь только
proxy-протоколы, клиентские файлы и HTTPS-подписка.

## Общий поэтапный установщик `ma-proxy-bridge-installer.sh`

Один самодостаточный файл: три скрипта уже упакованы внутрь, поэтому его можно
копировать на сервер/в контейнер и запускать только нужный этап. Без аргументов
в терминале открывается меню этапов; для автоматизации есть `--stage 1|2|3`.

```text
Интернет
  │  VLESS+TLS+WebSocket / WS / gRPC / XHTTP
  ▼
этап 3: nginx-прокси контейнер (SSL, TLS-терминация или stream)
  ▼
этап 2: route-01 контейнер (Xray: вход + outbound)
  ▼
этап 1: route-02 зарубежный контейнер (основной Xray, без внешнего прокси)
```

### Этап 1 — основной сервер route-02

Запускается в VPN-контейнере основного сервера. Внешнего nginx-прокси нет:
нужные порты проброшены в контейнер сразу.

```bash
sudo bash ma-proxy-bridge-installer.sh --stage 1 \
  --domain route-02.example.com \
  --protocols vision,ws,grpc \
  --email admin@example.com --yes
```

После установки создаётся:

```text
/root/ma-proxy-handoff/route-02/route-02.env       отфильтрованный state (600):
/root/ma-proxy-handoff/route-02/                   только upstream-поля, без
                                                   приватных ключей/паролей
/root/ma-proxy-handoff/route-02/route-02-info.txt  VLESS_UUID, VLESS_PATH, порты, ключи
```

В `route-02-info.txt` сразу есть `VLESS_UUID`, `VLESS_PATH` (path WS/XHTTP для
upstream), `WS_PORT`, `GRPC_SERVICE`, `XHTTP_MODE`, Reality pbk/sid/SNI и порты
всех протоколов. Скопируйте каталог `route-02` на route-01:

```bash
scp -r /root/ma-proxy-handoff/route-02 root@route-01:/root/ma-proxy-handoff/
```

### Этап 2 — route-01

Запускается на route-01. Handoff route-02 должен лежать в
`/root/ma-proxy-handoff/route-02/route-02.env`; из него route-установщик
автоматически берёт upstream-параметры. Режим route-01 выбирается вопросом или
флагом `--route-mode`:

- `--route-mode external` — TLS завершает внешний nginx-прокси (нужен этап 3);
- `--route-mode direct` — nginx + SSL устанавливаются в этом же контейнере;
  порты `80/tcp` и `443/tcp` нужно пробросить в route-01 вручную, этап 3 не
  нужен.

```bash
# внешний nginx-прокси (этап 3 обязателен)
sudo bash ma-proxy-bridge-installer.sh --stage 2 \
  --route-mode external \
  --protocols ws --domain route-01.example.com --yes

# напрямую, nginx+SSL в route-01 (этап 3 не нужен)
sudo bash ma-proxy-bridge-installer.sh --stage 2 \
  --route-mode direct \
  --protocols ws --domain route-01.example.com --yes
```

После установки:

```text
/root/ma-proxy-handoff/route-01/route-01.env
/root/ma-proxy-handoff/route-01/route-01-info.txt
/root/ma-proxy-handoff/route-01/nginx-external-tls.env   (только external)
/root/ma-proxy-handoff/route-01/client/                  ссылки, QR, JSON для импорта
```

В `route-01.env`/`info` сохраняются домен, внутренний IP route-01,
`INSTALLED`, `WS_PATH`/`WS_PORT`, gRPC serviceName/порт, XHTTP path/порт/mode,
список портов входа. Для `external` скопируйте `route-01` на
nginx-прокси-контейнер и запустите там этап 3:

```bash
scp -r /root/ma-proxy-handoff/route-01 root@proxy:/root/ma-proxy-handoff/
```

### Этап 3 — nginx-прокси с SSL

Запускается в nginx-прокси-контейнере; handoff route-01 должен лежать в
`/root/ma-proxy-handoff/route-01/`.

```bash
sudo bash ma-proxy-bridge-installer.sh --stage 3 \
  --handoff-root /root/ma-proxy-handoff --yes
```

Режим этапа 3 определяется по handoff (`ROUTE_EXTERNAL_TLS`) или флагом
`--proxy-mode`:

- `external` — nginx терминирует TLS и проксирует WebSocket/gRPC/XHTTP в
  route-01 по HTTP; используется для входов, установленных с `--external-tls`;
- `stream` — nginx пробрасывает порты как L4 stream в route-01, где должен быть
  собственный TLS-сертификат (режим для TLS-входов route-01). Порт `443`
  зарезервирован под HTTPS самого nginx-прокси и в stream не пробрасывается.

После настройки nginx клиентские файлы из handoff копируются в
`/root/ma-proxy-client` (можно изменить `--proxy-client-dir`), поэтому ключ для
импорта уже находится в контейнере с nginx-прокси:

```bash
/root/ma-proxy-client/vless-ws-tls.txt
/root/ma-proxy-client/vless-grpc-tls.txt
/root/ma-proxy-client/vless-xhttp-tls.txt
```

`route-02.env` — отфильтрованный state: содержит только `VLESS_UUID`,
`VLESS_PATH`, порты, fingerprint, gRPC/XHTTP/Reality-параметры, но **не**
приватный `REALITY_PRIVATE_KEY` и пароли других протоколов. `route-01.env` и
клиентские файлы содержат секреты — каталог `/root/ma-proxy-handoff` и файлы
создаются с правами только для root (`600/700`). Не публикуйте их.

Дополнительные аргументы передаются дочернему скрипту этапа как есть:
`--yes`, `--protocols`, `--domain`, `--ports`, `--http-port`,
`--subscription-port`, `--ws-path`, `--no-http`, `--no-subscription` и др.

## Содержание

- [Что устанавливает ma-proxy-installer.sh](#что-устанавливает-ma-proxy-installersh)
- [Требования](#требования)
- [Быстрый старт](#быстрый-старт)
- [Ключевые опции](#ключевые-опции)
- [Сайт-заглушка](#сайт-заглушка)
- [Клиентские файлы](#клиентские-файлы)
- [HTTPS-подписка](#https-подписка)
- [Перенос на другой сервер](#перенос-на-другой-сервер-смена-ip--блокировка)
- [Схема route-02 → route-01](#схема-route-02--route-01-умная-маршрутизация)
- [Безопасность](#безопасность)
- [Проверка](#проверка)
- [Файлы](#файлы)

## Что устанавливает `ma-proxy-installer.sh`

| Протокол | Порт | Домен | Компонент |
|---|---|---|---|
| SSH-туннель | TCP 22 / текущий порт `sshd` | не нужен | `sshd`, `AllowTcpForwarding` |
| Mieru / mita | TCP 8444 | не нужен | mita (deb из GitHub) |
| Hysteria2 | UDP 9443 | опционально | hysteria; без домена — self-signed |
| VLESS + REALITY + Vision | TCP 8446 | не нужен | Xray-core; SNI-маскировка под внешний TLS-сайт, без своего сертификата |
| Trojan TLS | TCP 8447 | нужен | Xray-core |
| VLESS + TLS + Vision | TCP 8445 | нужен | Xray-core |
| VLESS + TLS + XHTTP | TCP 8448 | нужен | Xray-core |
| AnyTLS | TCP 8449 | нужен | sing-box |
| NaiveProxy | TCP 8450 | нужен | Caddy + forwardproxy (naive) |
| VLESS + TLS + WebSocket | TCP 8451 | нужен | Xray-core |
| VLESS + TLS + gRPC | TCP 8452 | нужен | Xray-core |

При наличии домена также устанавливаются `nginx` на TCP 80 для HTTP-01,
`certbot` с автообновлением, маскировочная страница `/var/www/decoy`,
`qrencode`. Firewall (nftables) и открытие портов настраиваются отдельно на
хосте/в сети провайдера. HTTPS-подписка включается флагами
`--subscription` / `--subscription-only`.

SSH-туннель доступен как протокол: скрипт проверяет `sshd`,
включает `AllowTcpForwarding`, но не меняет SSH-порты и не отключает root.

## Требования

- Debian 13, systemd, IPv4, root.
- 1–2 vCPU, 1–2 ГБ ОЗУ, 100+ Мбит/с.
- Для TLS-протоколов: домен с A-записью на IP сервера (DNS only, без
  Cloudflare-прокси) и **открытый TCP 80** у провайдера и хоста на время
  получения сертификата.
- Для Hysteria2: открытый UDP 9443 (порт по умолчанию изменён с 443; можно
  переопределить `HY2_PORT`).
  Для уже установленного стека со старым `HY2_PORT=443` перенос выполняется так:
  `HY2_PORT=9443 sudo bash ma-proxy-installer.sh --force --protocols hysteria2`
  (после этого откройте `9443/udp` в firewall и обновите подписку).
- Для REALITY: исходящий TCP 443 до сайта-маскировки (по умолчанию
  `www.microsoft.com`, меняется `--reality-sni <host>`) и открытый порт
  `REALITY_PORT` (по умолчанию 8446); собственный домен и сертификат не нужны.
- Порт 80 не должен быть занят другим веб-сервером; его можно задать через
  `NGINX_HTTP_PORT`.

## Быстрый старт

```bash
chmod +x ma-proxy-installer.sh
sudo bash ma-proxy-installer.sh
```

Скрипт спросит домен, покажет меню протоколов и установит выбранные. SSH
добавляется в набор.

Неинтерактивные примеры:

```bash
# Только протоколы без собственного домена (SSH + Mieru + Hysteria2 + REALITY)
sudo bash ma-proxy-installer.sh --no-domain --protocols mieru,hysteria2

# REALITY (можно вместе с доменными протоколами)
sudo bash ma-proxy-installer.sh --domain proxy.example.com --protocols all --yes
# другой сайт-маскировка:
sudo bash ma-proxy-installer.sh --no-domain --protocols reality --yes --reality-sni www.apple.com

# Всё, что доступно с доменом (спросит подтверждение; --yes — для автоматизации)
sudo bash ma-proxy-installer.sh --domain proxy.example.com --email me@example.com --protocols all --yes

# Всё, что доступно, плюс HTTPS-подписка
sudo bash ma-proxy-installer.sh --domain proxy.example.com --email me@example.com \
  --protocols all --yes --subscription

# Статус
sudo bash ma-proxy-installer.sh --list

# Проверка генерации без установки (нужны уже установленные jq, curl, openssl)
sudo bash ma-proxy-installer.sh --dry-run --domain example.com --protocols all --yes
```

## Ключевые опции

| Опция | Назначение |
|---|---|
| `--domain <domain>` | Домен; включает TLS-протоколы и Let's Encrypt |
| `--email <email>` | Email для Let's Encrypt (можно не указывать) |
| `--public-ip <ip>` | Явно задать внешний IPv4 |
| `--no-domain` | Без домена: SSH, Mieru, Hysteria2 (self-signed), REALITY |
| `--protocols <list>` | `ssh,mieru,hysteria2,reality,trojan,vision,xhttp,anytls,naive,ws,grpc`, `all` (спросит подтверждение), `domainless` |
| `--reality-sni <host>` | Домен-маскировка для REALITY (dest = `<host>:443`, он же SNI); по умолчанию `www.microsoft.com` |
| `--decoy-site <dir>` | Свой статический сайт-заглушка (каталог с `index.html`); копируется в `/etc/ma-proxy-installer/decoy-site` и раздаётся nginx на 80/tcp |
| `--decoy-title <text>` | Заголовок сгенерированной заглушки (по умолчанию — домен) |
| `--decoy-description <text>` | Описание сгенерированной заглушки |
| `--name <протокол>=<имя>` | Название узла (фрагмент `#` в ссылках/подписке), например `--name vision="Мой сервер"`; можно повторять. `--name <имя>` без `=` — одно имя всем протоколам |
| `--force` | Перенастроить выбранные установленные протоколы |
| `--dry-run` | Сгенерировать конфиги в уникальном `/tmp/proxy-dryrun.XXXXXX` без установки пакетов и сервисов |
| `--list`, `--status` | Показать статус и выйти |
| `--skip-dns-check` | Не проверять DNS домена |
| `--subscription` | Опубликовать/обновить HTTPS-подписку после установки |
| `--subscription-port <n>` | TCP-порт HTTPS-подписки (по умолчанию 443) |
| `--rotate-subscription-token` | Выпустить новый токен подписки; старый URL перестанет работать |
| `--subscription-only` | Только опубликовать/обновить подписку, не меняя протоколы |
| `--check`, `--doctor` | Проверить установленные протоколы: сервисы, порты, конфиги, TLS, DNS, подписку, клиентские файлы; ничего не меняет, код возврата 1 при ошибках |
| `--repair` | Восстановить конфиги/сервисы/клиентские файлы/подписку из `state.env` и прогнать `--check` |
| `--migrate` | Восстановление после переноса контейнера/смены IP: пересчитать `PUBLIC_IP`, проверить DNS, переустановить конфиги, обновить клиентские файлы и подписку, проверить стек |
| `--mieru-update`, `--refresh` | Быстро перегенерировать клиентские файлы и переопубликовать подписку с текущим внешним IP, без переустановки сервисов |
| `-y`, `--yes` | Отвечать «да» на подтверждения |

Порты протоколов переопределяются переменными окружения: `HY2_PORT`,
`MIERU_PORT`, `VISION_PORT`, `TROJAN_PORT`, `XHTTP_TLS_PORT`,
`ANYTLS_PORT`, `NAIVE_PORT`, `WS_PORT`, `GRPC_PORT`, `REALITY_PORT`, `NGINX_HTTP_PORT`.

Отображаемые имена узлов (фрагмент после `#` в ссылках: `proxy-trojan`,
`proxy-vision-tls`, `proxy-hy2` и т.д.) задаются опцией `--name`:

```bash
sudo bash ma-proxy-installer.sh --domain proxy.example.com --protocols all --yes \
  --name vision="Мой сервер" --name trojan="Мой Trojan" --name hysteria2="Мой HY2"
```

Имя сохраняется в `state.env` (`NODE_NAME_<протокол>`) и применяется при
следующей генерации клиентских файлов и подписки (фрагмент URL-кодируется).
Без `--name` остаются прежние имена по умолчанию. Чтобы переименовать уже
установленный стек, достаточно обычного повторного запуска
(например, `--protocols all --yes`): ссылки/подписка перегенерируются, файлы
`proxy-keys.txt`, `subscription.*` и опубликованная подписка обновляются.
`--name <имя>` без `=` ставит одно имя сразу всем протоколам.
Для REALITY имя по умолчанию — `proxy-reality`.

При интерактивном запуске (TTY, без `--yes`) после выбора протоколов установщик
сам спросит название для каждого выбранного протокола (вопрос вида
`Название узла для «Trojan TLS» [proxy-trojan]`); Enter — оставить текущее или
имя по умолчанию. Для протоколов, которым имя уже задано через `--name`, вопрос
не задаётся; при `--yes` или без TTY имена берутся из `state.env`/умолчаний.

### Firewall

Скрипт **не настраивает firewall и не открывает порты** — ни на хосте, ни внутри
контейнера. На Debian 13 используйте `nftables` (или другой внешний firewall):
нужно разрешить входящие на `80/tcp` для Let's Encrypt, `443/tcp` для подписки,
`9443/udp` для Hysteria2, `8444–8452/tcp` для протоколов (REALITY на 8446
входит в этот диапазон), SSH-порт, а также порт подписки, если он изменён.
Для контейнеров LXD/Incus проброс портов и правила nftables делаются на хосте.

## Повторный запуск

`ma-proxy-installer.sh` хранит состояние в `/etc/ma-proxy-installer/state.env`:
домен, сертификаты, секреты, установленные протоколы и эффективные порты.

- Установленные протоколы определяются автоматически и пропускаются.
- Можно добавлять новые протоколы.
- Клиентские файлы и подписка перегенерируются.
- `--force` перенастраивает выбранные протоколы.
- `--protocols all` запрашивает подтверждение; для автоматизации нужен `--yes`.
- Смена порта уже установленного протокола требует явной перенастройки:
  `MIERU_PORT=9444 bash ma-proxy-installer.sh --force --protocols mieru`.
  Без `--force` установщик остановится до изменения state, чтобы не разойтись
  с живым конфигом.

## Порты и устойчивость

Смена портов почти не влияет на устойчивость: DPI смотрит на протокол,
TLS-отпечаток и поведение. Для веб-подобного входа можно перенести один
TLS-протокол на `443/tcp` (`XHTTP_TLS_PORT=443` или `NAIVE_PORT=443`), но
занимать его может только один сервис. Если на 443/tcp опубликована подписка,
для proxy-протокола нужен другой порт.

Порты проверяются на диапазон и конфликты между SSH, nginx и TCP-протоколами.
После установки они сохраняются в `state.env`. При `--force` конфиги
сервисов заменяются с резервной копией; при неудачном запуске/проверке
предыдущая конфигурация восстанавливается.

## Сайт-заглушка

На `80/tcp` nginx отдаёт страницу-заглушку из `/var/www/decoy`. Раньше это
был одинаковый шаблон «Notes» для всех установок; теперь по умолчанию
генерируется нейтральная страница с заголовком и описанием, привязанными к
домену (`<title>proxy.example.com</title>` и т.п.).

Кастомизация встроена в установщик:

```bash
# Свой статический сайт (обязателен index.html; можно CSS/картинки и т.д.)
sudo bash ma-proxy-installer.sh --repair --decoy-site /root/my-site

# Или текст для сгенерированной страницы
sudo bash ma-proxy-installer.sh --repair \
  --decoy-title "Example Studio" \
  --decoy-description "Independent engineering studio."
```

- `--decoy-site <dir>` копирует каталог в `/etc/ma-proxy-installer/decoy-site`
  (чтобы сайт пережил повторный запуск/перенос контейнера) и раздаёт его через
  nginx. `--decoy-title`/`--decoy-description` сохраняются в `state.env`.
- При резервном копировании состояния с собственным сайтом включите в архив
  каталог `/etc/ma-proxy-installer/decoy-site`.
- Заглушка отдаётся только по HTTP на `80/tcp`; TLS-протоколы работают на своих
  портах. Для сильной маскировки лучше дать реальный контент своего сайта, а не
  стандартную сгенерированную страницу.

## Let's Encrypt и порт 80

Для HTTP-01 нужен внешний доступ к TCP 80 (правило должно быть открыто в
firewall хоста/провайдера). Установщик:

- проверяет, что nginx слушает порт 80 и отдаёт ACME-файл;
- при ошибке certbot выводит диагностику.

Если сертификат не выпустился:

```bash
# на сервере
sudo ss -lntp | grep ':80 '
sudo systemctl status nginx --no-pager
nginx -t
curl -I http://127.0.0.1/ -H 'Host: proxy.example.com'
```

Типовые причины:

- TCP 80 закрыт в firewall/security group провайдера;
- nginx не слушает 80 или порт занят другим сервисом;
- DNS домена не указывает на IP сервера;
- домен проксируется через Cloudflare;
- каталог ACME недоступен nginx по правам (установщик выставляет
  `/var/www/letsencrypt` и родительский `/var/www` в `755`).

После исправления повторите запуск с тем же доменом — certbot повторит
выпуск, существующие ключи протоколов сохранятся.

## Клиентские файлы

`ma-proxy-installer.sh` создаёт `/root/ma-proxy-client` (0700) и файлы внутри с 0600:

- `proxy-keys.txt` — все ссылки и заметки;
- `<домен>.txt` — все ссылки без SSH простым списком (например,
  `route-02.example.com.txt`);
- `<домен>.b64` — тот же список в base64 (например,
  `route-02.example.com.b64`);
- `subscription.txt`/`subscription.b64` — совместимые копии тех же списков
  для старых инструкций;
- `subscription-url.txt` — секретный URL опубликованной подписки;
- `README.txt` — список файлов;
- `*-qr.png` — QR-коды;
- `xray-client-*.json`, `sing-box-client-anytls.json`,
  `sing-box-client-naive.json`, `naive-client.json`,
  `hysteria-client.yaml`, `mieru-client-config.json`;
- `vless-reality.txt` и `xray-client-reality.json` — VLESS+REALITY+Vision
  (SOCKS5 `127.0.0.1:10821`) при установленном `reality`;
- `ssh-tunnel.txt` — команда SSH-туннеля через `ssh -D` для найденного
  пользователя и портов `sshd`.

Ссылки и конфиги содержат секреты. Не публикуйте их и не копируйте каталог
`/root/ma-proxy-client` в `/var/www`.

## HTTPS-подписка

`ma-proxy-installer.sh` при каждом запуске пересобирает
`/root/ma-proxy-client/<домен>.txt` и `<домен>.b64` (и совместимые копии
`subscription.txt`/`subscription.b64`) — это один список ссылок без SSH.
Имя файла подписки равно домену, чтобы не путать профили разных серверов.
При добавлении протоколов файл обновляется.

Опубликовать подписку можно встроенными командами:

```bash
# Установка и публикация за один запуск
sudo bash ma-proxy-installer.sh --domain proxy.example.com --protocols all --yes --subscription

# Только опубликовать/обновить уже установленный стек
sudo bash ma-proxy-installer.sh --subscription-only

# Другой HTTPS-порт подписки
sudo bash ma-proxy-installer.sh --subscription-only --subscription-port 8443

# Сменить токен (старый URL перестанет работать)
sudo bash ma-proxy-installer.sh --subscription-only --rotate-subscription-token
```

Установщик:

- поднимает HTTPS-эндпоинт на `443/tcp` (или на `--subscription-port`);
- кладёт файлы `/var/www/subscription/<домен>.txt` и `<домен>.b64`
  (например, `route-02.example.com.txt`), а также совместимые копии
  `proxy.txt`/`proxy.b64` для старых URL;
- выставляет `/var/www/subscription` права `0750 root:www-data`, файлы —
  `0640 root:www-data`, конфиг nginx с токеном — `0600 root:root`;
- проверяет, что сертификат соответствует домену;
- проверяет отдачу `<домен>.b64` по HTTPS и сравнивает с исходным файлом;
- при ошибке nginx/проверки/сохранения состояния восстанавливает предыдущий
  конфиг подписки;
- сохраняет URL в `/root/ma-proxy-client/subscription-url.txt`.

Формат URL:

```text
https://<domain>/s/<token>/<domain>.b64
https://<domain>/s/<token>/<domain>.txt

# пример для route-02.example.com:
https://route-02.example.com/s/<token>/route-02.example.com.b64
https://route-02.example.com/s/<token>/route-02.example.com.txt
```

Старые адреса `.../s/<token>/proxy.b64` и `.../s/<token>/proxy.txt` оставлены
псевдонимами на те же файлы, чтобы уже настроенные профили в Karing/Hiddify
не отвалились после обновления скрипта. В выводе и
`/root/ma-proxy-client/subscription-url.txt` используются новые доменные URL.

Токен и порт сохраняются между запусками. При смене домена установщик
перевыпускает сертификат и переключает сайт подписки на новый домен;
`--subscription-only` проверяет текущий домен из `state.env`.

`443/tcp` обычно свободен: Hysteria2 занимает `9443/udp`. Порт подписки не
может совпадать с SSH, nginx или TCP-портом протокола. Если провайдер закрывает
443/tcp, откройте его или используйте `--subscription-port 8443`.

### Hiddify / Karing / v2rayN

- **Hiddify:** добавьте профиль из URL (Add profile → URL / Import from URL),
  вставьте `.../<domain>.b64`.
- **Karing:** добавьте профиль по URL и при необходимости включите
  автообновление.
- **v2rayN / Happ / NekoBox:** также поддерживают base64-подписку. Если клиент
  не понимает отдельный протокол (например, Mieru/Naive), остальные узлы
  импортируются; недостающий можно добавить отдельной ссылкой.

При обновлении подписки клиент получает новые/изменённые узлы; неизменившиеся
ключи продолжают работать.

Важно:

- URL подписки — секрет: кто угодно с ним получит все ключи. Не публикуйте URL.
- Сменить токен:
  `sudo bash ma-proxy-installer.sh --subscription-only --rotate-subscription-token`.
- Ротация токена не меняет ключи протоколов. Для смены ключей нужно
  перегенерировать секреты и переопубликовать подписку.
- Если домен или 443 недоступен у оператора, подписка не обновится, но proxy
  продолжит работать; можно обновлять файл `<домен>.txt`/`.b64` вручную
  или перенести подписку на другой домен/порт.
- После установки/добавления протоколов установщик сам обновляет webroot
  подписки и переопубликовывает сайт, если подписка уже опубликована.
- В ссылке Mieru (`mierus://...`) есть фрагмент `#proxy-mieru` — по нему клиенты
  показывают имя узла вместо IP.

## Перенос на другой сервер (смена IP / блокировка)

Если IP сервера заблокирован или сервер недоступен, стек можно поднять на
новом Debian 13 с тем же доменом. **Сам по себе домен состояние не переносит:**
чистая установка сгенерирует новые UUID/пароли и новый токен подписки — старый
URL `https://<domain>/s/<token>/<domain>.b64` на новом сервере вернёт 404, и
«Обновить» в клиенте не сработает. Чтобы сохранить подписку и ключи, перенесите
два файла состояния:

- `/etc/ma-proxy-installer/state.env` — домен, email, UUID/пароли протоколов, порты;
- `/etc/ma-proxy-installer/subscription.env` — домен, порт и токен подписки.

Оба файла содержат секреты — храните бэкап в защищённом месте (не в публичном
репозитории и не в открытом чате).

### Вариант A: перенос LXD/Incus-контейнера целиком

Если установка сделана внутри LXD/Incus-контейнера, переносится весь контейнер:
вместе с `/etc/ma-proxy-installer`, `/etc/letsencrypt`, `/root/ma-proxy-client` и
конфигами сервисов. Сертификат Let's Encrypt привязан к домену, а не к IP,
поэтому перевыпускать его не нужно; токен подписки сохраняется, URL тот же.

1. Остановите контейнер и перенесите его (`incus copy`/`lxc move` или
   `incus export` → `incus import` на новом хосте; архитектура должна совпадать).
2. На новом хосте настройте публичный IP и проброс портов **на хосте** (это не
   хранится в контейнере): `80/tcp` (HTTP-01 для продления сертификата),
   `443/tcp` (подписка), `9443/udp` (Hysteria2), `REALITY_PORT/tcp` (8446), при
   необходимости `8444–8452/tcp`, SSH-порт. Firewall (nftables) и проброс портов
   в контейнер настраиваются на хосте.
3. Переключите A-запись домена на новый IP (TTL лучше снизить заранее) и
   дождитесь обновления DNS. Для Hysteria2/REALITY и остальных протоколов
   порты должны быть открыты у провайдера.
4. Внутри контейнера выполните:

   ```bash
   sudo bash ma-proxy-installer.sh --migrate
   ```

   `--migrate`:

   - пересчитает внешний `PUBLIC_IP` (и IPv6) по текущему окружению;
   - проверит, что A-запись домена указывает на новый IP (если DNS ещё не
     обновился — `--migrate --skip-dns-check`, затем `--check`);
   - по `state.env` заново применит конфиги всех установленных протоколов с
     теми же UUID/паролями/ключами REALITY (сервисы, конфиги Xray/sing-box/
     Caddy/mita/hysteria, nginx и сертификат);
   - перегенерирует `/root/ma-proxy-client` и переопубликует подписку по тому же
     URL/токену;
   - в конце запустит `--check` и вернёт ошибку, если какой-то протокол не
     поднялся.

5. Отдельно проверьте порт 80 снаружи (до контейнера) и продление:
   `sudo certbot renew --dry-run`. Если 80 не проброшен, сертификат перестанет
   продлеваться.

Mieru при наличии домена теперь тоже доменный: в `mierus://` и в
`mieru-client-config.json` (`domainName`) подставляется домен, поэтому после
смены IP ссылка не устаревает. SSH-туннель (`ssh-tunnel.txt`) по-прежнему
использует IP-литерал и в подписку не входит — после переезда он обновится
автоматически при `--migrate` (или вручную из свежего `proxy-keys.txt`).

### Вариант B: новый сервер без контейнера (только state)

Если переносите не контейнер, а состояние на чистый сервер Debian 13:

#### Порядок переезда

1. Пока старый сервер доступен, сохраните состояние и снизьте TTL A-записи
   домена (например, до 300 с):

   ```bash
   sudo tar czf /root/proxy-state.tgz -C /etc/ma-proxy-installer state.env subscription.env
   # скачать /root/proxy-state.tgz к себе в защищённое место
   ```

2. На новом сервере (Debian 13) восстановите файлы состояния:

   ```bash
   sudo install -d -m 750 -o root -g root /etc/ma-proxy-installer
   sudo tar xzf proxy-state.tgz -C /etc/ma-proxy-installer
   sudo chown root:root /etc/ma-proxy-installer/state.env /etc/ma-proxy-installer/subscription.env
   sudo chmod 600 /etc/ma-proxy-installer/state.env /etc/ma-proxy-installer/subscription.env
   ```

3. Переключите A-запись домена на новый IP (и AAAA, если у сервера есть IPv6).
   У провайдера должны быть открыты TCP 80 (выпуск сертификата), TCP 443
   (подписка), UDP 9443 (Hysteria2) и порты протоколов (`8444–8452` по умолчанию).

4. Запустите установку — домен, email и секреты подхватятся из `state.env`,
   Let's Encrypt выпустит новый сертификат, а перенесённый `subscription.env`
   заставит автоматически переопубликовать подписку по тому же URL (отдельный
   `--subscription` не нужен). Альтернатива — `--migrate` (сам установит
   недостающие пакеты и восстановит конфиги из `state.env`):

   ```bash
   sudo bash ma-proxy-installer.sh --domain proxy.example.com --protocols all --yes
   ```

   Проверьте: `sudo bash ma-proxy-installer.sh --check`. Он проверит сервисы,
   слушатели, конфиги, DNS, сертификат, nginx, HTTPS-подписку и клиентские файлы.

5. В клиенте (Karing/Hiddify) нажмите «Обновить подписку» — для TLS-ссылок,
   Hysteria2, Mieru и REALITY это не обязательно после смены DNS (они
   доменные), но безопасно; SSH-туннель возьмите из нового `proxy-keys.txt`.

Что **не** переносится: `/etc/ma-proxy-installer/tls/` и `/etc/letsencrypt/` —
сертификат должен выпустить certbot на новом сервере (иначе не будет
автопродления). `/root/ma-proxy-client` тоже не нужен — генерируется заново.
`PUBLIC_IP` в `state.env` при запуске на новом сервере перезаписывается
фактическим внешним IP.

### Проверка и восстановление

```bash
# только диагностика, ничего не меняет; код возврата 1 при ошибках
sudo bash ma-proxy-installer.sh --check

# восстановить конфиги, сервисы, клиентские файлы и подписку из state.env
sudo bash ma-proxy-installer.sh --repair

# после переноса/смены IP: пересчитать IP, проверить DNS, восстановить и проверить
sudo bash ma-proxy-installer.sh --migrate

# быстро, без переустановки сервисов: обновить клиентские файлы и подписку
sudo bash ma-proxy-installer.sh --mieru-update
```

`--check` проверяет: наличие `state.env`, текущий внешний IP и его совпадение
со `state.env`, A-запись домена, активность сервисов, прослушивание портов,
`xray run -test`, `sing-box check`, `caddy validate`, JSON конфига Mieru,
срок действия сертификата, `certbot.timer`, `nginx -t` и локальную выдачу
заглушки, HTTPS-подписку (сравнение отдаваемого файла с
`<домен>.b64`), наличие клиентских файлов и упоминания старого IP.
`--repair` и `--migrate` после восстановления запускают эту же проверку.
`--mieru-update` (псевдоним `--refresh`) не перезапускает сервисы — полезен,
если поменялся только IP, а сервисы уже работают.

### Если `state.env` утерян

Тогда новая установка создаст новые ключи и новый токен → старый URL вернёт 404.
Клиентам придётся заменить URL подписки на новый (его покажет
`subscription-only` / `subscription-url.txt`).

Чтобы сохранить прежний URL без `state.env`, создайте на новом сервере
`/etc/ma-proxy-installer/subscription.env` до запуска (токен виден в старом URL
`…/s/<token>/<domain>.b64` или в старом `subscription-url.txt`):

```text
SUB_DOMAIN=proxy.example.com
SUB_PORT=443
SUB_TOKEN=<старый токен>
```

Тогда старый URL останется рабочим, а «Обновить» в клиенте получит новые
ключи. Сами ключи протоколов при этом будут новыми — старые UUID/пароли
действовать не будут.

## Hysteria2 без домена

Без домена Hysteria2 использует самоподписанный сертификат (CN/SAN
`proxy.local`): в ссылке/конфиге `sni=proxy.local`, `insecure=1`/`true`. При
появлении домена переведите Hysteria2 на Let's Encrypt:

```bash
sudo bash ma-proxy-installer.sh --domain proxy.example.com --force --protocols hysteria2
```

## Схема route-02 → route-01 (входной узел и маршрутизация)

`ma-proxy-route-installer.sh` — **автономный** установщик входного
route-узла для Debian 13. Он не требует основного `ma-proxy-installer.sh` и
**не настраивает систему, SSH и firewall**, не устанавливает лишние
протоколы. В контейнере ставятся только зависимости, Xray с выбранными
inbound-протоколами, nginx/сертификат (если нужны TLS или HTTPS-подписка) и
генерируются клиентские файлы/подписка.

Запуск без аргументов в интерактивном терминале запрашивает недостающие
параметры: путь к `state.env` основного сервера (или ручной ввод), upstream
протокол, входные протоколы, домен, upstream host/port/UUID/SNI и
protocol-specific параметры (REALITY pbk/sid, XHTTP/WS path, gRPC serviceName).
При передаче флагов или `--yes` берутся сохранённые значения/значения по
умолчанию без лишних вопросов; `--apply-only` ничего не спрашивает.

Если SSL уже обеспечивает внешний proxy-контейнер (nginx с сертификатом),
в интерактивном режиме можно ответить `n` на вопрос «Устанавливать SSL
(nginx/certbot) в этом контейнере?» или передать `--no-ssl`. Тогда скрипт
не запускает `setup_tls`, не ставит nginx/certbot и не публикует HTTPS-
подписку локально; для TLS-протоколов (Vision/XHTTP/WS/gRPC) он берёт
`fullchain.pem` и `privkey.pem` из `/etc/ma-proxy-route-installer/tls/`
(можно смонтировать туда сертификаты из proxy-контейнера) либо из путей
`--tls-cert`/`--tls-key`. Для одного REALITY сертификат не нужен.
Флаг `--ssl` явно включает локальную установку SSL; по умолчанию она
включена.

### Внешний TLS: WebSocket/gRPC/XHTTP без TLS внутри route-контейнера

Если TLS полностью терминируется на внешнем nginx-контейнере, а внутрь
нужно передавать обычный HTTP/2-трафик, используйте `--external-tls`:

```bash
sudo bash ma-proxy-route-installer.sh --external-tls \
  --protocols xhttp,ws,grpc --domain route-02.example.com ...
```

В этом режиме:

- поддерживаются только входные `xhttp`, `ws`, `grpc` (`--protocols all`
  в нём означает именно их); `vision`/`reality` не входят;
- route-контейнер не устанавливает nginx/certbot и не требует сертификата;
  Xray слушает внутренние порты `8448` (xhttp), `8451` (ws), `8452` (grpc)
  без TLS;
- клиентские ссылки/конфиги используют домен и `--public-port` (по
  умолчанию `443`) с `security=tls`, то есть клиент подключается по
  HTTPS/WSS к внешнему nginx;
- nginx-фронт (`ma-proxy-nginx-front.sh`) терминирует TLS и проксирует:
  WebSocket — через `proxy_pass` с Upgrade, gRPC и XHTTP — через
  `grpc_pass` на внутренние порты Xray;
- если одновременно выбраны `xhttp` и `ws`, route-установщик сам разводит
  пути: XHTTP использует `VLESS_PATH`, WebSocket — `VLESS_PATH + /ws`.

После установки route-скрипт печатает готовые флаги для внешнего nginx,
например:

```text
Для nginx-фронта: --ws-path /abc123 --ws-port 8451 --grpc-service grpc-... --grpc-port 8452 --xhttp-path /abc123 --xhttp-port 8448 --xhttp-mode auto
```

Передайте их при запуске `ma-proxy-nginx-front.sh` (в интерактивном режиме
он сам спросит пути/порты WebSocket, gRPC и XHTTP). Публичный `443/tcp`
должен вести на nginx-контейнер; внутренние `8448/8451/8452` наружу
открывать не нужно. HTTPS-подписка из route-контейнера в этом режиме
локально не публикуется (её должен обслуживать внешний proxy-контейнер).

Для автоматической настройки route-скрипт также создаёт:

- `/etc/ma-proxy-route-installer/nginx-external-tls.env`
- `/root/ma-proxy-route-client/nginx-external-tls.env` (копия для переноса)

В этом файле — домен, `PUBLIC_PORT`, список установленных входных
протоколов, `WS_PATH`/`WS_PORT`, `GRPC_SERVICE`/`GRPC_PORT`,
`XHTTP_PATH`/`XHTTP_TLS_PORT`/`XHTTP_MODE`. Перенесите файл (или
смонтируйте каталог) в proxy-контейнер и запустите:

```bash
sudo bash ma-proxy-nginx-front.sh --mode vpn \
  --inner-ip 10.10.10.20 \
  --route-state /root/ma-proxy-route-client/nginx-external-tls.env \
  --yes
```

nginx-скрипт сам подставит домен, все пути/порты/сервисы и создаст
`location` только для реально установленных протоколов. Если файл лежит
по стандартному пути (`/etc/ma-proxy-route-installer/state.env` или
`/root/ma-proxy-route-client/nginx-external-tls.env`) в nginx-контейнере,
`--route-state` можно не указывать. Внутренний IP route-контейнера
по-прежнему задаётся `--inner-ip` или вопросом. Без файла остаются
прежние ручные флаги и интерактивные вопросы.

Поддерживаемые входные протоколы (клиент → route-узел):

| Протокол | `--protocols` | Порт по умолчанию | Домен/сертификат |
|---|---|---|---|
| VLESS + TLS + Vision | `vision` | `443/tcp` | нужен |
| VLESS + REALITY + Vision | `reality` | `8446/tcp` | не нужен (REALITY-маскировка) |
| VLESS + TLS + XHTTP | `xhttp` | `8448/tcp` | нужен |
| VLESS + TLS + WebSocket | `ws` | `8451/tcp` | нужен |
| VLESS + TLS + gRPC | `grpc` | `8452/tcp` | нужен |

`Trojan TLS` в route-установщик не входит. Upstream (route → зарубежный
сервер) выбирается опцией `--upstream-protocol`:

| Upstream | `--upstream-protocol` | Порт по умолчанию | Дополнительные параметры |
|---|---|---|---|
| VLESS + TLS + Vision | `vision` (по умолчанию) | `8445/tcp` | `--upstream-flow` (по умолчанию `xtls-rprx-vision`) |
| VLESS + REALITY + Vision | `reality` | `8446/tcp` | `--upstream-public-key`, `--upstream-short-id`, `--upstream-sni` (REALITY serverName) |
| VLESS + TLS + XHTTP | `xhttp` | `8448/tcp` | `--upstream-path`, `--upstream-xhttp-mode` (по умолчанию `auto`) |
| VLESS + TLS + WebSocket | `ws` | `8451/tcp` | `--upstream-path` |
| VLESS + TLS + gRPC | `grpc` | `8452/tcp` | `--upstream-service-name` |

Общие параметры upstream: `--upstream-host`, `--upstream-port`, `--upstream-uuid`,
`--upstream-sni`, `--upstream-fp`, `--upstream-host-header`.
Порты можно изменить через `VISION_PORT`, `REALITY_PORT`, `XHTTP_TLS_PORT`,
`WS_PORT`, `GRPC_PORT`; `--listen-port` меняет порт Vision.

### Автоматический выбор upstream

Если передан `--upstream-state <state.env>` и **не** передан явный
`--upstream-protocol`, route-установщик читает `INSTALLED` основного
сервера и сам выбирает установленный протокол в порядке приоритета:

```text
vision → reality → ws → grpc → xhttp
```

Из state автоматически берутся все параметры выбранного outbound:
`DOMAIN`/`PUBLIC_IP`, соответствующий порт, `VLESS_UUID`,
`FINGERPRINT`, `VLESS_PATH` (для ws/xhttp), `GRPC_SERVICE`,
`XHTTP_MODE`, `REALITY_PUBLIC_KEY`, `REALITY_SHORT_ID`, `REALITY_SNI`.
Явные флаги (`--upstream-host`, `--upstream-port`, `--upstream-uuid` и
другие) имеют приоритет.

Например:

```bash
sudo bash ma-proxy-route-installer.sh \
  --domain route-02.example.com \
  --upstream-state /root/route-01-state.env
```

Если на основном сервере установлены только `xhttp` и `ws`, будет выбран
`ws`; если установлен `vision` — он. Для принудительного автовыбора даже
при уже существующем `route.env` используйте `--upstream-auto`.
Явный `--upstream-protocol` всегда отключает автовыбор.

Кроме `--upstream-state`, скрипт сам ищет state основного сервера в
типичных местах (`/root/route-01-state.env`, `/root/state.env`,
`/etc/ma-proxy-installer/state.env`, `/etc/vpn-installer/state.env` и
других); если найден — путь подставляется как значение по умолчанию, а в
неинтерактивном режиме используется автоматически.

### Как получить `VLESS_UUID` и WebSocket path

Это два разных значения, их легко перепутать:

- **`VLESS_UUID` основного сервера** нужен route-установщику для outbound
  (`--upstream-uuid`). Его берут на основном сервере (например, route-02),
  а не на route-01;
- **`WS_PATH` route-узла** нужен для входа клиентов и внешнего nginx
  (`--ws-path`). Его берут на route-01 в `/etc/ma-proxy-route-installer/state.env`;
- **`VLESS_PATH` основного сервера** — это WebSocket path его WS-inbound;
  он нужен для outbound route-узла (`--upstream-path`).

#### VLESS_UUID основного сервера

В контейнере основного сервера:

```bash
# новый путь установки
sudo grep '^VLESS_UUID=' /etc/ma-proxy-installer/state.env

# старый путь установки (vpn-installer)
sudo grep '^VLESS_UUID=' /etc/vpn-installer/state.env

# если путь не знаете — найти все state.env
sudo find /etc -maxdepth 3 -name state.env \
  -exec grep -H '^VLESS_UUID=' {} +
```

В поле скрипта вводится только само значение UUID, без кавычек и без
`VLESS_UUID=`. Если state.env утерян, UUID можно получить из конфига Xray:

```bash
sudo jq -r '.inbounds[] | select(.protocol=="vless") |
  .settings.clients[].id' /usr/local/etc/xray/config.json | sort -u
```

#### WebSocket path route-узла (вход для клиентов и nginx)

На route-01, в контейнере с Xray:

```bash
sudo grep -E '^(DOMAIN|EXTERNAL_TLS|INSTALLED|WS_PATH|WS_PORT|VLESS_PATH)=' \
  /etc/ma-proxy-route-installer/state.env

sudo cat /root/ma-proxy-route-client/vless-ws-tls.txt
```

В режиме `--external-tls` путь генерируется автоматически и хранится как
`WS_PATH` (например, `/1914faf7fefdf715`); именно он передаётся в
`ma-proxy-nginx-front.sh --ws-path ...` и попадает в клиентскую ссылку
как `path=%2F...`. Для более старых установок без `WS_PATH` используется
`VLESS_PATH`. Путь должен начинаться с `/`.

#### WebSocket path основного сервера (для outbound)

На основном сервере (например, route-02):

```bash
sudo grep '^VLESS_PATH=' /etc/vpn-installer/state.env
# либо для нового пути установки:
sudo grep '^VLESS_PATH=' /etc/ma-proxy-installer/state.env
```

Или прямо из Xray-конфига:

```bash
sudo jq -r '.inbounds[] | select(.tag=="vless-tls-ws") |
  .streamSettings.wsSettings.path' /usr/local/etc/xray/config.json
```

Это значение указывается в route-установщике как
`--upstream-path <VLESS_PATH>` / в ответе на вопрос
`WebSocket path (например /abc123)`.

Что настраивается:

- Xray inbound-ы выбранных протоколов; для каждого генерируются ссылка,
  QR-код и готовый клиентский JSON Xray в `/root/ma-proxy-route-client`
  (SOCKS5-порты: Vision 10812, REALITY 10821, XHTTP 10813, WS 10819,
  gRPC 10820);
- Xray outbounds: `direct`, `to-upstream` (выбранный upstream-протокол на
  основной сервер) и `block`;
- routing: `geosite:category-ru`, `geosite:located-in-ru`,
  `regexp:\.(ru|su|xn--p1ai)$`, `geoip:in-ru`, `geoip:private` → `direct`;
  остальное → `to-upstream`;
- при наличии домена/TLS — nginx + Let’s Encrypt (ACME на 80/tcp) и
  страница-заглушка (`--decoy-site`, `--decoy-title`, `--decoy-description`);
- локальная подписка `<домен>.txt` и `<домен>.b64` (при Reality-only без
  домена — `proxy.txt` и `proxy.b64`); `--subscription` публикует её по HTTPS
  через nginx, `--subscription-only` переопубликовывает существующую;
- состояние хранится отдельно: `/etc/ma-proxy-route-installer/state.env`,
  `route.env` (upstream), `subscription.env`, `tls/`, `decoy-site/`.

Требования:

- для TLS-протоколов (`vision`, `xhttp`, `ws`, `grpc`) и HTTPS-подписки —
  домен route-узла с A-записью на него, открытый `80/tcp` на время ACME;
- для `reality` домен и сертификат не обязательны; если домен не задан,
  TLS/nginx не устанавливаются, а локальная подписка получает имя `proxy.*`;
- параметры upstream: `--upstream-protocol`, `--upstream-host`, `--upstream-port`
  (по умолчанию зависит от протокола), `--upstream-uuid` и параметры выбранного
  протокола (см. таблицу); либо `--upstream-state <state.env>` основного
  сервера — из него берутся `DOMAIN`/`PUBLIC_IP`, порт нужного inbound,
  `FINGERPRINT`, `VLESS_UUID`, `VLESS_PATH`, `GRPC_SERVICE`, `XHTTP_MODE`,
  `REALITY_PUBLIC_KEY`, `REALITY_SHORT_ID`, `REALITY_SNI` (явные флаги имеют
  приоритет);
- firewall (nftables) и проброс портов в контейнер настраиваются на хосте;
  открыть порты выбранных inbound-протоколов, `80/tcp` (ACME) и порт
  подписки, если публикуется HTTPS.

```bash
# на route-01: посмотреть UUID и при необходимости скопировать state на route-02
sudo grep '^VLESS_UUID=' /etc/ma-proxy-installer/state.env
sudo cp /etc/ma-proxy-installer/state.env /root/route-01-state.env  # содержит секреты

# на route-02: только Vision (как раньше)
sudo bash ma-proxy-route-installer.sh \
  --domain route-02.example.com --email me@example.com \
  --upstream-state /root/route-01-state.env

# upstream REALITY (основной сервер слушает Reality на 8446)
sudo bash ma-proxy-route-installer.sh --protocols vision \
  --domain route-02.example.com \
  --upstream-protocol reality --upstream-state /root/route-01-state.env

# upstream XHTTP / WebSocket / gRPC
sudo bash ma-proxy-route-installer.sh --protocols vision \
  --domain route-02.example.com \
  --upstream-protocol xhttp --upstream-state /root/route-01-state.env
sudo bash ma-proxy-route-installer.sh --protocols vision \
  --domain route-02.example.com \
  --upstream-protocol ws --upstream-state /root/route-01-state.env
sudo bash ma-proxy-route-installer.sh --protocols vision \
  --domain route-02.example.com \
  --upstream-protocol grpc --upstream-state /root/route-01-state.env

# все входные протоколы; при необходимости домен можно не указывать для Reality-only
sudo bash ma-proxy-route-installer.sh --protocols all \
  --domain route-02.example.com --upstream-state /root/route-01-state.env

# только REALITY (без сертификата/nginx)
sudo bash ma-proxy-route-installer.sh --protocols reality --reality-sni www.microsoft.com \
  --upstream-host route-01.example.com --upstream-port 8445 \
  --upstream-uuid '<UUID основного сервера>'

# переприменить маршрутизацию и клиентские файлы без переустановки TLS/Xray
sudo bash ma-proxy-route-installer.sh --apply-only

# опубликовать/обновить HTTPS-подписку
sudo bash ma-proxy-route-installer.sh --subscription
# только переопубликовать уже созданную подписку
sudo bash ma-proxy-route-installer.sh --subscription-only
```

Если вход route-узла занимает `443/tcp` (Vision по умолчанию), новая подписка
публикуется на `8443/tcp`; порт можно задать через `--subscription-port`.
Для Reality-only без Vision подписка может использовать `443/tcp`.

Замечания:

- route-установщик предполагает **отдельный контейнер/хост**: он использует
  `/usr/local/etc/xray/config.json` и собственные пути состояния; не запускайте
  его на одном хосте с основным `ma-proxy-installer.sh`.
- после смены upstream-параметров/состава протоколов запустите установщик с
  `--apply-only` (или обычным запуском); `route.env` сохраняет upstream.
- если Xray ругается на `geosite`/`geoip`, обновите geodata:
  `bash <(curl -sL https://github.com/XTLS/Xray-install/raw/main/install-release.sh) update-geodata`;
- для белого списка должен быть разрешён IP именно route-02; «чистый» IP сам по
  себе при белом списке не помогает.

## Внешний nginx-фронт для Incus (`ma-proxy-nginx-front.sh`)

Если `nginx` с SSL стоит во внешнем контейнере, а Xray-протоколы — во
внутреннем Incus-контейнере, конфиги можно сгенерировать интерактивно:

```bash
sudo bash ma-proxy-nginx-front.sh
```

Сначала скрипт предлагает выбрать тип домена:

1. **Обычный домен (`--mode site`)** — HTTP/HTTPS-сайт или веб-приложение
   во внутреннем Incus-контейнере. Внешний nginx терминирует SSL и проксирует
   HTTP на `http://<inner-ip>:<inner-http-port>` (по умолчанию `:80`).
   `stream`-порты не настраиваются. В конфиг добавляются WebSocket/Upgrade,
   `X-Forwarded-*`, таймауты 60s и `client_max_body_size 50m`. Внутренний
   трафик между контейнерами идёт по обычному HTTP без SSL — это нормально,
   поскольку оба контейнера находятся в одной доверенной внутренней сети.
2. **Домен для VPN-протоколов (`--mode vpn`)** — внешний nginx делает
   L4-проброс TCP-портов Xray через `stream` (TLS остаётся end-to-end с Xray
   внутри контейнера) и при желании настраивает HTTPS-сайт: HTTP-заглушку
   проксирует на внутренний HTTP `:80`, а HTTPS-подписку `/s/` — на
   внутренний HTTPS-порт подписки (по умолчанию `443`). Для `/s/`
   проверка сертификата внутреннего nginx включена по умолчанию; отключить
   можно флагом `--insecure-inner-ssl` (если внутренний сертификат
   самоподписанный/недоверенный).

VPN-протоколы **нельзя** проксировать как обычный HTTP на внутренний `:80`:
их TLS-поток должен проходить до Xray без расшифровки на внешнем nginx,
поэтому для режима `vpn` используются `stream`-порты `8444–8452`.

Исключение — **WebSocket/gRPC/XHTTP за nginx с TLS-терминацией**: их можно
запустить в route-контейнере без TLS (`ma-proxy-route-installer.sh
--external-tls`) и проксировать с внешнего nginx через HTTP/2/WebSocket.
Для этого в `--mode vpn` доступны флаги `--ws-path`, `--ws-port`,
`--grpc-service`, `--grpc-port`, `--xhttp-path`, `--xhttp-port`,
`--xhttp-mode` (см. раздел о внешнем TLS выше). Vision/TLS так
проксировать нельзя.

Дополнительно скрипт спросит:

- публичный домен (например `route-01.web-zapravka.ru`);
- IP/hostname внутреннего контейнера;
- для VPN-режима — TCP-порты `stream` (по умолчанию `8444–8452`),
  UDP-порт Hysteria2 (`9443`, можно отключить) и нужно ли настраивать
  HTTP-заглушку/HTTPS-подписку;
- если стандартный сертификат
  `/etc/letsencrypt/live/<домен>/fullchain.pem` уже есть, он используется
  автоматически без вопросов о путях; если его нет — скрипт предложит
  выпустить сертификат через Let's Encrypt/certbot (при необходимости —
  установить пакет `certbot` через `apt-get`). Свои пути можно задать
  через `--cert`/`--key`.

Что создаётся:

- `/etc/nginx/stream.d/<домен>.conf` — блоки `server` для TCP-портов
  (и UDP Hysteria2), передающие трафик на `<inner-ip>:<port>` без
  расшифровки TLS;
- `/etc/nginx/sites-available/<домен>.conf` и symlink в `sites-enabled` —
  HTTP→HTTPS, заглушка через внутренний nginx и `/s/` через HTTPS к
  внутреннему nginx;
- при отсутствии `stream` в `/etc/nginx/nginx.conf` туда добавляется
  `stream { include /etc/nginx/stream.d/*.conf; }`.

Перед перезагрузкой выполняется `nginx -t`; при ошибке изменения
откатываются. Есть `--dry-run` (только показать конфиги), `--yes` и флаги
`--domain`, `--inner-ip`, `--ports`, `--udp-port`, `--http-port`,
`--subscription-port`, `--cert`, `--key`, `--no-http`, `--no-subscription`,
`--no-udp`, `--ws-path`, `--ws-port`, `--grpc-service`, `--grpc-port`,
`--xhttp-path`, `--xhttp-port`, `--xhttp-mode`, `--route-state` — подробности
в `--help`.

Если `nginx` отсутствует, скрипт предложит установить `nginx` и
`libnginx-mod-stream` через `apt-get` (для неинтерактивного запуска — с `--yes`).
Если `stream` в nginx собран как динамический модуль и не
подключён, скрипт также предложит установить `libnginx-mod-stream` через `apt-get`
(и при необходимости подключит модуль). Для выпуска сертификата через встроенный сценарий нужны
доступный снаружи `80/tcp`, корректная A-запись домена и согласие на
установку `certbot` (если его нет). Если сертификат лежит не в контейнере,
а на хосте, смонтируйте его в контейнер или укажите реальные пути
`--cert`/`--key`. Если в
`nginx.conf` уже есть собственный блок `stream {}`, скрипт остановится и
попросит вручную добавить в него `include /etc/nginx/stream.d/*.conf;`.
Порты `80/443` в stream не включаются — они остаются HTTP/HTTPS-сайту.

## Безопасность

- Ссылки, QR, `/etc/ma-proxy-installer/state.env`, подписка и URL подписки —
  секреты.
- Каталог `/root/ma-proxy-client` должен оставаться `0700`, файлы — `0600`.
- Не помещайте клиентские файлы в публичный веб-каталог.
- Firewall (nftables) и проброс портов настраиваются отдельно; скрипт их не меняет.
- Установленные из GitHub Xray/Hysteria/sing-box/Mieru/Caddy не входят в
  `unattended-upgrades`; обновляйте их вручную.
- `--dry-run` не устанавливает пакеты: для него нужны уже доступные `jq`,
  `curl`, `openssl`.

## Проверка

- 18.12.2026 на чистом Debian 13 (x86_64) выполнена установка
  `ma-proxy-installer.sh --domain route-01.example.com --protocols all --yes --subscription`:
  Let's Encrypt, все доступные на тот момент 10 протоколов, systemd-сервисы и подписка.
- Реальные клиентские подключения проверены для Trojan, Vision, XHTTP,
  WebSocket, gRPC, AnyTLS, NaiveProxy и Hysteria2: клиент через SOCKS
  обратился к `https://api.ipify.org` и получил IP сервера. Mieru проверена
  по активному сервису и слушающему порту; SSH — вход и проброс, без полного
  SOCKS-теста.
- Подписка проверена с внешнего хоста (тогда использовался URL `proxy.b64`,
  сейчас канонический — `<domain>.b64`): возвращает 200 и совпадает
  с локальным файлом, неверный токен — 404, после ротации старый URL — 404,
  новый — 200.
- Проверено сохранение порта Mieru в state, отказ менять порт без `--force`,
  перенастройка `MIERU_PORT=9444`, возврат на 8444 и обновление подписки.
- `bash -n` для `ma-proxy-installer.sh` проходит.
- 23.12.2026: route-установщик проверен dry-run для всех upstream-протоколов
  (`vision`, `reality`, `xhttp`, `ws`, `grpc`) с `--upstream-state` основного
  сервера; конфиги проверены `xray run -test` (Xray 26.12.22, современный
  VLESS outbound `settings` с автоматическим fallback на `settings.vnext`).
- 22.12.2026 локально проверены `--dry-run --protocols all` (11 протоколов,
  включая `reality`) и `--no-domain --protocols reality`; конфиги Xray
  проверены `xray run -test` (Xray 26.11.9), REALITY handshake проверен
  локальным Xray-клиентом через SOCKS5.

## Файлы

- [`ma-proxy-installer.sh`](./ma-proxy-installer.sh) — установка proxy-протоколов,
  клиентских файлов и подписки.
- [`ma-proxy-route-installer.sh`](./ma-proxy-route-installer.sh) — входной
  узел-маршрутизатор: VLESS+TLS+Vision, сертификат/nginx, outbound на
  основной сервер, routing RU → direct, клиентские файлы и подписка.
- [`ma-proxy-nginx-front.sh`](./ma-proxy-nginx-front.sh) — интерактивная
  настройка внешнего nginx перед Incus-контейнером: stream-проброс портов,
  HTTPS-сайт и подписка.
- [`protocols-comparison.md`](./protocols-comparison.md) — сравнение протоколов.
- [`LICENSE`](./LICENSE) — GNU GPL v3.0.
- [`CHANGELOG.md`](./CHANGELOG.md) — история изменений.
- [`SECURITY.md`](./SECURITY.md) — как приватно сообщить об уязвимости.
- [`CONTRIBUTING.md`](./CONTRIBUTING.md) — правила участия и проверки.
