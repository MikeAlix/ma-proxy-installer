# Changelog

## 1.5.0 — 2026-12-23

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
