# Changelog

## 1.5.7 — 2026-12-24

- Добавлен самодостаточный общий установщик `ma-proxy-bridge-installer.sh`
  с тремя этапами: upstream route-02, route-01 и nginx-прокси.
  Внутрь упакованы текущие `ma-proxy-installer.sh`,
  `ma-proxy-route-installer.sh` и `ma-proxy-nginx-front.sh`.
- Между этапами сохраняются handoff-файлы в `/root/ma-proxy-handoff/`:
  `route-02.env`/`route-02-info.txt` (VLESS_UUID, VLESS_PATH, порты и
  параметры протоколов), `route-01.env`/`route-01-info.txt`,
  `nginx-external-tls.env` и `client/` со ссылками/QR/JSON.
- Этап 2 поддерживает `--route-mode external` (TLS на внешнем nginx) и
  `--route-mode direct` (nginx+SSL в route-01, порты 80/443 пробрасываются
  вручную, этап 3 не нужен).
- Этап 3 поддерживает `--proxy-mode external` (TLS-терминация + HTTP-прокси
  WS/gRPC/XHTTP) и `--proxy-mode stream` (L4-проброс портов в route-01);
  после настройки клиентские файлы копируются в `/root/ma-proxy-client`
  nginx-прокси-контейнера.
- `ma-proxy-bridge-installer.sh` 1.0.1 (исправления логики и безопасности):
  порты `ROUTE_ENTRY_PORTS` теперь через запятую (совместимо с `--ports`
  nginx-фронта); `route-02.env` экспортируется фильтрованным (только
  upstream-поля, без приватных ключей/паролей); из handoff route-01 убран
  полный `route-01-state.env`; проверяется совместимость `--proxy-mode` с
  `ROUTE_EXTERNAL_TLS`; готовый ключ в прокси-контейнере проверяется до и
  после настройки nginx (при отсутствии — ошибка); добавлен `--inner-ip`;
  поддержаны `--stage N --help` и `--dry-run` без записи handoff.

## 1.5.6 — 2026-12-24

- README: добавлен раздел «Как получить `VLESS_UUID` и WebSocket path» —
  где брать `VLESS_UUID` основного сервера, `WS_PATH` route-узла для
  входа/nginx и `VLESS_PATH` основного сервера для upstream-outbound,
  включая старые пути `/etc/vpn-installer/state.env` и резервное чтение
  из конфига Xray.

## 1.5.5 — 2026-12-23

- `ma-proxy-route-installer.sh`: автоматический выбор upstream-протокола
  из `state.env` основного сервера. Читается `INSTALLED`; при отсутствии
  явного `--upstream-protocol` выбирается первый установленный протокол
  в порядке `vision → reality → ws → grpc → xhttp`. Все параметры
  выбранного outbound (`DOMAIN`, порт, UUID, fingerprint, path,
  `GRPC_SERVICE`, XHTTP mode, Reality pbk/sid/SNI) заполняются из state.
- Добавлен `--upstream-auto` (принудительный автовыбор даже при наличии
  сохранённого `route.env`), а также автоматический поиск `state.env`
  основного сервера в типичных путях; найденный путь подставляется как
  значение по умолчанию/используется в неинтерактивном режиме.
- Явный `--upstream-protocol` и явные upstream-флаги по-прежнему имеют
  приоритет.

## 1.5.4 — 2026-12-23

- `ma-proxy-route-installer.sh` в режиме `--external-tls` теперь сам
  записывает `nginx-external-tls.env` в state-каталог и клиентский каталог
  (домен, список входных протоколов, WS/XHTTP пути и порты,
  gRPC serviceName/порт, XHTTP mode, PUBLIC_PORT).
- `ma-proxy-nginx-front.sh` получил `--route-state <file>`: читает этот
  файл и автоматически настраивает WebSocket/gRPC/XHTTP (пути, порты,
  serviceName, mode), а также подставляет домен. Без файла доступны
  прежние ручные флаги и интерактивные вопросы. Если state.env или
  `nginx-external-tls.env` лежит по стандартному пути, он находится
  автоматически.

## 1.5.3 — 2026-12-23

- `ma-proxy-route-installer.sh` получил режим `--external-tls` для внешнего
  TLS-терминатора (nginx-прокси): входные `xhttp`, `ws`, `grpc` работают
  внутри route-контейнера без TLS, без сертификата, nginx и certbot;
  клиентские ссылки/конфиги используют домен и `--public-port` (по
  умолчанию 443) с `security=tls`. В интерактивном режиме при отказе от
  локального SSL можно выбрать этот вариант. Для одновременного xhttp+ws
  WebSocket получает отдельный path `VLESS_PATH + /ws`.
- `ma-proxy-nginx-front.sh` научился терминировать TLS и проксировать
  внутренние Xray WebSocket/gRPC/XHTTP: флаги `--ws-path/--ws-port`,
  `--grpc-service/--grpc-port`,
  `--xhttp-path/--xhttp-port/--xhttp-mode` (и соответствующие интерактивные
  вопросы в VPN-режиме).

## 1.5.2 — 2026-12-23

- `ma-proxy-route-installer.sh` теперь интерактивный при запуске без
  аргументов: спрашивает недостающие upstream-параметры, путь к
  `state.env` основного сервера (или ручной ввод), входные протоколы,
  домен и protocol-specific поля (REALITY pbk/sid, XHTTP/WS path,
  gRPC serviceName). Поведение при передаче флагов/`--yes` и
  `--apply-only` сохранено неинтерактивным.
- В подсказках для `VLESS_UUID` добавлено уточнение, что UUID нужно брать
  на основном (зарубежном) сервере командой
  `sudo grep '^VLESS_UUID=' /etc/ma-proxy-installer/state.env`.
- Подсказка для `VLESS_UUID` теперь ищет `state.env` и по новому, и по
  старому пути через
  `sudo find /etc -maxdepth 3 -name state.env -exec grep -H '^VLESS_UUID=' {} +`.
- Добавлен выбор установки SSL: интерактивный вопрос, `--no-ssl` (SSL уже
  на внешнем proxy-контейнере; используются файлы из
  `/etc/ma-proxy-route-installer/tls/` или `--tls-cert`/`--tls-key`,
  nginx/certbot и локальная публикация подписки не запускаются) и `--ssl`
  для явного включения локальной установки.

## 1.5.0 — 2026-12-23

- `ma-proxy-nginx-front.sh` получил выбор режима в начале работы:
  `--mode site` (обычный HTTP/HTTPS-домен → внутренний контейнер по HTTP :80,
  без `stream`; добавлены WebSocket/Upgrade, `X-Forwarded-*`, таймауты и
  `client_max_body_size 50m`) и `--mode vpn` (L4 `stream` для Xray-портов +
  опциональная заглушка/подписка). Для `/s/` проверка сертификата внутреннего
  nginx включена по умолчанию, `--insecure-inner-ssl` её отключает.
- Добавлен интерактивный скрипт `ma-proxy-nginx-front.sh` для внешнего
  nginx-фронта перед Incus-контейнером с Xray:
  - TCP `stream`-проброс портов протоколов (по умолчанию `8444–8452`);
  - опциональный UDP-проброс Hysteria2 (`9443`);
  - HTTP/HTTPS-сайт домена с проксированием заглушки и HTTPS-подписки `/s/`;
  - автоматическое добавление `stream { include /etc/nginx/stream.d/*.conf; }`
    в `nginx.conf`, резервное копирование и откат при ошибке `nginx -t`.
  - если сертификата нет, предлагает выпустить его через Let's Encrypt
    (certbot + временный ACME HTTP-сайт; при необходимости ставит пакет
    `certbot` через apt-get после подтверждения).
  - при динамическом `stream`-модуле nginx проверяет его фактическое
    подключение и предлагает установить `libnginx-mod-stream` (а не только
    смотрит на флаг сборки `nginx -V`).
  - если стандартный сертификат уже существует, пути к нему больше не
    запрашиваются; при ручном вводе неверного пути скрипт просит ввести
    его повторно, а не завершает работу.
  - исправлен разбор интерактивных ответов `y/n` (локальная переменная
    функции больше не перекрывает переменную вызывающего кода).
  - для stream-портов добавляются IPv6-listeners (`listen [::]:PORT`), если
    в системе доступен IPv6; в HTTPS-сайте добавлен HSTS.

## 1.4.0 — 2026-12-23

- Route-установщик: добавлен выбор upstream-протокола
  `--upstream-protocol vision|reality|xhttp|ws|grpc`.
  - `vision` — VLESS+TLS+Vision (по умолчанию, порт 8445);
  - `reality` — VLESS+REALITY+Vision (8446; публичный ключ, shortId, SNI);
  - `xhttp` — VLESS+TLS+XHTTP (8448; path, mode);
  - `ws` — VLESS+TLS+WebSocket (8451; path);
  - `grpc` — VLESS+TLS+gRPC (8452; serviceName).
- `--upstream-state` читает параметры всех этих inbound-протоколов из
  `state.env` основного сервера; явные `--upstream-*` флаги имеют приоритет.
  Параметры upstream сохраняются в `route.env`; при смене типа upstream
  protocol-specific поля, не заданные явно, сбрасываются на значения по
  умолчанию.
- Xray-конфиг route-узла поддерживает современный «плоский» VLESS outbound
  (Xray 26.12+) с автоматическим fallback на `settings.vnext` для старых
  версий Xray.

## 1.3.1 — 2026-12-22

- `ma-proxy-installer.sh` можно подключать как библиотеку (защита запуска
  `main` при sourced-режиме); имя deploy-hook TLS вынесено в `TLS_HOOK_NAME`.
- `route-02-setup.sh` переименован в `ma-proxy-route-installer.sh` и стал
  полностью автономным: он не требует основного `ma-proxy-installer.sh` и не
  устанавливает SSH/firewall/лишние протоколы. Внутри остаются только
  зависимости, Xray, nginx/certbot (если нужны TLS/подписка), клиентские
  файлы и подписка.
- Route-установщик поддерживает входные протоколы `vision`, `reality`,
  `xhttp`, `ws`, `grpc`; Trojan TLS не входит. Для `reality` домен и
  сертификат не обязательны; TLS-протоколы и HTTPS-подписка требуют домен.
- Добавлены генерация клиентских файлов/подписки для всех входных
  протоколов, публикация подписки по HTTPS, сохранение upstream в
  `route.env`, автоматический выбор `8443/tcp` для подписки при входе на
  `443/tcp`.

## 1.3.0 — 2026-12-22

- Проект переименован в **MA Proxy Installer**: скрипт `ma-proxy-installer.sh`,
  состояние `/etc/ma-proxy-installer`, клиентские файлы
  `/root/ma-proxy-client`, ключи `proxy-keys.txt`.
- Полностью удалена настройка UFW и пакеты `ufw`/`iptables`; firewall
  (nftables) и открытие портов настраиваются отдельно на хосте.
- Добавлен протокол `reality` — VLESS + REALITY + Vision на TCP 8446,
  без собственного домена и сертификата.
- Hysteria2 по умолчанию переведена с UDP 443 на UDP 9443.
- Добавлены `--check`, `--repair`, `--migrate`, `--mieru-update`/`--refresh`.
- Подписка хранится и публикуется под именем домена
  (`<домен>.txt`/`<домен>.b64`); старые `proxy.*` оставлены псевдонимами.
- Mieru при наличии домена использует `domainName` и домен в `mierus://`.
- Добавлена кастомизация заглушки: `--decoy-site`, `--decoy-title`,
  `--decoy-description`; стандартная страница больше не называется «Notes».
- Добавлены имена узлов (`--name`), интерактивный запрос имени, IPv6
  dual-stack с проверками, ожидание apt-lock и пакет `unzip`.
- Исправлены YAML-кавычки Hysteria2, порт подписки при Hysteria2 на UDP,
  определение доменных имён подписки.

## 1.2.0

- Предыдущая версия установщика: базовые proxy-протоколы, TLS/Let's Encrypt,
  HTTPS-подписка, dry-run, повторный запуск и резервное копирование.
