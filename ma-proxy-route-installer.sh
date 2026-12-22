#!/usr/bin/env bash
# =============================================================================
#  ma-proxy-route-installer.sh — входной узел-маршрутизатор MA Proxy.
#
#  Сценарий:
#      клиент -> этот узел (VLESS+TLS+Vision, TCP 443/tcp)
#                 |-- RU-домены/IP -> direct (выход через IP этого узла)
#                 `-- всё остальное -> VLESS+TLS+Vision на основной сервер
#
#  Установщик использует общие функции ma-proxy-installer.sh (он должен лежать
#  рядом или быть задан MA_PROXY_INSTALLER=/path), но не устанавливает SSH,
#  не настраивает firewall/систему и не ставит лишние протоколы.
#  Он умеет: выпустить сертификат/поднять nginx при необходимости, установить
#  Xray с нужным входом, настроить маршрутизацию на следующий сервер и
#  сгенерировать клиентские файлы/локальную подписку, а по флагу — опубликовать
#  её по HTTPS.
#
#  Примеры:
#    sudo bash ma-proxy-route-installer.sh \
#      --domain route-02.example.com --email me@example.com \
#      --upstream-state /root/route-01-state.env
#
#    # только переприменить outbound/routing и клиентские файлы
#    sudo bash ma-proxy-route-installer.sh --apply-only
#
#    # опубликовать/обновить HTTPS-подписку
#    sudo bash ma-proxy-route-installer.sh --subscription
# =============================================================================

set -Eeuo pipefail
umask 077

ROUTE_VERSION="1.0.0"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
MA_PROXY_INSTALLER="${MA_PROXY_INSTALLER:-$SCRIPT_DIR/ma-proxy-installer.sh}"
if [[ ! -f "$MA_PROXY_INSTALLER" ]]; then
  printf '[x] Не найден ma-proxy-installer.sh (положите рядом с этим скриптом или задайте MA_PROXY_INSTALLER=/path)\n' >&2
  exit 1
fi
# shellcheck source=ma-proxy-installer.sh
. "$MA_PROXY_INSTALLER"

# ------------------------------ отдельные пути route-узла --------------------
# Route-узел живёт в отдельном контейнере/на отдельном хосте и не должен
# пересекаться с файлами основного установщика.
STATE_DIR="/etc/ma-proxy-route-installer"
STATE_FILE="${STATE_DIR}/state.env"
ROUTE_STATE="${STATE_DIR}/route.env"
SUB_STATE="${STATE_DIR}/subscription.env"
TLS_DIR="${STATE_DIR}/tls"
CERT_HOOK="${STATE_DIR}/cert-deploy.sh"
TLS_HOOK_NAME="ma-proxy-route-tls"
CLIENT_DIR="/root/ma-proxy-route-client"
BACKUP_DIR="/root/ma-proxy-route-backups"
DECOY_ROOT="/var/www/ma-proxy-route-decoy"
ACME_ROOT="/var/www/ma-proxy-route-letsencrypt"
NGINX_SITE="/etc/nginx/sites-available/ma-proxy-route-decoy"
NGINX_LINK="/etc/nginx/sites-enabled/ma-proxy-route-decoy"
SUB_WEBROOT="/var/www/ma-proxy-route-subscription"
NGINX_SUB_SITE="/etc/nginx/sites-available/ma-proxy-route-subscription"
NGINX_SUB_LINK="/etc/nginx/sites-enabled/ma-proxy-route-subscription"

# Пока поддерживается только VLESS+TLS+Vision как вход.
ROUTE_PROTOCOLS=(vision)
ROUTE_SELECTED=(vision)
ALL_PROTOCOLS=(vision)
TLS_PROTOCOLS=(vision)
DOMAINLESS_PROTOCOLS=()
PORT_VARS=(VISION_PORT NGINX_HTTP_PORT)

# ------------------------------ параметры route -------------------------------
UPSTREAM_HOST=""
UPSTREAM_PORT=""
UPSTREAM_UUID=""
UPSTREAM_FLOW="xtls-rprx-vision"
UPSTREAM_SNI=""
UPSTREAM_FP="firefox"
UPSTREAM_STATE=""
UPSTREAM_HOST_ARG=""
UPSTREAM_PORT_ARG=""
UPSTREAM_UUID_ARG=""
UPSTREAM_FLOW_ARG=""
UPSTREAM_SNI_ARG=""
UPSTREAM_FP_ARG=""
UPSTREAM_STATE_ARG=""
LISTEN_PORT_ARG=""
APPLY_ONLY=0

route_usage() {
  cat <<'EOF'
ma-proxy-route-installer.sh — входной узел VLESS+TLS+Vision с маршрутизацией:
  RU-домены/IP -> direct, остальное -> VLESS+TLS на следующий сервер.
  Debian 13, root. Использует функции ma-proxy-installer.sh.

Опции:
  --domain <d>              Домен этого route-узла (A-запись на его VPS; LE-сертификат)
  --email <e>               Email для Let's Encrypt (необязательно)
  --listen-port <n>         Порт входа VLESS+TLS+Vision (по умолчанию 443)
  --protocols <list>        Пока только vision (можно не указывать)
  --upstream-host <h>       Адрес основного сервера (route-01)
  --upstream-port <n>       Порт VLESS+TLS+Vision на основном сервере (по умолчанию 8445)
  --upstream-uuid <uuid>    VLESS_UUID основного сервера
  --upstream-state <file>   state.env основного сервера (возьмёт UUID, домен/IP,
                            порт Vision и fingerprint; явные флаги имеют приоритет)
  --upstream-flow <f>       flow VLESS на основном сервере (по умолчанию xtls-rprx-vision;
                            "none" — без flow)
  --upstream-sni <h>        SNI/TLS serverName основного сервера (по умолчанию = host)
  --upstream-fp <fp>        fingerprint для TLS к основному серверу (по умолчанию firefox)
  --apply-only              Не устанавливать/не менять TLS и Xray: только
                            переприменить маршрутизацию и клиентские файлы
  --subscription            Опубликовать локальную подписку по HTTPS (nginx)
  --subscription-only       Только опубликовать уже существующую подписку
  --subscription-port <n>   HTTPS-порт подписки (по умолчанию 443)
  --rotate-subscription-token  Сменить токен подписки (старый URL перестанет работать)
  --no-subscription-republish  Не переопубликовывать подписку при обычном запуске
  --skip-dns-check          Не проверять A-запись домена
  --public-ip <ip>          Явно задать внешний IPv4
  --ipv6 / --no-ipv6        Dual-stack слушатели / только IPv4
  --decoy-site <dir>        Свой каталог сайта-заглушки (index.html обязателен)
  --decoy-title <text>      Заголовок сгенерированной заглушки
  --decoy-description <text> Описание сгенерированной заглушки
  --name <proto>=<name>|--name <name>  Имя узла во фрагменте ссылки
  --dry-run                 Сгенерировать файлы во временном каталоге без установки
  --yes, -y                 Не спрашивать подтверждений
  --no-print-secrets        Не печатать proxy-keys.txt в stdout
  -h, --help                Эта справка
  --version                 Версия

Требуется: домен route-узла с A-записью на него; открытый 80/tcp для ACME;
открытый порт входа (по умолчанию 443/tcp); для публикации подписки — также
HTTPS-порт подписки (по умолчанию 443/tcp). Firewall (nftables) и проброс
портов в контейнер настраиваются отдельно на хосте.
EOF
}

usage() { route_usage; }

parse_route_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --domain)            [[ $# -ge 2 ]] || die "--domain требует значение"; DOMAIN_ARG="$2"; shift 2 ;;
      --domain=*)          DOMAIN_ARG="${1#*=}"; shift ;;
      --email)             [[ $# -ge 2 ]] || die "--email требует значение"; EMAIL_ARG="$2"; shift 2 ;;
      --email=*)           EMAIL_ARG="${1#*=}"; shift ;;
      --listen-port)       [[ $# -ge 2 ]] || die "--listen-port требует значение"; LISTEN_PORT_ARG="$2"; shift 2 ;;
      --listen-port=*)     LISTEN_PORT_ARG="${1#*=}"; shift ;;
      --protocols)         [[ $# -ge 2 ]] || die "--protocols требует значение"; PROTOCOLS_ARG="$2"; shift 2 ;;
      --protocols=*)       PROTOCOLS_ARG="${1#*=}"; shift ;;
      --upstream-host)     [[ $# -ge 2 ]] || die "--upstream-host требует значение"; UPSTREAM_HOST_ARG="$2"; shift 2 ;;
      --upstream-host=*)   UPSTREAM_HOST_ARG="${1#*=}"; shift ;;
      --upstream-port)     [[ $# -ge 2 ]] || die "--upstream-port требует значение"; UPSTREAM_PORT_ARG="$2"; shift 2 ;;
      --upstream-port=*)   UPSTREAM_PORT_ARG="${1#*=}"; shift ;;
      --upstream-uuid)     [[ $# -ge 2 ]] || die "--upstream-uuid требует значение"; UPSTREAM_UUID_ARG="$2"; shift 2 ;;
      --upstream-uuid=*)   UPSTREAM_UUID_ARG="${1#*=}"; shift ;;
      --upstream-flow)     [[ $# -ge 2 ]] || die "--upstream-flow требует значение"; UPSTREAM_FLOW_ARG="$2"; shift 2 ;;
      --upstream-flow=*)   UPSTREAM_FLOW_ARG="${1#*=}"; shift ;;
      --upstream-sni)      [[ $# -ge 2 ]] || die "--upstream-sni требует значение"; UPSTREAM_SNI_ARG="$2"; shift 2 ;;
      --upstream-sni=*)    UPSTREAM_SNI_ARG="${1#*=}"; shift ;;
      --upstream-fp)       [[ $# -ge 2 ]] || die "--upstream-fp требует значение"; UPSTREAM_FP_ARG="$2"; shift 2 ;;
      --upstream-fp=*)     UPSTREAM_FP_ARG="${1#*=}"; shift ;;
      --upstream-state)    [[ $# -ge 2 ]] || die "--upstream-state требует значение"; UPSTREAM_STATE_ARG="$2"; shift 2 ;;
      --upstream-state=*)  UPSTREAM_STATE_ARG="${1#*=}"; shift ;;
      --apply-only)        APPLY_ONLY=1; shift ;;
      --subscription)      PUBLISH_SUBSCRIPTION=1; shift ;;
      --subscription-only) SUBSCRIPTION_ONLY=1; shift ;;
      --subscription-port) [[ $# -ge 2 ]] || die "--subscription-port требует значение"; SUB_PORT_ARG="$2"; shift 2 ;;
      --subscription-port=*) SUB_PORT_ARG="${1#*=}"; shift ;;
      --rotate-subscription-token) ROTATE_SUBSCRIPTION_TOKEN=1; PUBLISH_SUBSCRIPTION=1; shift ;;
      --no-subscription-republish) NO_REPUBLISH_SUB=1; shift ;;
      --skip-dns-check)    SKIP_DNS_CHECK=1; shift ;;
      --public-ip)         [[ $# -ge 2 ]] || die "--public-ip требует значение"; PUBLIC_IP_ARG="$2"; shift 2 ;;
      --public-ip=*)       PUBLIC_IP_ARG="${1#*=}"; shift ;;
      --ipv6)              IPV6_MODE=on; shift ;;
      --no-ipv6)           IPV6_MODE=off; shift ;;
      --decoy-site)        [[ $# -ge 2 ]] || die "--decoy-site требует каталог"; DECOY_SITE_ARG="$2"; shift 2 ;;
      --decoy-site=*)      DECOY_SITE_ARG="${1#*=}"; shift ;;
      --decoy-title)       [[ $# -ge 2 ]] || die "--decoy-title требует значение"; DECOY_TITLE_ARG="$2"; shift 2 ;;
      --decoy-title=*)     DECOY_TITLE_ARG="${1#*=}"; shift ;;
      --decoy-description) [[ $# -ge 2 ]] || die "--decoy-description требует значение"; DECOY_DESCRIPTION_ARG="$2"; shift 2 ;;
      --decoy-description=*) DECOY_DESCRIPTION_ARG="${1#*=}"; shift ;;
      --name)              [[ $# -ge 2 ]] || die "--name требует значение (протокол=имя или имя)"; add_node_name "$2"; shift 2 ;;
      --name=*)            add_node_name "${1#*=}"; shift ;;
      --dry-run)           DRY_RUN=1; shift ;;
      --yes|-y)            ASSUME_YES=1; shift ;;
      --no-print-secrets)  PRINT_SECRETS=0; shift ;;
      -h|--help)           route_usage; exit 0 ;;
      --version)           printf 'ma-proxy-route-installer %s (library %s)\n' "$ROUTE_VERSION" "$SCRIPT_VERSION"; exit 0 ;;
      *)                   die "Неизвестный аргумент: $1 (см. --help)" ;;
    esac
  done
}

validate_route_args() {
  local p
  local -a plist=()
  if [[ -n "${PROTOCOLS_ARG:-}" ]]; then
    IFS=',' read -r -a plist <<< "$PROTOCOLS_ARG"
    for p in "${plist[@]}"; do
      case "$p" in
        vision|all) ;;
        *) die "В route-установщике пока поддерживается только vision (получено: ${p})" ;;
      esac
    done
  fi
  if [[ -n "$LISTEN_PORT_ARG" ]]; then
    [[ "$LISTEN_PORT_ARG" =~ ^[0-9]+$ ]] || die "Некорректный --listen-port: $LISTEN_PORT_ARG"
    (( 10#$LISTEN_PORT_ARG >= 1 && 10#$LISTEN_PORT_ARG <= 65535 )) \
      || die "Порт --listen-port вне диапазона 1..65535"
    LISTEN_PORT_ARG=$((10#$LISTEN_PORT_ARG))
    PORT_ENV_OVERRIDES[VISION_PORT]="$LISTEN_PORT_ARG"
  fi
  if [[ -n "$UPSTREAM_PORT_ARG" ]]; then
    [[ "$UPSTREAM_PORT_ARG" =~ ^[0-9]+$ ]] || die "Некорректный --upstream-port: $UPSTREAM_PORT_ARG"
    (( 10#$UPSTREAM_PORT_ARG >= 1 && 10#$UPSTREAM_PORT_ARG <= 65535 )) \
      || die "Порт --upstream-port вне диапазона 1..65535"
    UPSTREAM_PORT_ARG=$((10#$UPSTREAM_PORT_ARG))
  fi
}

# Читает state.env основного сервера в отдельные переменные (без выполнения
# чего-либо ещё). Старые state-файлы могут не содержать части полей.
route_read_upstream_state() {
  local f="$1"
  local -a vals=()
  [[ -f "$f" ]] || die "Нет файла состояния основного сервера: $f"
  mapfile -t vals < <(
    unset DOMAIN PUBLIC_IP VISION_PORT FINGERPRINT VLESS_UUID
    set +u
    # shellcheck disable=SC1090
    . "$f" >/dev/null 2>&1 || true
    printf '%s\n' "${DOMAIN:-}" "${PUBLIC_IP:-}" "${VISION_PORT:-}" "${FINGERPRINT:-}" "${VLESS_UUID:-}"
  )
  UPS_DOMAIN="${vals[0]:-}"
  UPS_IP="${vals[1]:-}"
  UPS_PORT="${vals[2]:-}"
  UPS_FP="${vals[3]:-}"
  UPS_UUID="${vals[4]:-}"
}

route_load_config() {
  # Перед load_state: для нового route-узла порт Vision по умолчанию 443.
  # Если VISION_PORT задан в окружении или через --listen-port — он в PORT_ENV_OVERRIDES.
  if [[ -z "${PORT_ENV_OVERRIDES[VISION_PORT]:-}" ]]; then
    VISION_PORT=443
  fi
  load_state

  if [[ -f "$ROUTE_STATE" ]]; then
    # shellcheck disable=SC1090
    . "$ROUTE_STATE"
  fi

  # Значения по умолчанию, если route.env ещё нет.
  UPSTREAM_HOST="${UPSTREAM_HOST:-}"
  UPSTREAM_PORT="${UPSTREAM_PORT:-}"
  UPSTREAM_UUID="${UPSTREAM_UUID:-}"
  UPSTREAM_FLOW="${UPSTREAM_FLOW-xtls-rprx-vision}"
  UPSTREAM_SNI="${UPSTREAM_SNI:-}"
  UPSTREAM_FP="${UPSTREAM_FP:-firefox}"

  # Явные CLI-аргументы имеют приоритет над state/route.env.
  if [[ -n "$DOMAIN_ARG" ]]; then DOMAIN="$DOMAIN_ARG"; fi
  if [[ -n "$EMAIL_ARG" ]]; then EMAIL="$EMAIL_ARG"; fi
  if [[ -n "$UPSTREAM_HOST_ARG" ]]; then UPSTREAM_HOST="$UPSTREAM_HOST_ARG"; fi
  if [[ -n "$UPSTREAM_PORT_ARG" ]]; then UPSTREAM_PORT="$UPSTREAM_PORT_ARG"; fi
  if [[ -n "$UPSTREAM_UUID_ARG" ]]; then UPSTREAM_UUID="$UPSTREAM_UUID_ARG"; fi
  if [[ -n "$UPSTREAM_FLOW_ARG" ]]; then
    if [[ "$UPSTREAM_FLOW_ARG" == "none" ]]; then UPSTREAM_FLOW=""; else UPSTREAM_FLOW="$UPSTREAM_FLOW_ARG"; fi
  fi
  if [[ -n "$UPSTREAM_SNI_ARG" ]]; then UPSTREAM_SNI="$UPSTREAM_SNI_ARG"; fi
  if [[ -n "$UPSTREAM_FP_ARG" ]]; then UPSTREAM_FP="$UPSTREAM_FP_ARG"; fi

  # --upstream-state: удобно взять параметры основного сервера из его state.env.
  if [[ -n "$UPSTREAM_STATE_ARG" ]]; then
    route_read_upstream_state "$UPSTREAM_STATE_ARG"
    if [[ -z "$UPSTREAM_HOST_ARG" ]]; then
      if [[ -n "$UPS_DOMAIN" ]]; then UPSTREAM_HOST="$UPS_DOMAIN"; elif [[ -n "$UPS_IP" ]]; then UPSTREAM_HOST="$UPS_IP"; fi
    fi
    if [[ -z "$UPSTREAM_PORT_ARG" && -n "$UPS_PORT" ]]; then UPSTREAM_PORT="$UPS_PORT"; fi
    if [[ -z "$UPSTREAM_UUID_ARG" && -n "$UPS_UUID" ]]; then UPSTREAM_UUID="$UPS_UUID"; fi
    if [[ -z "$UPSTREAM_FP_ARG" && -n "$UPS_FP" ]]; then UPSTREAM_FP="$UPS_FP"; fi
    if [[ -z "$UPSTREAM_SNI_ARG" ]]; then UPSTREAM_SNI="" ; fi
    if [[ -n "$UPSTREAM_SNI_ARG" ]]; then UPSTREAM_SNI="$UPSTREAM_SNI_ARG"; fi
  fi

  [[ -n "$DOMAIN" ]] || die "Укажите --domain (домен route-узла, например route-02.example.com)"
  validate_domain "$DOMAIN" || die "Некорректный домен: ${DOMAIN}"
  [[ -n "$UPSTREAM_HOST" ]] || die "Укажите --upstream-host или --upstream-state основного сервера"
  [[ -n "$UPSTREAM_PORT" ]] || UPSTREAM_PORT="8445"
  [[ "$UPSTREAM_PORT" =~ ^[0-9]+$ ]] || die "Некорректный --upstream-port: $UPSTREAM_PORT"
  (( 10#$UPSTREAM_PORT >= 1 && 10#$UPSTREAM_PORT <= 65535 )) || die "Порт --upstream-port вне диапазона 1..65535"
  UPSTREAM_PORT=$((10#$UPSTREAM_PORT))
  [[ -n "$UPSTREAM_SNI" ]] || UPSTREAM_SNI="$UPSTREAM_HOST"
  [[ -n "$UPSTREAM_FP" ]] || UPSTREAM_FP="firefox"
  [[ -n "$UPSTREAM_UUID" ]] || die "Нужен --upstream-uuid (VLESS_UUID основного сервера) или --upstream-state <state.env>"
  [[ "$UPSTREAM_UUID" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] \
    || die "VLESS_UUID основного сервера выглядит некорректно: $UPSTREAM_UUID"
}

save_route_state() {
  mkdir -p "$STATE_DIR" || die "Не удалось создать ${STATE_DIR}"
  local tmp
  tmp=$(mktemp "${STATE_DIR}/.route.XXXXXX") || die "Не удалось создать временный файл route.env"
  {
    printf 'UPSTREAM_HOST=%q\n' "$UPSTREAM_HOST"
    printf 'UPSTREAM_PORT=%q\n' "$UPSTREAM_PORT"
    printf 'UPSTREAM_UUID=%q\n' "$UPSTREAM_UUID"
    printf 'UPSTREAM_FLOW=%q\n' "$UPSTREAM_FLOW"
    printf 'UPSTREAM_SNI=%q\n' "$UPSTREAM_SNI"
    printf 'UPSTREAM_FP=%q\n' "$UPSTREAM_FP"
  } > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$ROUTE_STATE"
}

route_apply_xray_config() {
  command -v jq >/dev/null 2>&1 || die "jq не установлен"
  local inbounds tmp log backup
  inbounds=$(build_xray_inbounds_json "${ROUTE_SELECTED[@]}") || die "Не удалось собрать inbound Xray"
  [[ "$inbounds" != "[]" && -n "$inbounds" ]] || die "Не удалось собрать inbound Xray (пустой конфиг)"

  tmp=$(mktemp /tmp/ma-proxy-route-xray.XXXXXX.json) || die "Не удалось создать временный конфиг Xray"
  log=$(mktemp /tmp/ma-proxy-route-xray-test.XXXXXX.log) || { rm -f "$tmp"; die "Не удалось создать лог проверки Xray"; }

  if ! jq -n --argjson inbounds "$inbounds" \
      --arg host "$UPSTREAM_HOST" --argjson port "$UPSTREAM_PORT" \
      --arg uuid "$UPSTREAM_UUID" --arg flow "$UPSTREAM_FLOW" \
      --arg sni "$UPSTREAM_SNI" --arg fp "$UPSTREAM_FP" '
    {
      log: {loglevel: "warning"},
      inbounds: $inbounds,
      outbounds: [
        {tag: "direct", protocol: "freedom", settings: {domainStrategy: "UseIPv4"}},
        {
          tag: "to-upstream",
          protocol: "vless",
          settings: {vnext: [{address: $host, port: $port, users: [({id: $uuid, encryption: "none"} + (if $flow != "" then {flow: $flow} else {} end))]}]},
          streamSettings: {network: "tcp", security: "tls", tlsSettings: {serverName: $sni, fingerprint: $fp}}
        },
        {tag: "block", protocol: "blackhole", settings: {}}
      ],
      routing: {
        domainStrategy: "IPIfNonMatch",
        rules: [
          {type: "field", domain: ["geosite:category-ru", "geosite:located-in-ru", "regexp:\\.(ru|su|xn--p1ai)$"], outboundTag: "direct"},
          {type: "field", ip: ["geoip:in-ru", "geoip:private"], outboundTag: "direct"},
          {type: "field", network: "tcp,udp", outboundTag: "to-upstream"}
        ]
      }
    }' > "$tmp"; then
    rm -f "$tmp" "$log"
    die "jq: не удалось собрать конфиг Xray"
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    if command -v xray >/dev/null 2>&1; then
      if ! xray run -test -format=json -config "$tmp" >"$log" 2>&1; then
        cat "$log" >&2 || true
        rm -f "$tmp" "$log"
        die "Xray: конфигурация не прошла проверку"
      fi
    else
      warn "Xray dry-run: бинарник xray не установлен, проверка конфигурации пропущена"
    fi
    mkdir -p "$(dirname "$XRAY_CONFIG")"
    cp "$tmp" "$XRAY_CONFIG"
    rm -f "$tmp" "$log"
    ok "Xray dry-run: конфиг ${XRAY_CONFIG} (вход ${ROUTE_SELECTED[*]}, upstream ${UPSTREAM_HOST}:${UPSTREAM_PORT})"
    return 0
  fi

  if ! xray run -test -format=json -config "$tmp" >"$log" 2>&1; then
    cat "$log" >&2 || true
    rm -f "$tmp" "$log"
    die "Xray: новый конфиг не прошёл проверку — ${XRAY_CONFIG} не изменён. Если в логе жалоба на geosite/geoip — обновите geodata: bash <(curl -sL https://github.com/XTLS/Xray-install/raw/main/install-release.sh) update-geodata"
  fi
  rm -f "$log"

  mkdir -p "$(dirname "$XRAY_CONFIG")"
  backup=$(backup_file "$XRAY_CONFIG" "route-xray") || backup=""
  install -m 640 -o root -g xray "$tmp" "$XRAY_CONFIG" \
    || { if [[ -n "$backup" ]]; then restore_backup_file "$backup" "$XRAY_CONFIG" 640 root xray; fi; rm -f "$tmp"; die "Не удалось записать ${XRAY_CONFIG}"; }
  rm -f "$tmp"
  systemctl enable xray >/dev/null 2>&1 || true
  if ! systemctl restart xray || ! wait_service_active xray 24; then
    journalctl -u xray -n 30 --no-pager 2>/dev/null || true
    if [[ -n "$backup" ]]; then
      restore_backup_file "$backup" "$XRAY_CONFIG" 640 root xray
      systemctl restart xray >/dev/null 2>&1 || true
      wait_service_active xray 16 || true
      die "Xray не запустился; восстановлен предыдущий конфиг (${backup})"
    else
      die "Xray не запустился; новый конфиг оставлен для диагностики"
    fi
  fi
  ok "Xray: вход ${ROUTE_SELECTED[*]} -> ${UPSTREAM_HOST}:${UPSTREAM_PORT}"
}

route_publish_if_needed() {
  # Вход route-узла по умолчанию занимает 443/tcp. Подписка тоже по умолчанию
  # хочет 443/tcp, поэтому для новой подписки выбираем 8443/tcp.
  if [[ -z "${SUB_PORT_ARG:-}" && ! -f "$SUB_STATE" && "${VISION_PORT:-443}" == "443" ]]; then
    SUB_PORT_ARG="8443"
    info "Подписка route-узла: HTTPS-порт 8443/tcp (вход занят на 443/tcp; переопределяется --subscription-port)"
  fi
  if [[ "$PUBLISH_SUBSCRIPTION" == "1" || ( -f "$SUB_STATE" && -n "$DOMAIN" && "$NO_REPUBLISH_SUB" != "1" ) ]]; then
    publish_subscription
  fi
}

route_print_summary() {
  local stem
  stem=$(subscription_file_stem)
  ok "route-узел готов"
  printf '  Домен: %s\n' "$DOMAIN"
  printf '  Вход (клиент -> этот узел): VLESS+TLS+Vision, %s:%s\n' "$DOMAIN" "${VISION_PORT:-443}"
  printf '  Выход в интернет: VLESS+TLS+Vision -> %s:%s (flow: %s, SNI: %s)\n' \
    "$UPSTREAM_HOST" "$UPSTREAM_PORT" "${UPSTREAM_FLOW:-none}" "$UPSTREAM_SNI"
  printf '  Российские домены/IP -> direct (IP этого узла)\n'
  printf '  Клиентские файлы: %s\n' "$CLIENT_DIR"
  printf '  Ключи: %s/proxy-keys.txt\n' "$CLIENT_DIR"
  if [[ -f "${CLIENT_DIR}/${stem}.txt" ]]; then
    printf '  Локальная подписка: %s/%s.txt и .b64\n' "$CLIENT_DIR" "$stem"
  fi
  if [[ -f "${CLIENT_DIR}/subscription-url.txt" ]]; then
    printf '  URL подписки: %s/subscription-url.txt\n' "$CLIENT_DIR"
  fi
  if [[ "${ROUTE_SELECTED[*]}" == "vision" ]]; then
    printf '  Проверка: xray run -c %s/xray-client-vision.json ; curl --socks5-hostname 127.0.0.1:10812 https://ifconfig.me\n' "$CLIENT_DIR"
    printf '  Ожидается: для зарубежного адреса — IP основного сервера, для ya.ru — IP route-узла.\n'
  fi
}

route_main() {
  parse_route_args "$@"
  validate_route_args
  check_root
  check_os

  if [[ "$DRY_RUN" == "1" ]]; then
    apply_dry_run_paths
    ROUTE_STATE="${STATE_DIR}/route.env"
  fi
  if [[ -z "${PORT_ENV_OVERRIDES[VISION_PORT]:-}" ]]; then
    VISION_PORT=443
  fi

  # --subscription-only: только публикация уже установленной подписки.
  if [[ "$SUBSCRIPTION_ONLY" == "1" ]]; then
    subscription_only_main
    exit 0
  fi

  route_load_config

  if [[ "$APPLY_ONLY" == "1" ]]; then
    [[ -f "$STATE_FILE" ]] || die "Нет ${STATE_FILE}: сначала выполните установку без --apply-only"
    INSTALLED="vision"
    INSTALLED_NOW="vision"
    local old_ip="$PUBLIC_IP" new_ip
    new_ip="$(get_public_ip || true)"
    if [[ -n "$new_ip" ]]; then PUBLIC_IP="$new_ip"; fi
    [[ -n "$PUBLIC_IP" ]] || die "Не удалось определить/загрузить внешний IPv4. Укажите --public-ip."
    detect_ipv6
    normalize_validate_ports
    [[ -f "$XRAY_CONFIG" ]] || die "Нет ${XRAY_CONFIG}; сначала выполните установку без --apply-only"
    [[ -s "${TLS_DIR}/fullchain.pem" && -s "${TLS_DIR}/privkey.pem" ]] || die "Нет сертификата в ${TLS_DIR}; сначала выполните установку без --apply-only"
    info "Режим --apply-only: только маршрутизация Xray и клиентские файлы"
    route_apply_xray_config
    write_client_files
    save_state
    save_route_state
    route_publish_if_needed
    route_print_summary
    return 0
  fi

  [[ -n "$DOMAIN_ARG" || -n "$DOMAIN" ]] \
    || die "Укажите --domain (домен route-узла, например route-02.example.com)"

  apply_decoy_site_source
  install_base_packages

  local new_ip
  new_ip="$(get_public_ip || true)"
  [[ -n "$new_ip" ]] || die "Не удалось определить внешний IPv4. Укажите --public-ip."
  PUBLIC_IP="$new_ip"
  info "Внешний IP: ${PUBLIC_IP}"
  detect_ipv6
  normalize_validate_ports
  resolve_domain

  ensure_secrets
  ensure_tls_group
  setup_tls
  install_xray_core

  INSTALLED="vision"
  INSTALLED_NOW="vision"
  info "Установка входа VLESS+TLS+Vision и маршрутизации на ${UPSTREAM_HOST}:${UPSTREAM_PORT}"
  route_apply_xray_config

  save_state
  write_client_files
  save_state
  save_route_state
  route_publish_if_needed
  route_print_summary
}

route_main "$@"
