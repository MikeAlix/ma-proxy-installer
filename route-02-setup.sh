#!/usr/bin/env bash
# =============================================================================
#  route-02-setup.sh — входной узел «RU-релей» для схемы:
#      клиент -> route-02 (VLESS+TLS+Vision, 443/tcp)
#                 |-- RU-домены/IP   -> direct (выход через IP route-02)
#                 `-- всё остальное  -> VLESS+TLS на route-01 (зарубежный выход)
#
#  Требуется Debian 13 (trixie), root, сертифицируемый домен, направленный
#  A-записью на этот VPS, открытый 80/tcp (Let's Encrypt HTTP-01) у провайдера
#  и открытый 443/tcp (или --listen-port).
#
#  Базовый стек (nginx, certbot, сертификат, xray, inbound VLESS+TLS+Vision)
#  ставит ma-proxy-installer.sh, лежащий рядом с этим скриптом (или задаётся
#  через MA_PROXY_INSTALLER=/path). Для этого он вызывается как:
#      VISION_PORT=<порт> ma-proxy-installer.sh --domain <d> --email <e> \
#          --protocols vision --yes --force
#  После этого скрипт дописывает в /usr/local/etc/xray/config.json:
#      outbound "to-route01" (VLESS+TLS+Vision на route-01)
#      routing: geosite:category-ru / geosite:located-in-ru / *.ru,*.su,*.рф
#               и geoip:in-ru / geoip:private -> direct; остальное -> to-route01
#  Повторный запуск идемпотентен: inbound/outbound/routing перезаписываются.
#
#  Примеры:
#    sudo bash route-02-setup.sh \
#      --domain route-02.example.com --email me@example.com \
#      --upstream-state /root/route-01-state.env
#
#    # только переприменить outbound/routing (ma-proxy-installer не запускать)
#    sudo bash route-02-setup.sh --domain route-02.example.com \
#      --upstream-uuid '<VLESS_UUID с route-01>' --apply-only
#
#  Откуда взять VLESS_UUID route-01:
#      sudo grep '^VLESS_UUID=' /etc/ma-proxy-installer/state.env
#  (или скопировать весь state.env с route-01 и передать --upstream-state).
# =============================================================================

set -Eeuo pipefail
umask 077

die()  { printf '[x] %s\n' "$*" >&2; exit 1; }
info() { printf '[*] %s\n' "$*"; }
ok()   { printf '[+] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }

DOMAIN_NAME=""
EMAIL_ADDR=""
UPSTREAM_HOST="route-01.example.com"
UPSTREAM_PORT="8445"
UPSTREAM_UUID=""
UPSTREAM_FLOW="xtls-rprx-vision"
UPSTREAM_SNI=""
UPSTREAM_FP="firefox"
LISTEN_PORT="443"
UPSTREAM_STATE=""
APPLY_ONLY=0
SKIP_DNS_CHECK=0

usage() {
  cat <<'EOF'
route-02-setup.sh — VLESS+TLS+Vision на входе + маршрутизация RU -> direct,
                    остальное -> VLESS на route-01. Debian 13, root.

Опции:
  --domain <d>            Домен route-02 (A-запись на этот VPS; сертификат LE)
  --email <e>             Email для Let's Encrypt (необязательно)
  --listen-port <n>       Порт входа VLESS+TLS на route-02 (по умолчанию 443)
  --upstream-host <h>     Хост route-01 (по умолчанию route-01.example.com)
  --upstream-port <n>     Порт VLESS+Vision на route-01 (по умолчанию 8445)
  --upstream-uuid <uuid>  VLESS_UUID с route-01 (из его state.env)
  --upstream-state <file> Файл state.env с route-01 (взять VLESS_UUID оттуда)
  --upstream-flow <f>     flow VLESS на route-01 (по умолчанию xtls-rprx-vision;
                          "none" — без flow, например для обычного VLESS)
  --upstream-sni <h>      SNI/TLS serverName для outbound (по умолчанию = --upstream-host)
  --upstream-fp <fp>      fingerprint для outbound (по умолчанию firefox)
  --apply-only            Не запускать ma-proxy-installer.sh, только переписать
                          outbound/routing в уже установленном Xray
  --skip-dns-check        Передать ma-proxy-installer.sh --skip-dns-check
  -h, --help              Эта справка

Пример:
  sudo bash route-02-setup.sh --domain route-02.example.com \
       --email me@example.com --upstream-state /root/route-01-state.env
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --domain)            [[ $# -ge 2 ]] || die "--domain требует значение"; DOMAIN_NAME="$2"; shift 2 ;;
    --domain=*)          DOMAIN_NAME="${1#*=}"; shift ;;
    --email)             [[ $# -ge 2 ]] || die "--email требует значение"; EMAIL_ADDR="$2"; shift 2 ;;
    --email=*)           EMAIL_ADDR="${1#*=}"; shift ;;
    --upstream-host)     [[ $# -ge 2 ]] || die "--upstream-host требует значение"; UPSTREAM_HOST="$2"; shift 2 ;;
    --upstream-host=*)   UPSTREAM_HOST="${1#*=}"; shift ;;
    --upstream-port)     [[ $# -ge 2 ]] || die "--upstream-port требует значение"; UPSTREAM_PORT="$2"; shift 2 ;;
    --upstream-port=*)   UPSTREAM_PORT="${1#*=}"; shift ;;
    --upstream-uuid)     [[ $# -ge 2 ]] || die "--upstream-uuid требует значение"; UPSTREAM_UUID="$2"; shift 2 ;;
    --upstream-uuid=*)   UPSTREAM_UUID="${1#*=}"; shift ;;
    --upstream-flow)     [[ $# -ge 2 ]] || die "--upstream-flow требует значение"; UPSTREAM_FLOW="$2"; shift 2 ;;
    --upstream-flow=*)   UPSTREAM_FLOW="${1#*=}"; shift ;;
    --upstream-sni)      [[ $# -ge 2 ]] || die "--upstream-sni требует значение"; UPSTREAM_SNI="$2"; shift 2 ;;
    --upstream-sni=*)    UPSTREAM_SNI="${1#*=}"; shift ;;
    --upstream-fp)       [[ $# -ge 2 ]] || die "--upstream-fp требует значение"; UPSTREAM_FP="$2"; shift 2 ;;
    --upstream-fp=*)     UPSTREAM_FP="${1#*=}"; shift ;;
    --upstream-state)    [[ $# -ge 2 ]] || die "--upstream-state требует значение"; UPSTREAM_STATE="$2"; shift 2 ;;
    --upstream-state=*)  UPSTREAM_STATE="${1#*=}"; shift ;;
    --listen-port)       [[ $# -ge 2 ]] || die "--listen-port требует значение"; LISTEN_PORT="$2"; shift 2 ;;
    --listen-port=*)     LISTEN_PORT="${1#*=}"; shift ;;
    --apply-only)        APPLY_ONLY=1; shift ;;
    --skip-dns-check)    SKIP_DNS_CHECK=1; shift ;;
    -h|--help)           usage; exit 0 ;;
    *)                   die "Неизвестный аргумент: $1 (см. --help)" ;;
  esac
done

[[ "$(id -u)" == "0" ]] || die "Запустите от root: sudo bash $0 ..."
[[ -n "$DOMAIN_NAME" ]] || die "Укажите --domain (например, route-02.example.com)"

[[ "$LISTEN_PORT" =~ ^[0-9]+$ ]] || die "Некорректный --listen-port: $LISTEN_PORT"
(( 10#$LISTEN_PORT >= 1 && 10#$LISTEN_PORT <= 65535 )) || die "Порт --listen-port вне диапазона 1..65535"
LISTEN_PORT=$((10#$LISTEN_PORT))
[[ "$UPSTREAM_PORT" =~ ^[0-9]+$ ]] || die "Некорректный --upstream-port: $UPSTREAM_PORT"
(( 10#$UPSTREAM_PORT >= 1 && 10#$UPSTREAM_PORT <= 65535 )) || die "Порт --upstream-port вне диапазона 1..65535"
UPSTREAM_PORT=$((10#$UPSTREAM_PORT))

[[ -n "$UPSTREAM_SNI" ]] || UPSTREAM_SNI="$UPSTREAM_HOST"
if [[ "$UPSTREAM_FLOW" == "none" ]]; then UPSTREAM_FLOW=""; fi

if [[ -z "$UPSTREAM_UUID" && -n "$UPSTREAM_STATE" ]]; then
  [[ -f "$UPSTREAM_STATE" ]] || die "Нет файла состояния route-01: $UPSTREAM_STATE"
  UPSTREAM_UUID=$( . "$UPSTREAM_STATE" >/dev/null 2>&1; printf '%s' "${VLESS_UUID:-}" )
fi
[[ -n "$UPSTREAM_UUID" ]] || die "Нужен --upstream-uuid (VLESS_UUID route-01) или --upstream-state <state.env route-01>"
[[ "$UPSTREAM_UUID" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] \
  || die "VLESS_UUID route-01 выглядит некорректно: $UPSTREAM_UUID"

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
MA_PROXY_INSTALLER="${MA_PROXY_INSTALLER:-}"
if [[ -z "$MA_PROXY_INSTALLER" ]]; then
  for c in "$SCRIPT_DIR/ma-proxy-installer.sh" "/root/ma-proxy-installer.sh" "/home/user/ma-proxy-installer.sh"; do
    if [[ -f "$c" ]]; then MA_PROXY_INSTALLER="$c"; break; fi
  done
fi

STATE_FILE="/etc/ma-proxy-installer/state.env"
XRAY_CONFIG="/usr/local/etc/xray/config.json"

if (( APPLY_ONLY == 0 )); then
  [[ -n "$MA_PROXY_INSTALLER" && -f "$MA_PROXY_INSTALLER" ]] \
    || die "Не найден ma-proxy-installer.sh (положите рядом с этим скриптом или задайте MA_PROXY_INSTALLER=/path)"
  info "Шаг 1/2: базовый стек route-02 (VLESS+TLS+Vision, порт ${LISTEN_PORT}) через ma-proxy-installer.sh"
  vi_args=(--domain "$DOMAIN_NAME" --protocols vision --yes --force)
  if [[ -n "$EMAIL_ADDR" ]]; then vi_args+=(--email "$EMAIL_ADDR"); fi
  if (( SKIP_DNS_CHECK == 1 )); then vi_args+=(--skip-dns-check); fi
  VISION_PORT="$LISTEN_PORT" bash "$MA_PROXY_INSTALLER" "${vi_args[@]}" \
    || die "ma-proxy-installer завершился с ошибкой — маршрутизация не настроена"
fi

[[ -f "$STATE_FILE" ]] || die "Нет ${STATE_FILE} — сначала установите стек (запуск без --apply-only)"
# shellcheck disable=SC1090
. "$STATE_FILE"
[[ "${DOMAIN:-}" == "$DOMAIN_NAME" ]] || die "state.env: DOMAIN=${DOMAIN:-?} != --domain ${DOMAIN_NAME}"
CLIENT_UUID="${VLESS_UUID:-}"
[[ -n "$CLIENT_UUID" ]] || die "VLESS_UUID не найден в ${STATE_FILE}"
ENTRY_PORT="${VISION_PORT:-$LISTEN_PORT}"
CLIENT_FP="${FINGERPRINT:-firefox}"
[[ -f "$XRAY_CONFIG" ]] || die "Нет ${XRAY_CONFIG}"

info "Шаг 2/2: outbound to-route01 (${UPSTREAM_HOST}:${UPSTREAM_PORT}) + routing RU->direct"

jq -e '.outbounds[]? | select(.tag=="direct")' "$XRAY_CONFIG" >/dev/null 2>&1 \
  || die "В ${XRAY_CONFIG} нет outbound с тегом direct — неожиданный конфиг, ничего не меняю"

tmp=$(mktemp /tmp/route02-xray.XXXXXX.json)
testlog=$(mktemp /tmp/route02-xray-test.XXXXXX.log)
cleanup() { rm -f "${tmp:-}" "${testlog:-}"; }
trap cleanup EXIT

jq --arg host "$UPSTREAM_HOST" --argjson port "$UPSTREAM_PORT" \
   --arg uuid "$UPSTREAM_UUID" --arg flow "$UPSTREAM_FLOW" \
   --arg sni "$UPSTREAM_SNI" --arg fp "$UPSTREAM_FP" '
  .outbounds = (((.outbounds // []) | map(select(.tag != "to-route01"))) + [{
    "tag": "to-route01",
    "protocol": "vless",
    "settings": {"vnext": [{"address": $host, "port": $port, "users": [({"id": $uuid, "encryption": "none"} + (if $flow != "" then {"flow": $flow} else {} end))]}]},
    "streamSettings": {"network": "tcp", "security": "tls", "tlsSettings": {"serverName": $sni, "fingerprint": $fp}}
  }])
  | .routing = {
      "domainStrategy": "IPIfNonMatch",
      "rules": [
        {"type": "field", "domain": ["geosite:category-ru", "geosite:located-in-ru", "regexp:\\.(ru|su|xn--p1ai)$"], "outboundTag": "direct"},
        {"type": "field", "ip": ["geoip:in-ru", "geoip:private"], "outboundTag": "direct"},
        {"type": "field", "network": "tcp,udp", "outboundTag": "to-route01"}
      ]
    }
' "$XRAY_CONFIG" > "$tmp" || die "jq: не удалось обновить ${XRAY_CONFIG} — файл не изменён"

if ! xray run -test -format=json -config "$tmp" >"$testlog" 2>&1; then
  cat "$testlog" >&2 || true
  die "Xray: новый конфиг не прошёл проверку — ${XRAY_CONFIG} не изменён. Если в логе жалоба на geosite/geoip — обновите geodata: bash <(curl -sL https://github.com/XTLS/Xray-install/raw/main/install-release.sh) update-geodata"
fi

mkdir -p /root/ma-proxy-backups
backup="/root/ma-proxy-backups/route02-xray-$(date +%Y%m%d-%H%M%S)-$$.json"
cp -a "$XRAY_CONFIG" "$backup"
install -m 640 -o root -g xray "$tmp" "$XRAY_CONFIG" \
  || { cp -a "$backup" "$XRAY_CONFIG"; die "Не удалось записать ${XRAY_CONFIG}"; }

if ! systemctl restart xray; then
  journalctl -u xray -n 30 --no-pager 2>/dev/null || true
  cp -a "$backup" "$XRAY_CONFIG"
  systemctl restart xray >/dev/null 2>&1 || true
  die "xray не перезапустился — восстановлен прежний конфиг (${backup})"
fi
active=0
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24; do
  if [[ "$(systemctl is-active xray 2>/dev/null || true)" == "active" ]]; then active=1; break; fi
  sleep 0.25
done
if (( active == 0 )); then
  journalctl -u xray -n 30 --no-pager 2>/dev/null || true
  cp -a "$backup" "$XRAY_CONFIG"
  systemctl restart xray >/dev/null 2>&1 || true
  die "xray не стал активным — восстановлен прежний конфиг (${backup})"
fi

# --- клиентские файлы route-02 (секреты, 0600) --------------------------------
CLIENT_DIR="/root/ma-proxy-client"
mkdir -p "$CLIENT_DIR"; chmod 700 "$CLIENT_DIR"
link="vless://${CLIENT_UUID}@${DOMAIN_NAME}:${ENTRY_PORT}?encryption=none&flow=xtls-rprx-vision&security=tls&sni=${DOMAIN_NAME}&fp=${CLIENT_FP}&type=tcp#route-02"
printf '%s\n' "$link" > "${CLIENT_DIR}/route-02-vless-vision.txt"
cat > "${CLIENT_DIR}/route-02-client.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [{"tag": "socks-in", "listen": "127.0.0.1", "port": 10822, "protocol": "socks", "settings": {"auth": "noauth", "udp": true}}],
  "outbounds": [{
    "tag": "proxy",
    "protocol": "vless",
    "settings": {"vnext": [{"address": "${DOMAIN_NAME}", "port": ${ENTRY_PORT}, "users": [{"id": "${CLIENT_UUID}", "encryption": "none", "flow": "xtls-rprx-vision"}]}]},
    "streamSettings": {"network": "tcp", "security": "tls", "tlsSettings": {"serverName": "${DOMAIN_NAME}", "fingerprint": "${CLIENT_FP}"}}
  }]
}
EOF
chmod 600 "${CLIENT_DIR}/route-02-vless-vision.txt" "${CLIENT_DIR}/route-02-client.json"

ok "route-02 готов"
printf '  Вход (клиент -> route-02): VLESS+TLS+Vision на %s:%s\n' "$DOMAIN_NAME" "$ENTRY_PORT"
printf '  Остальной трафик: VLESS+TLS -> %s:%s (flow: %s, SNI: %s)\n' "$UPSTREAM_HOST" "$UPSTREAM_PORT" "${UPSTREAM_FLOW:-none}" "$UPSTREAM_SNI"
printf '  Российские домены/IP -> direct (IP этого сервера)\n'
printf '  Ссылка: %s\n' "$link"
printf '  Клиентский конфиг Xray: %s/route-02-client.json (SOCKS5 127.0.0.1:10822)\n' "$CLIENT_DIR"
printf '  Бэкап прежнего конфига: %s\n' "$backup"
printf '  Проверка (на route-02): xray run -c %s/route-02-client.json &  ; curl --socks5-hostname 127.0.0.1:10822 https://ifconfig.me\n' "$CLIENT_DIR"
printf '  Ожидается: для зарубежного адреса — IP route-01, для ya.ru — IP route-02.\n'
