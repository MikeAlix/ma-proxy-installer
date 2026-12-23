#!/usr/bin/env bash
# =============================================================================
#  MA Proxy installer for Debian 13 (trixie)
#
#  Интерактивная установка proxy-протоколов с возможностью повторного запуска:
#  скрипт определяет уже установленные протоколы и позволяет добавить новые.
#  Протоколы (REALITY — опционально, зависит от оператора/ТСПУ):
#    Без домена:
#      ssh        — SSH-туннель (SOCKS5 через ssh -D); обязателен
#      mieru      — Mieru / mita (TCP 8444)
#      hysteria2  — Hysteria2 (UDP 9443; без домена — self-signed)
#      reality    — VLESS + REALITY + Vision (TCP 8446; своя SNI-маскировка, без сертификата)
#    Требуют домен + Let's Encrypt:
#      trojan     — Trojan TLS (TCP 8447)
#      vision     — VLESS + TLS + Vision (TCP 8445)
#      xhttp      — VLESS + TLS + XHTTP (TCP 8448)
#      anytls     — AnyTLS через sing-box (TCP 8449)
#      naive      — NaiveProxy через Caddy forwardproxy (TCP 8450)
#      ws         — VLESS + TLS + WebSocket (TCP 8451)
#      grpc       — VLESS + TLS + gRPC (TCP 8452)
#
#  Примеры:
#    bash ma-proxy-installer.sh
#    bash ma-proxy-installer.sh --domain proxy.example.com --email me@example.com
#    bash ma-proxy-installer.sh --domain proxy.example.com --protocols all
#    bash ma-proxy-installer.sh --no-domain --protocols mieru,hysteria2,ssh
#    bash ma-proxy-installer.sh --list
#    bash ma-proxy-installer.sh --dry-run --domain proxy.example.com --protocols all
#    bash ma-proxy-installer.sh --no-domain --protocols mieru,hysteria2
# =============================================================================

set -Eeuo pipefail
umask 077

SCRIPT_VERSION="1.5.2"

# ------------------------------ цвета / вывод --------------------------------
if [[ -t 1 ]]; then
  C_RED=$'\e[31m'; C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'
  C_BLUE=$'\e[34m'; C_BOLD=$'\e[1m'; C_RESET=$'\e[0m'
else
  C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_BOLD=""; C_RESET=""
fi

info() { printf '%s[*]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok()   { printf '%s[+]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()  { printf '%s[x]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

# ------------------------------ параметры запуска -----------------------------
DOMAIN_ARG=""
EMAIL_ARG=""
PUBLIC_IP_ARG=""
NO_DOMAIN=0
PROTOCOLS_ARG=""
FORCE=0
DRY_RUN=0
ASSUME_YES=0
SKIP_DNS_CHECK=0
LIST_ONLY=0
PUBLISH_SUBSCRIPTION=0
SUBSCRIPTION_ONLY=0
SUB_PORT_ARG=""
ROTATE_SUBSCRIPTION_TOKEN=0
DRY_RUN_DIR=""
NO_REPUBLISH_SUB=0
CHECK_ONLY=0
REPAIR=0
MIGRATE=0
MIERU_UPDATE=0
REALITY_SNI_ARG=""
DECOY_SITE_ARG=""
DECOY_TITLE_ARG=""
DECOY_DESCRIPTION_ARG=""
IPV6_MODE="${IPV6_MODE:-auto}"
PRINT_SECRETS=1
PUBLIC_IPV6=""
IPV6_AVAILABLE=0
BIND_ADDR="0.0.0.0"
BIND_HOST="0.0.0.0"
HY2_HOST="0.0.0.0"
declare -A NAME_OVERRIDES=()

# ------------------------------ пути -----------------------------------------
STATE_DIR="/etc/ma-proxy-installer"
STATE_FILE="${STATE_DIR}/state.env"
SUB_STATE="${STATE_DIR}/subscription.env"
TLS_DIR="${STATE_DIR}/tls"
CERT_HOOK="${STATE_DIR}/cert-deploy.sh"
CLIENT_DIR="/root/ma-proxy-client"
BACKUP_DIR="/root/ma-proxy-backups"
DECOY_ROOT="/var/www/decoy"
ACME_ROOT="/var/www/letsencrypt"
NGINX_SITE="/etc/nginx/sites-available/ma-proxy-decoy"
NGINX_LINK="/etc/nginx/sites-enabled/ma-proxy-decoy"
XRAY_CONFIG="/usr/local/etc/xray/config.json"
HY2_CONFIG="/etc/hysteria/config.yaml"
MIERU_JSON="/etc/mita/server.json"
MIERU_DROPIN="/etc/systemd/system/mita.service.d/10-ma-proxy-installer.conf"
MIERU_UNIT="/etc/systemd/system/mita.service"
SINGBOX_CONFIG="/etc/sing-box/config.json"
CADDYFILE="/etc/caddy/Caddyfile"
CADDY_UNIT="/etc/systemd/system/caddy-naive.service"
SUB_WEBROOT="/var/www/subscription"
NGINX_SUB_SITE="/etc/nginx/sites-available/ma-proxy-subscription"
NGINX_SUB_LINK="/etc/nginx/sites-enabled/ma-proxy-subscription"
TLS_HOOK_NAME="ma-proxy-tls"

# ------------------------------ порты (можно переопределить в окружении) -----
# Запоминаем явно переданные переменные окружения, чтобы load_state не затёр
# их значениями из state.env. Применяются они после чтения state.
declare -A PORT_ENV_OVERRIDES=()
declare -A SAVED_PORTS=()
PORT_VARS=(HY2_PORT MIERU_PORT VISION_PORT TROJAN_PORT XHTTP_TLS_PORT ANYTLS_PORT NAIVE_PORT WS_PORT GRPC_PORT REALITY_PORT NGINX_HTTP_PORT)
for _port_var in "${PORT_VARS[@]}"; do
  if [[ -n "${!_port_var+x}" ]]; then
    PORT_ENV_OVERRIDES["$_port_var"]="${!_port_var}"
  fi
done
unset _port_var

HY2_PORT="${HY2_PORT:-9443}"
MIERU_PORT="${MIERU_PORT:-8444}"
VISION_PORT="${VISION_PORT:-8445}"
TROJAN_PORT="${TROJAN_PORT:-8447}"
XHTTP_TLS_PORT="${XHTTP_TLS_PORT:-8448}"
ANYTLS_PORT="${ANYTLS_PORT:-8449}"
NAIVE_PORT="${NAIVE_PORT:-8450}"
WS_PORT="${WS_PORT:-8451}"
GRPC_PORT="${GRPC_PORT:-8452}"
REALITY_PORT="${REALITY_PORT:-8446}"
DECOY_PORT="${DECOY_PORT:-8443}"
NGINX_HTTP_PORT="${NGINX_HTTP_PORT:-80}"

# ------------------------------ состояние (state.env) ------------------------
DOMAIN=""
EMAIL=""
PUBLIC_IP=""
CERT_MODE="none"          # none | letsencrypt
HY2_CERT_MODE=""          # selfsigned | letsencrypt
TLS_READY=0
INSTALLED=""              # пространство-разделённый список установленных ID
VLESS_UUID=""
VLESS_PATH=""
TROJAN_PASSWORD=""
ANYTLS_USER="proxy"
ANYTLS_PASSWORD=""
NAIVE_USER="proxy"
NAIVE_PASSWORD=""
GRPC_SERVICE=""
HY2_PASSWORD=""
HY2_OBFS_PASSWORD=""
MIERU_USER="proxy"
MIERU_PASSWORD=""
ADMIN_USER="proxyadmin"
FINGERPRINT="firefox"
XHTTP_MODE="auto"
DECOY_TITLE=""
DECOY_DESCRIPTION=""
DECOY_CUSTOM=0
REALITY_PRIVATE_KEY=""
REALITY_PUBLIC_KEY=""
REALITY_SHORT_ID=""
REALITY_SNI="www.microsoft.com"
SUB_DOMAIN=""
SUB_PORT="443"
SUB_TOKEN=""
SUB_TMPDIR=""
SUB_URL_B64=""
SUB_URL_TXT=""
# Отображаемое имя узла (фрагмент после # в ссылке/подписке). Пусто = имя по умолчанию.
NODE_NAME_ssh=""
NODE_NAME_mieru=""
NODE_NAME_hysteria2=""
NODE_NAME_trojan=""
NODE_NAME_vision=""
NODE_NAME_xhttp=""
NODE_NAME_anytls=""
NODE_NAME_naive=""
NODE_NAME_ws=""
NODE_NAME_grpc=""
NODE_NAME_reality=""

# ------------------------------ протоколы ------------------------------------
ALL_PROTOCOLS=(ssh mieru hysteria2 reality trojan vision xhttp anytls naive ws grpc)
DOMAINLESS_PROTOCOLS=(ssh mieru hysteria2 reality)
TLS_PROTOCOLS=(trojan vision xhttp anytls naive ws grpc)

declare -A PROTO_LABEL=(
  [ssh]="SSH-туннель (sshd)"
  [mieru]="Mieru / mita"
  [hysteria2]="Hysteria2"
  [reality]="VLESS + REALITY + Vision"
  [trojan]="Trojan TLS"
  [vision]="VLESS + TLS + Vision"
  [xhttp]="VLESS + TLS + XHTTP"
  [anytls]="AnyTLS / sing-box"
  [naive]="NaiveProxy / Caddy"
  [ws]="VLESS + TLS + WebSocket"
  [grpc]="VLESS + TLS + gRPC"
)

declare -A PROTO_NUM=(
  [ssh]=1 [mieru]=2 [hysteria2]=3 [reality]=4 [trojan]=5 [vision]=6
  [xhttp]=7 [anytls]=8 [naive]=9 [ws]=10 [grpc]=11
)

# Имена узлов по умолчанию (фрагмент # в ссылках) — как было до появления --name.
declare -A NODE_DEFAULT_NAME=(
  [ssh]="proxy-ssh"
  [mieru]="proxy-mieru"
  [hysteria2]="proxy-hy2"
  [reality]="proxy-reality"
  [trojan]="proxy-trojan"
  [vision]="proxy-vision-tls"
  [xhttp]="proxy-xhttp-tls"
  [anytls]="proxy-anytls"
  [naive]="proxy-naive"
  [ws]="proxy-ws-tls"
  [grpc]="proxy-grpc-tls"
)

proto_node_name() {
  local p="$1" v="NODE_NAME_${1}"
  if [[ -n "${!v:-}" ]]; then
    printf '%s' "${!v}"
  else
    printf '%s' "${NODE_DEFAULT_NAME[$p]:-proxy-$p}"
  fi
}

proto_node_uri() {
  # имя узла для фрагмента # в ссылке: URL-кодируем (пробелы, кириллица, #, ?)
  jq -rn --arg s "$(proto_node_name "$1")" '$s|@uri'
}

add_node_name() {
  # --name протокол=имя  |  --name имя (всем протоколам)
  local spec="$1" proto name p ok
  [[ "$spec" =~ [[:cntrl:]] ]] && die "--name: имя не должно содержать управляющих символов/переводов строк"
  if [[ "$spec" != *=* ]]; then
    name="$spec"
    for p in "${ALL_PROTOCOLS[@]}"; do
      NAME_OVERRIDES["$p"]="$name"
      printf -v "NODE_NAME_${p}" '%s' "$name"
    done
    return 0
  fi
  proto="${spec%%=*}"
  name="${spec#*=}"
  ok=0
  for p in "${ALL_PROTOCOLS[@]}"; do
    if [[ "$p" == "$proto" ]]; then ok=1; break; fi
  done
  [[ "$ok" == "1" ]] || die "Неизвестный протокол в --name: ${proto} (доступны: ${ALL_PROTOCOLS[*]})"
  NAME_OVERRIDES["$proto"]="$name"
  printf -v "NODE_NAME_${proto}" '%s' "$name"
}

proto_requires_domain() {
  case "$1" in
    trojan|vision|xhttp|anytls|naive|ws|grpc) return 0 ;;
    *) return 1 ;;
  esac
}

proto_port() {
  case "$1" in
    mieru) echo "$MIERU_PORT" ;;
    hysteria2) echo "$HY2_PORT" ;;
    trojan) echo "$TROJAN_PORT" ;;
    vision) echo "$VISION_PORT" ;;
    xhttp) echo "$XHTTP_TLS_PORT" ;;
    anytls) echo "$ANYTLS_PORT" ;;
    naive) echo "$NAIVE_PORT" ;;
    ws) echo "$WS_PORT" ;;
    grpc) echo "$GRPC_PORT" ;;
    reality) echo "$REALITY_PORT" ;;
    *) echo "" ;;
  esac
}

proto_service_name() {
  case "$1" in
    ssh) echo "ssh" ;;
    mieru) echo "mita" ;;
    hysteria2) echo "hysteria-server" ;;
    trojan|vision|xhttp|ws|grpc|reality) echo "xray" ;;
    anytls) echo "sing-box" ;;
    naive) echo "caddy-naive" ;;
    *) return 1 ;;
  esac
}

proto_xray_tag() {
  case "$1" in
    trojan) echo "trojan-tls" ;;
    vision) echo "vless-tls-vision" ;;
    xhttp) echo "vless-tls-xhttp" ;;
    ws) echo "vless-tls-ws" ;;
    grpc) echo "vless-tls-grpc" ;;
    reality) echo "vless-reality-vision" ;;
    *) return 1 ;;
  esac
}

# ------------------------------ разбор аргументов ----------------------------
usage() {
  cat <<'EOF'
Установщик proxy для Debian 13 (полный набор протоколов)

Использование:
  bash ma-proxy-installer.sh [опции]

Опции:
  --domain <domain>       Домен, указывающий на сервер (включает TLS-протоколы)
  --email <email>         Email для Let's Encrypt (можно не указывать)
  --public-ip <ip>        Явно задать внешний IPv4 (если автоопределение не работает)
  --no-domain             Не использовать домен (только SSH, Mieru, Hysteria2)
  --protocols <list>      Список протоколов без интерактива:
                          ssh,mieru,hysteria2,reality,trojan,vision,xhttp,anytls,naive,ws,grpc
                          Также: all (спросит подтверждение; для автоматизации --yes),
                          domainless
  --force                 Переустановить/перенастроить выбранные протоколы
  --dry-run               Сгенерировать конфиги в /tmp/proxy-dryrun.XXXXXX без установки пакетов/сервисов
  --skip-dns-check        Не проверять, что домен указывает на этот IP
  --subscription          Опубликовать/обновить HTTPS-подписку после установки
  --subscription-port <n> TCP-порт HTTPS-подписки (по умолчанию 443)
  --rotate-subscription-token  Выпустить новый токен подписки (старый URL умрёт)
  --subscription-only     Только опубликовать подписку, не менять proxy-протоколы
  --no-subscription-republish  Не перепубликовывать сайт подписки при повторном запуске
  --list, --status        Показать статус протоколов и выйти
  --check, --doctor       Проверить работоспособность установленных протоколов,
                          сертификата, DNS, подписки и клиентских файлов (без изменений)
  --repair                Восстановить конфиги/сервисы/файлы из state.env и проверить
  --migrate               Восстановить стек после переноса контейнера/смены IP:
                          пересчитать внешний IP, проверить DNS, переустановить
                          конфиги протоколов, обновить подписку и проверить всё
  --mieru-update, --refresh  Только перегенерировать клиентские файлы и
                          переопубликовать подписку с текущим внешним IP (быстро,
                          без переустановки сервисов); псевдоним --refresh
  --reality-sni <host>    SNI/dest для REALITY (по умолчанию www.microsoft.com);
                          домен-маскировка должен быть доступен с сервера
  --decoy-site <dir>      Каталог собственного статического сайта-заглушки
                          (должен содержать index.html); копируется в state
                          и раздаётся nginx на 80/tcp. Повторяет структуру файлов.
  --decoy-title <text>    Заголовок/название сгенерированной заглушки
                          (по умолчанию — домен)
  --decoy-description <text>  Описание сгенерированной заглушки
  --ipv6 / --no-ipv6      Dual-stack слушатели (IPv6 при доступности стека) / только IPv4
  --no-print-secrets      Не печатать proxy-keys.txt в stdout (по умолчанию при неинтерактивном выводе)
  --name <протокол>=<имя> Название узла (фрагмент # в ссылках и подписке); можно
                          повторять. --name <имя> без «=» — сразу всем протоколам.
                          По умолчанию: proxy-trojan, proxy-vision-tls, proxy-hy2, ...
  -y, --yes               Отвечать "да" на вопросы подтверждения
  -h, --help              Показать эту справку
  --version               Показать версию

Firewall (nftables) в этот скрипт не входит и настраивается отдельно на хосте
или в сети провайдера.

Примеры:
  bash ma-proxy-installer.sh
  bash ma-proxy-installer.sh --domain proxy.example.com --email me@example.com
  bash ma-proxy-installer.sh --domain proxy.example.com --protocols all
  bash ma-proxy-installer.sh --subscription-only --subscription-port 443
  bash ma-proxy-installer.sh --no-domain --protocols mieru,hysteria2,ssh
  bash ma-proxy-installer.sh --list
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --domain)        [[ $# -ge 2 ]] || die "--domain требует значение"; DOMAIN_ARG="$2"; shift 2 ;;
      --domain=*)      DOMAIN_ARG="${1#*=}"; shift ;;
      --email)         [[ $# -ge 2 ]] || die "--email требует значение"; EMAIL_ARG="$2"; shift 2 ;;
      --email=*)       EMAIL_ARG="${1#*=}"; shift ;;
      --public-ip)     [[ $# -ge 2 ]] || die "--public-ip требует значение"; PUBLIC_IP_ARG="$2"; shift 2 ;;
      --public-ip=*)   PUBLIC_IP_ARG="${1#*=}"; shift ;;
      --no-domain)     NO_DOMAIN=1; shift ;;
      --protocols)     [[ $# -ge 2 ]] || die "--protocols требует значение"; PROTOCOLS_ARG="$2"; shift 2 ;;
      --protocols=*)   PROTOCOLS_ARG="${1#*=}"; shift ;;
      --force)         FORCE=1; shift ;;
      --dry-run)       DRY_RUN=1; shift ;;
      --skip-dns-check) SKIP_DNS_CHECK=1; shift ;;
      --subscription)  PUBLISH_SUBSCRIPTION=1; shift ;;
      --subscription-port) [[ $# -ge 2 ]] || die "--subscription-port требует значение"; SUB_PORT_ARG="$2"; PUBLISH_SUBSCRIPTION=1; shift 2 ;;
      --subscription-port=*) SUB_PORT_ARG="${1#*=}"; PUBLISH_SUBSCRIPTION=1; shift ;;
      --rotate-subscription-token) ROTATE_SUBSCRIPTION_TOKEN=1; PUBLISH_SUBSCRIPTION=1; shift ;;
      --subscription-only) SUBSCRIPTION_ONLY=1; PUBLISH_SUBSCRIPTION=1; shift ;;
      --no-subscription-republish) NO_REPUBLISH_SUB=1; shift ;;
      --ipv6)          IPV6_MODE="on"; shift ;;
      --ipv6=*)        IPV6_MODE="${1#*=}"; shift ;;
      --no-ipv6)       IPV6_MODE="off"; shift ;;
      --no-print-secrets) PRINT_SECRETS=0; shift ;;
      --check|--doctor|--verify) CHECK_ONLY=1; shift ;;
      --repair)        REPAIR=1; shift ;;
      --migrate)       MIGRATE=1; shift ;;
      --mieru-update|--refresh) MIERU_UPDATE=1; shift ;;
      --reality-sni)   [[ $# -ge 2 ]] || die "--reality-sni требует значение"; REALITY_SNI_ARG="$2"; shift 2 ;;
      --reality-sni=*) REALITY_SNI_ARG="${1#*=}"; shift ;;
      --decoy-site)    [[ $# -ge 2 ]] || die "--decoy-site требует каталог"; DECOY_SITE_ARG="$2"; shift 2 ;;
      --decoy-site=*)  DECOY_SITE_ARG="${1#*=}"; shift ;;
      --decoy-title)   [[ $# -ge 2 ]] || die "--decoy-title требует значение"; DECOY_TITLE_ARG="$2"; shift 2 ;;
      --decoy-title=*) DECOY_TITLE_ARG="${1#*=}"; shift ;;
      --decoy-description) [[ $# -ge 2 ]] || die "--decoy-description требует значение"; DECOY_DESCRIPTION_ARG="$2"; shift 2 ;;
      --decoy-description=*) DECOY_DESCRIPTION_ARG="${1#*=}"; shift ;;
      --name)          [[ $# -ge 2 ]] || die "--name требует значение (формат: протокол=имя)"; add_node_name "$2"; shift 2 ;;
      --name=*)        add_node_name "${1#*=}"; shift ;;
      --list|--status) LIST_ONLY=1; shift ;;
      -y|--yes)        ASSUME_YES=1; shift ;;
      -h|--help)       usage; exit 0 ;;
      --version)       echo "ma-proxy-installer ${SCRIPT_VERSION}"; exit 0 ;;
      *)               die "Неизвестный аргумент: $1 (см. --help)" ;;
    esac
  done
}

apply_dry_run_paths() {
  [[ "$DRY_RUN" == "1" ]] || return 0
  local root
  root=$(mktemp -d /tmp/proxy-dryrun.XXXXXX) || die "Не удалось создать каталог для dry-run"
  DRY_RUN_DIR="$root"
  # Каталог создан mktemp с правами 0700; state.env внутри принадлежит root.
  STATE_DIR="${root}/state"
  STATE_FILE="${STATE_DIR}/state.env"
  SUB_STATE="${STATE_DIR}/subscription.env"
  TLS_DIR="${STATE_DIR}/tls"
  CERT_HOOK="${STATE_DIR}/cert-deploy.sh"
  CLIENT_DIR="${root}/client"
  BACKUP_DIR="${root}/backups"
  DECOY_ROOT="${root}/decoy"
  ACME_ROOT="${root}/acme"
  NGINX_SITE="${root}/nginx-ma-proxy-decoy"
  NGINX_LINK="${root}/nginx-ma-proxy-decoy-enabled"
  XRAY_CONFIG="${root}/xray/config.json"
  HY2_CONFIG="${root}/hysteria/config.yaml"
  MIERU_JSON="${root}/mita/server.json"
  MIERU_DROPIN="${root}/mita/dropin.conf"
  MIERU_UNIT="${root}/mita/mita.service"
  SINGBOX_CONFIG="${root}/sing-box/config.json"
  CADDYFILE="${root}/caddy/Caddyfile"
  CADDY_UNIT="${root}/caddy/caddy-naive.service"
  SUB_WEBROOT="${root}/subscription"
  NGINX_SUB_SITE="${root}/nginx-ma-proxy-subscription"
  NGINX_SUB_LINK="${root}/nginx-ma-proxy-subscription-enabled"
}

# ------------------------------ утилиты --------------------------------------
ask_yes_no() {
  local prompt="$1" def="${2:-n}" ans=""
  if [[ "$ASSUME_YES" == "1" ]]; then
    [[ "$def" == "y" ]]
    return
  fi
  if [[ ! -t 0 ]]; then
    [[ "$def" == "y" ]]
    return
  fi
  if [[ "$def" == "y" ]]; then
    read -r -p "${prompt} [Y/n]: " ans || true
    ans="${ans:-y}"
  else
    read -r -p "${prompt} [y/N]: " ans || true
    ans="${ans:-n}"
  fi
  [[ "$ans" =~ ^[YyДд] ]]
}

random_hex() { openssl rand -hex "${1:-16}"; }
random_uuid() {
  if command -v uuidgen >/dev/null 2>&1; then uuidgen | tr '[:upper:]' '[:lower:]'
  else cat /proc/sys/kernel/random/uuid; fi
}

arch_deb() {
  case "$(uname -m)" in
    x86_64|amd64) echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    *) return 1 ;;
  esac
}

list_contains() { local needle="$1"; shift; local e; for e in "$@"; do [[ "$e" == "$needle" ]] && return 0; done; return 1; }

pick_tunnel_user() {
  local u
  for u in "$ADMIN_USER" "${PROXY_TUNNEL_USER:-}"; do
    if [[ -n "$u" ]] && id "$u" >/dev/null 2>&1; then
      printf '%s' "$u"
      return 0
    fi
  done
  printf 'root'
}

detect_ipv6() {
  IPV6_AVAILABLE=0; PUBLIC_IPV6=""; BIND_ADDR="0.0.0.0"; BIND_HOST="0.0.0.0"; HY2_HOST="0.0.0.0"
  [[ "$IPV6_MODE" == "off" ]] && return 0
  if [[ ! -r /proc/net/if_inet6 ]]; then
    [[ "$IPV6_MODE" == "on" ]] && warn "IPv6 запрошен (--ipv6), но стек IPv6 недоступен (/proc/net/if_inet6)"
    return 0
  fi
  IPV6_AVAILABLE=1
  local addr b6
  if command -v ip >/dev/null 2>&1; then
    addr=$(ip -6 addr show scope global 2>/dev/null | awk '/inet6/{print $2; exit}' | cut -d/ -f1 || true)
    [[ -z "$addr" ]] && addr=$(ip -6 addr show scope site 2>/dev/null | awk '/inet6/{print $2; exit}' | cut -d/ -f1 || true)
  fi
  PUBLIC_IPV6="${addr:-}"
  b6=$(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null || echo 0)
  if [[ "${b6:-0}" != "0" ]]; then
    warn "IPv6: net.ipv6.bindv6only=${b6} — сокет '::' не примет IPv4; оставляю слушателей на 0.0.0.0"
    return 0
  fi
  BIND_ADDR="::"
  BIND_HOST="[::]"
  HY2_HOST=""
  info "IPv6: стек активен${PUBLIC_IPV6:+ (${PUBLIC_IPV6})}"
}

v6_listen_directive() {
  local port="$1" suffix="${2:-}"
  [[ "$IPV6_AVAILABLE" == "1" ]] && printf '    listen [::]:%s%s;\n' "$port" "$suffix"
  return 0
}

service_active() {
  [[ "$(systemctl is-active "$1" 2>/dev/null || true)" == "active" ]]
}

wait_service_active() {
  local svc="$1" attempts="${2:-20}"
  while (( attempts-- > 0 )); do
    if service_active "$svc"; then return 0; fi
    sleep 0.25
  done
  return 1
}

tcp_port_listening() {
  local port="$1"
  ss -lntH 2>/dev/null | awk -v p="$port" '{ n=split($4,a,":"); if (a[n]==p) {found=1; exit} } END { exit(found ? 0 : 1) }'
}

udp_port_listening() {
  local port="$1"
  ss -lnuH 2>/dev/null | awk -v p="$port" '{ n=split($4,a,":"); if (a[n]==p) {found=1; exit} } END { exit(found ? 0 : 1) }'
}

wait_port_listening() {
  local proto="$1" port="$2" attempts="${3:-20}"
  while (( attempts-- > 0 )); do
    if [[ "$proto" == "tcp" ]] && tcp_port_listening "$port"; then return 0; fi
    if [[ "$proto" == "udp" ]] && udp_port_listening "$port"; then return 0; fi
    sleep 0.25
  done
  return 1
}

ssh_ports() {
  local p
  p=$(sshd -T 2>/dev/null | awk '$1=="port"{print $2}' | sort -nu || true)
  if [[ -n "$p" ]]; then
    printf '%s\n' "$p"
  else
    printf '22\n'
  fi
}

ssh_root_login_disabled() {
  local v
  v=$(sshd -T 2>/dev/null | awk '$1=="permitrootlogin"{print $2; exit}' || true)
  case "$v" in
    no|prohibit-password|without-password) return 0 ;;
    *) return 1 ;;
  esac
}

backup_file() {
  local src="$1" tag="${2:-backup}"
  [[ -f "$src" ]] || return 0
  if [[ "$DRY_RUN" == "1" ]]; then return 0; fi
  mkdir -p "$BACKUP_DIR"
  local dst
  dst="${BACKUP_DIR}/${tag}-$(date +%Y%m%d-%H%M%S)-$$-$(basename "$src")"
  cp -a "$src" "$dst"
  chmod 600 "$dst" 2>/dev/null || true
  printf '%s\n' "$dst"
}

restore_backup_file() {
  local backup="$1" target="$2" mode="$3" owner="$4" group="$5"
  if [[ -n "$backup" && -f "$backup" ]]; then
    install -m "$mode" -o "$owner" -g "$group" "$backup" "$target" 2>/dev/null \
      || { mkdir -p "$(dirname "$target")"; install -m "$mode" -o "$owner" -g "$group" "$backup" "$target"; }
  else
    rm -f "$target"
  fi
}

check_root() {
  [[ "$EUID" -eq 0 ]] || die "Запустите скрипт от root (sudo bash $0)."
}

check_os() {
  [[ -r /etc/os-release ]] || die "Не удалось определить ОС."
  # shellcheck disable=SC1091
  . /etc/os-release
  if [[ "${ID:-}" != "debian" ]]; then
    warn "Скрипт рассчитан на Debian 13; обнаружено: ${PRETTY_NAME:-unknown}. Продолжаю."
  elif [[ "${VERSION_ID:-}" != "13" ]]; then
    warn "Обнаружен Debian ${VERSION_ID:-?}, скрипт проверялся на Debian 13. Продолжаю."
  fi
  case "$(uname -m)" in
    x86_64|amd64|aarch64|arm64) ;;
    *) die "Неподдерживаемая архитектура: $(uname -m) (нужна amd64 или arm64)." ;;
  esac
}

get_public_ip() {
  if [[ -n "${PUBLIC_IP_ARG:-}" ]]; then
    printf '%s\n' "$PUBLIC_IP_ARG"
    return 0
  fi
  local ip="" url
  for url in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
    ip=$(curl -4 -fsS --max-time 10 "$url" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      printf '%s\n' "$ip"
      return 0
    fi
  done
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}}' || true)
  if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    printf '%s\n' "$ip"
    return 0
  fi
  return 1
}

validate_domain() {
  local d="$1"
  [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]]
}

check_dns() {
  local domain="$1" ips ip
  ips=$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | sort -u || true)
  [[ -n "$ips" ]] || return 1
  for ip in $ips; do
    if [[ "$ip" == "$PUBLIC_IP" ]]; then return 0; fi
  done
  return 1
}

# ------------------------------ state ----------------------------------------
load_state() {
  local pv
  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    . "$STATE_FILE"
  fi
  # значения по умолчанию, если state старый/неполный
  DOMAIN="${DOMAIN:-}"
  EMAIL="${EMAIL:-}"
  PUBLIC_IP="${PUBLIC_IP:-}"
  CERT_MODE="${CERT_MODE:-none}"
  HY2_CERT_MODE="${HY2_CERT_MODE:-}"
  INSTALLED="${INSTALLED:-}"
  VLESS_UUID="${VLESS_UUID:-}"
  VLESS_PATH="${VLESS_PATH:-}"
  TROJAN_PASSWORD="${TROJAN_PASSWORD:-}"
  ANYTLS_USER="${ANYTLS_USER:-proxy}"
  ANYTLS_PASSWORD="${ANYTLS_PASSWORD:-}"
  NAIVE_USER="${NAIVE_USER:-proxy}"
  NAIVE_PASSWORD="${NAIVE_PASSWORD:-}"
  GRPC_SERVICE="${GRPC_SERVICE:-}"
  HY2_PASSWORD="${HY2_PASSWORD:-}"
  HY2_OBFS_PASSWORD="${HY2_OBFS_PASSWORD:-}"
  MIERU_USER="${MIERU_USER:-proxy}"
  MIERU_PASSWORD="${MIERU_PASSWORD:-}"
  HY2_PORT="${HY2_PORT:-9443}"
  MIERU_PORT="${MIERU_PORT:-8444}"
  VISION_PORT="${VISION_PORT:-8445}"
  TROJAN_PORT="${TROJAN_PORT:-8447}"
  XHTTP_TLS_PORT="${XHTTP_TLS_PORT:-8448}"
  ANYTLS_PORT="${ANYTLS_PORT:-8449}"
  NAIVE_PORT="${NAIVE_PORT:-8450}"
  WS_PORT="${WS_PORT:-8451}"
  GRPC_PORT="${GRPC_PORT:-8452}"
  NGINX_HTTP_PORT="${NGINX_HTTP_PORT:-80}"
  FINGERPRINT="${FINGERPRINT:-firefox}"
  XHTTP_MODE="${XHTTP_MODE:-auto}"
  DECOY_TITLE="${DECOY_TITLE:-}"
  DECOY_DESCRIPTION="${DECOY_DESCRIPTION:-}"
  DECOY_CUSTOM="${DECOY_CUSTOM:-0}"
  if [[ -n "${DECOY_TITLE_ARG:-}" ]]; then DECOY_TITLE="$DECOY_TITLE_ARG"; fi
  if [[ -n "${DECOY_DESCRIPTION_ARG:-}" ]]; then DECOY_DESCRIPTION="$DECOY_DESCRIPTION_ARG"; fi
  REALITY_PORT="${REALITY_PORT:-8446}"
  REALITY_PRIVATE_KEY="${REALITY_PRIVATE_KEY:-}"
  REALITY_PUBLIC_KEY="${REALITY_PUBLIC_KEY:-}"
  REALITY_SHORT_ID="${REALITY_SHORT_ID:-}"
  REALITY_SNI="${REALITY_SNI:-www.microsoft.com}"
  if [[ -n "${REALITY_SNI_ARG:-}" ]]; then REALITY_SNI="$REALITY_SNI_ARG"; fi
  SAVED_PORTS=()
  for pv in "${PORT_VARS[@]}"; do
    SAVED_PORTS["$pv"]="${!pv}"
  done
  # Явные переменные окружения текущего запуска имеют приоритет над state.
  for pv in "${!PORT_ENV_OVERRIDES[@]}"; do
    printf -v "$pv" '%s' "${PORT_ENV_OVERRIDES[$pv]}"
  done
  local np
  # Имена узлов, переданные через --name, тоже имеют приоритет над state.
  for np in "${!NAME_OVERRIDES[@]}"; do
    printf -v "NODE_NAME_${np}" '%s' "${NAME_OVERRIDES[$np]}"
  done
}

save_state() {
  mkdir -p "$STATE_DIR"
  ensure_tls_group
  if [[ "$DRY_RUN" != "1" ]] && getent group ma-proxy-tls >/dev/null 2>&1; then
    chown root:ma-proxy-tls "$STATE_DIR" 2>/dev/null || true
    chmod 750 "$STATE_DIR" 2>/dev/null || true
  else
    chmod 700 "$STATE_DIR" 2>/dev/null || true
  fi
  local tmp
  tmp=$(mktemp "${STATE_DIR}/.state.XXXXXX")
  {
    printf 'DOMAIN=%q\n' "$DOMAIN"
    printf 'EMAIL=%q\n' "$EMAIL"
    printf 'PUBLIC_IP=%q\n' "$PUBLIC_IP"
    printf 'CERT_MODE=%q\n' "$CERT_MODE"
    printf 'HY2_CERT_MODE=%q\n' "$HY2_CERT_MODE"
    printf 'INSTALLED=%q\n' "$INSTALLED"
    printf 'VLESS_UUID=%q\n' "$VLESS_UUID"
    printf 'VLESS_PATH=%q\n' "$VLESS_PATH"
    printf 'TROJAN_PASSWORD=%q\n' "$TROJAN_PASSWORD"
    printf 'ANYTLS_USER=%q\n' "$ANYTLS_USER"
    printf 'ANYTLS_PASSWORD=%q\n' "$ANYTLS_PASSWORD"
    printf 'NAIVE_USER=%q\n' "$NAIVE_USER"
    printf 'NAIVE_PASSWORD=%q\n' "$NAIVE_PASSWORD"
    printf 'GRPC_SERVICE=%q\n' "$GRPC_SERVICE"
    printf 'HY2_PASSWORD=%q\n' "$HY2_PASSWORD"
    printf 'HY2_OBFS_PASSWORD=%q\n' "$HY2_OBFS_PASSWORD"
    printf 'MIERU_USER=%q\n' "$MIERU_USER"
    printf 'MIERU_PASSWORD=%q\n' "$MIERU_PASSWORD"
    printf 'FINGERPRINT=%q\n' "$FINGERPRINT"
    printf 'XHTTP_MODE=%q\n' "$XHTTP_MODE"
    printf 'DECOY_TITLE=%q\n' "$DECOY_TITLE"
    printf 'DECOY_DESCRIPTION=%q\n' "$DECOY_DESCRIPTION"
    printf 'DECOY_CUSTOM=%q\n' "$DECOY_CUSTOM"
    printf 'REALITY_PRIVATE_KEY=%q\n' "$REALITY_PRIVATE_KEY"
    printf 'REALITY_PUBLIC_KEY=%q\n' "$REALITY_PUBLIC_KEY"
    printf 'REALITY_SHORT_ID=%q\n' "$REALITY_SHORT_ID"
    printf 'REALITY_SNI=%q\n' "$REALITY_SNI"
    local pv np nv
    for pv in "${PORT_VARS[@]}"; do
      printf '%s=%q\n' "$pv" "${!pv}"
    done
    for np in "${ALL_PROTOCOLS[@]}"; do
      nv="NODE_NAME_${np}"
      printf 'NODE_NAME_%s=%q\n' "$np" "${!nv}"
    done
  } > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$STATE_FILE"
}

proto_port_var() {
  case "$1" in
    mieru) echo "MIERU_PORT" ;;
    hysteria2) echo "HY2_PORT" ;;
    trojan) echo "TROJAN_PORT" ;;
    vision) echo "VISION_PORT" ;;
    xhttp) echo "XHTTP_TLS_PORT" ;;
    anytls) echo "ANYTLS_PORT" ;;
    naive) echo "NAIVE_PORT" ;;
    ws) echo "WS_PORT" ;;
    grpc) echo "GRPC_PORT" ;;
    reality) echo "REALITY_PORT" ;;
    *) return 1 ;;
  esac
}

port_reservation_label() {
  local proto="$1" port="$2" kind="$3"
  is_installed "$proto" && { printf '%s (%s, установлен)' "$proto" "$kind"; return 0; }
  list_contains "$proto" "${SELECTED[@]:-}" && { printf '%s (%s, выбран)' "$proto" "$kind"; return 0; }
  if [[ "$kind" == "tcp" ]]; then
    tcp_port_listening "$port" && { printf '%s (%s, слушается)' "$proto" "$kind"; return 0; }
  else
    udp_port_listening "$port" && { printf '%s (%s, слушается)' "$proto" "$kind"; return 0; }
  fi
  return 1
}

normalize_validate_ports() {
  local pv val sp label proto port
  local -a entries=()
  local -A tcp_owner=() udp_owner=()

  for pv in "${PORT_VARS[@]}"; do
    val="${!pv}"
    [[ "$val" =~ ^[0-9]+$ ]] || die "Некорректный порт ${pv}=${val} (ожидается число)"
    (( 10#$val >= 1 && 10#$val <= 65535 )) || die "Порт ${pv}=${val} вне диапазона 1..65535"
    printf -v "$pv" '%d' "$((10#$val))"
  done
  if (( NAIVE_PORT < 1024 )); then
    die "NAIVE_PORT=${NAIVE_PORT}: Caddy запускается без CAP_NET_BIND_SERVICE и не сможет занять порт < 1024."
  fi

  while read -r sp; do
    [[ -n "$sp" ]] && entries+=("tcp:${sp}:SSH")
  done < <(ssh_ports)
  entries+=(
    "tcp:${NGINX_HTTP_PORT}:nginx HTTP (NGINX_HTTP_PORT)"
    "tcp:${MIERU_PORT}:Mieru (MIERU_PORT)"
    "tcp:${TROJAN_PORT}:Trojan (TROJAN_PORT)"
    "tcp:${VISION_PORT}:Vision (VISION_PORT)"
    "tcp:${XHTTP_TLS_PORT}:XHTTP TLS (XHTTP_TLS_PORT)"
    "tcp:${ANYTLS_PORT}:AnyTLS (ANYTLS_PORT)"
    "tcp:${NAIVE_PORT}:NaiveProxy (NAIVE_PORT)"
    "tcp:${WS_PORT}:WebSocket (WS_PORT)"
    "tcp:${GRPC_PORT}:gRPC (GRPC_PORT)"
    "tcp:${REALITY_PORT}:REALITY (REALITY_PORT)"
    "udp:${HY2_PORT}:Hysteria2 (HY2_PORT)"
  )
  for entry in "${entries[@]}"; do
    IFS=: read -r proto port label <<< "$entry"
    if [[ "$proto" == "tcp" ]]; then
      if [[ -n "${tcp_owner[$port]:-}" ]]; then
        die "Конфликт TCP-порта ${port}: ${tcp_owner[$port]} и ${label}. Измените соответствующий *PORT."
      fi
      tcp_owner["$port"]="$label"
    else
      if [[ -n "${udp_owner[$port]:-}" ]]; then
        die "Конфликт UDP-порта ${port}: ${udp_owner[$port]} и ${label}."
      fi
      udp_owner["$port"]="$label"
    fi
  done
}

validate_port_changes_after_selection() {
  local proto pv old p
  local -A selected_map=()
  for p in "${SELECTED[@]}"; do selected_map["$p"]=1; done

  for proto in mieru hysteria2 reality trojan vision xhttp anytls naive ws grpc; do
    pv=$(proto_port_var "$proto") || continue
    old="${SAVED_PORTS[$pv]:-${!pv}}"
    if [[ "${!pv}" != "$old" ]] && [[ " ${INSTALLED} " == *" ${proto} "* ]]; then
      if [[ "$FORCE" != "1" || -z "${selected_map[$proto]:-}" ]]; then
        die "Порт ${pv} изменён (${old} -> ${!pv}), но протокол ${proto} уже установлен. Запустите с --force и выберите ${proto} (например: --force --protocols ${proto})."
      fi
    fi
  done
  if [[ "${NGINX_HTTP_PORT}" != "${SAVED_PORTS[NGINX_HTTP_PORT]:-${NGINX_HTTP_PORT}}" && -n "$DOMAIN" ]]; then
    for proto in trojan vision xhttp anytls naive ws grpc hysteria2; do
      if [[ " ${INSTALLED} " == *" ${proto} "* ]]; then
        die "NGINX_HTTP_PORT нельзя менять после установки TLS-протоколов: это сломает ACME/продление. Для смены потребуется ручная перенастройка certbot."
      fi
    done
  fi
}

ensure_secrets() {
  [[ -n "$VLESS_UUID" ]] || VLESS_UUID=$(random_uuid)
  [[ -n "$VLESS_PATH" ]] || VLESS_PATH="/$(random_hex 8)"
  [[ -n "$TROJAN_PASSWORD" ]] || TROJAN_PASSWORD=$(random_hex 16)
  [[ -n "$ANYTLS_PASSWORD" ]] || ANYTLS_PASSWORD=$(random_hex 16)
  [[ -n "$NAIVE_PASSWORD" ]] || NAIVE_PASSWORD=$(random_hex 16)
  [[ -n "$GRPC_SERVICE" ]] || GRPC_SERVICE="grpc-$(random_hex 8)"
  [[ -n "$HY2_PASSWORD" ]] || HY2_PASSWORD=$(random_hex 16)
  [[ -n "$HY2_OBFS_PASSWORD" ]] || HY2_OBFS_PASSWORD=$(random_hex 16)
  [[ -n "$MIERU_PASSWORD" ]] || MIERU_PASSWORD=$(random_hex 16)
}

reality_keygen_output_parse() {
  # Возвращает две строки: private, public. Поддерживает старый и новый вывод xray x25519.
  local out="$1"
  local priv pub
  priv=$(printf '%s\n' "$out" | awk -F ':[[:space:]]*' '
    { k=tolower($1); gsub(/[[:space:]]+$/, "", k) }
    k=="privatekey" || k=="private key" { val=$2; sub(/[[:space:]].*$/, "", val); print val; exit }')
  pub=$(printf '%s\n' "$out" | awk -F ':[[:space:]]*' '
    { k=tolower($1); gsub(/[[:space:]]+$/, "", k) }
    k ~ /^password/ || k=="public key" || k=="publickey" { val=$2; sub(/[[:space:]].*$/, "", val); print val; exit }')
  [[ -n "$priv" && -n "$pub" ]] || return 1
  printf '%s\n%s\n' "$priv" "$pub"
}

ensure_reality_secrets() {
  # Генерирует/сохраняет X25519-ключи, shortId и SNI для REALITY.
  # Существующие ключи не перегенерируются (иначе сломались бы клиентские ссылки).
  [[ -n "$REALITY_SNI" ]] || REALITY_SNI="www.microsoft.com"
  validate_domain "$REALITY_SNI" || die "REALITY: некорректный --reality-sni '${REALITY_SNI}' (нужен домен-маскировка, например www.microsoft.com)"
  if [[ -z "$REALITY_SHORT_ID" ]]; then
    REALITY_SHORT_ID=$(random_hex 8) || die "REALITY: не удалось сгенерировать shortId"
  fi
  if [[ -n "$REALITY_PRIVATE_KEY" || -n "$REALITY_PUBLIC_KEY" ]]; then
    [[ -n "$REALITY_PRIVATE_KEY" && -n "$REALITY_PUBLIC_KEY" ]] \
      || die "REALITY: в state.env заполнен только один из ключей (REALITY_PRIVATE_KEY/REALITY_PUBLIC_KEY) — восстановите state из бэкапа"
    return 0
  fi
  local out priv pub
  if command -v xray >/dev/null 2>&1; then
    out=$(xray x25519 2>/dev/null || true)
    if out=$(reality_keygen_output_parse "$out"); then
      priv=$(printf '%s\n' "$out" | sed -n '1p')
      pub=$(printf '%s\n' "$out" | sed -n '2p')
    else
      priv=""; pub=""
    fi
  fi
  if [[ -z "${priv:-}" || -z "${pub:-}" ]]; then
    # Fallback для dry-run/без xray: openssl X25519 -> raw base64url.
    local tmpkey
    tmpkey=$(mktemp /tmp/reality-key.XXXXXX.pem) || die "REALITY: mktemp не удался"
    if openssl genpkey -algorithm X25519 -out "$tmpkey" >/dev/null 2>&1; then
      priv=$(openssl pkey -in "$tmpkey" -outform DER 2>/dev/null | tail -c 32 | base64 -w0 2>/dev/null | tr '+/' '-_' | tr -d '=')
      pub=$(openssl pkey -in "$tmpkey" -pubout -outform DER 2>/dev/null | tail -c 32 | base64 -w0 2>/dev/null | tr '+/' '-_' | tr -d '=')
    fi
    rm -f "$tmpkey"
  fi
  [[ -n "${priv:-}" && -n "${pub:-}" ]] || die "REALITY: не удалось сгенерировать X25519-ключи (нужен xray или openssl 3)"
  REALITY_PRIVATE_KEY="$priv"
  REALITY_PUBLIC_KEY="$pub"
  ok "REALITY: сгенерированы X25519-ключи (SNI ${REALITY_SNI})"
}

assert_existing_secret_state() {
  local existing=" ${INSTALLED} ${INSTALLED_NOW} "
  local missing=0
  if [[ "$existing" == *" mieru "* && -z "$MIERU_PASSWORD" ]]; then missing=1; fi
  if [[ "$existing" == *" hysteria2 "* && ( -z "$HY2_PASSWORD" || -z "$HY2_OBFS_PASSWORD" || -z "$HY2_CERT_MODE" ) ]]; then missing=1; fi
  if [[ "$existing" == *" trojan "* && -z "$TROJAN_PASSWORD" ]]; then missing=1; fi
  if [[ "$existing" == *" vision "* || "$existing" == *" xhttp "* || "$existing" == *" ws "* || "$existing" == *" grpc "* ]]; then
    [[ -n "$VLESS_UUID" ]] || missing=1
  fi
  if [[ "$existing" == *" xhttp "* || "$existing" == *" ws "* ]]; then
    [[ -n "$VLESS_PATH" ]] || missing=1
  fi
  if [[ "$existing" == *" grpc "* && -z "$GRPC_SERVICE" ]]; then missing=1; fi
  if [[ "$existing" == *" anytls "* && -z "$ANYTLS_PASSWORD" ]]; then missing=1; fi
  if [[ "$existing" == *" naive "* && -z "$NAIVE_PASSWORD" ]]; then missing=1; fi
  if [[ "$existing" == *" reality "* && ( -z "$REALITY_PRIVATE_KEY" || -z "$REALITY_PUBLIC_KEY" || -z "$REALITY_SHORT_ID" || -z "$REALITY_SNI" ) ]]; then
    missing=1
  fi
  if [[ "$missing" == "1" ]]; then
    die "Обнаружены установленные протоколы, но в ${STATE_FILE} нет нужных секретов. Новые пароли/UUID не генерирую: это сломало бы активные конфиги. Восстановите state.env из бэкапа; для чистой переустановки сначала удалите старые конфиги/сервисы."
  fi
}

# ------------------------------ группы / пользователи ------------------------
ensure_tls_group() {
  if [[ "$DRY_RUN" == "1" ]]; then return 0; fi
  getent group ma-proxy-tls >/dev/null 2>&1 || groupadd --system ma-proxy-tls
}

add_user_to_tls_group() {
  local user="$1"
  if [[ "$DRY_RUN" == "1" ]]; then return 0; fi
  if id "$user" >/dev/null 2>&1 && getent group ma-proxy-tls >/dev/null 2>&1; then
    usermod -aG ma-proxy-tls "$user" 2>/dev/null || true
  fi
}

gen_selfsigned_cert() {
  local cn="$1" crt="$2" key="$3" san="$4"
  mkdir -p "$(dirname "$crt")" "$(dirname "$key")"
  openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 \
    -keyout "$key" -out "$crt" -subj "/CN=${cn}" \
    -addext "subjectAltName=${san}" >/dev/null 2>&1
  chmod 640 "$crt" "$key" 2>/dev/null || true
  if [[ "$DRY_RUN" != "1" ]] && getent group ma-proxy-tls >/dev/null 2>&1; then
    chgrp ma-proxy-tls "$crt" "$key" 2>/dev/null || true
  fi
}

# ------------------------------ определение установленного -------------------
INSTALLED_NOW=""

detect_installed() {
  local list=() p
  if [[ "$DRY_RUN" == "1" ]]; then
    list=()
    if [[ " ${INSTALLED:-} " == *" ssh "* ]]; then list+=(ssh); fi
    if [[ -f "$MIERU_JSON" ]]; then list+=(mieru); fi
    if [[ -f "$HY2_CONFIG" ]]; then list+=(hysteria2); fi
    if [[ -f "$XRAY_CONFIG" ]] && command -v jq >/dev/null 2>&1; then
      if jq -e '.inbounds[]? | select(.tag=="trojan-tls")' "$XRAY_CONFIG" >/dev/null 2>&1; then list+=(trojan); fi
      if jq -e '.inbounds[]? | select(.tag=="vless-tls-vision")' "$XRAY_CONFIG" >/dev/null 2>&1; then list+=(vision); fi
      if jq -e '.inbounds[]? | select(.tag=="vless-tls-xhttp")' "$XRAY_CONFIG" >/dev/null 2>&1; then list+=(xhttp); fi
      if jq -e '.inbounds[]? | select(.tag=="vless-tls-ws")' "$XRAY_CONFIG" >/dev/null 2>&1; then list+=(ws); fi
      if jq -e '.inbounds[]? | select(.tag=="vless-tls-grpc")' "$XRAY_CONFIG" >/dev/null 2>&1; then list+=(grpc); fi
      if jq -e '.inbounds[]? | select(.tag=="vless-reality-vision")' "$XRAY_CONFIG" >/dev/null 2>&1; then list+=(reality); fi
    fi
    if [[ -f "$SINGBOX_CONFIG" ]] && command -v jq >/dev/null 2>&1 \
       && jq -e '.inbounds[]? | select(.type=="anytls")' "$SINGBOX_CONFIG" >/dev/null 2>&1; then
      list+=(anytls)
    fi
    if [[ -f "$CADDYFILE" ]]; then list+=(naive); fi
    INSTALLED_NOW="${list[*]}"
    return 0
  fi
  # SSH
  if service_active ssh || service_active sshd; then
    list+=(ssh)
  fi
  # Mieru
  if [[ -f "$MIERU_JSON" || -f /etc/mita/server.conf.pb ]] && service_active mita; then
    list+=(mieru)
  fi
  # Hysteria2
  if [[ -f "$HY2_CONFIG" ]] && service_active hysteria-server; then
    list+=(hysteria2)
  fi
  # Xray inbounds
  if [[ -f "$XRAY_CONFIG" ]] && service_active xray && command -v jq >/dev/null 2>&1; then
    if jq -e '.inbounds[]? | select(.tag=="trojan-tls")' "$XRAY_CONFIG" >/dev/null 2>&1; then list+=(trojan); fi
    if jq -e '.inbounds[]? | select(.tag=="vless-tls-vision")' "$XRAY_CONFIG" >/dev/null 2>&1; then list+=(vision); fi
    if jq -e '.inbounds[]? | select(.tag=="vless-tls-xhttp")' "$XRAY_CONFIG" >/dev/null 2>&1; then list+=(xhttp); fi
    if jq -e '.inbounds[]? | select(.tag=="vless-tls-ws")' "$XRAY_CONFIG" >/dev/null 2>&1; then list+=(ws); fi
    if jq -e '.inbounds[]? | select(.tag=="vless-tls-grpc")' "$XRAY_CONFIG" >/dev/null 2>&1; then list+=(grpc); fi
    if jq -e '.inbounds[]? | select(.tag=="vless-reality-vision")' "$XRAY_CONFIG" >/dev/null 2>&1; then list+=(reality); fi
  fi
  # AnyTLS
  if [[ -f "$SINGBOX_CONFIG" ]] && service_active sing-box \
     && command -v jq >/dev/null 2>&1 \
     && jq -e '.inbounds[]? | select(.type=="anytls")' "$SINGBOX_CONFIG" >/dev/null 2>&1; then
    list+=(anytls)
  fi
  # NaiveProxy
  if [[ -f "$CADDYFILE" ]] && service_active caddy-naive; then
    list+=(naive)
  fi
  INSTALLED_NOW="${list[*]}"
}

is_installed() {
  local id="$1"
  [[ " ${INSTALLED_NOW} " == *" ${id} "* ]]
}

mark_installed() {
  local id="$1"
  case " ${INSTALLED} " in
    *" ${id} "*) ;;
    *) INSTALLED="${INSTALLED:+$INSTALLED }${id}" ;;
  esac
  case " ${INSTALLED_NOW} " in
    *" ${id} "*) ;;
    *) INSTALLED_NOW="${INSTALLED_NOW:+$INSTALLED_NOW }${id}" ;;
  esac
  save_state
}

# ------------------------------ домен и DNS ----------------------------------
resolve_domain() {
  local interactive=0
  if [[ -t 0 ]]; then interactive=1; fi

  if [[ -n "$DOMAIN_ARG" ]]; then
    DOMAIN="$DOMAIN_ARG"
  elif [[ "$NO_DOMAIN" == "1" ]]; then
    DOMAIN=""
  elif [[ -n "$DOMAIN" ]]; then
    if [[ "$interactive" == "1" && "$LIST_ONLY" != "1" && "$ASSUME_YES" != "1" ]]; then
      if ! ask_yes_no "Использовать сохранённый домен ${DOMAIN}?" "y"; then
        DOMAIN=""
      fi
    fi
  elif [[ "$interactive" == "1" && "$LIST_ONLY" != "1" ]]; then
    if ask_yes_no "Есть домен, указывающий на этот сервер? (если нет — будут доступны SSH, Mieru, Hysteria2)" "n"; then
      read -r -p "Домен: " DOMAIN || true
    else
      DOMAIN=""
    fi
  fi

  DOMAIN="${DOMAIN// /}"
  if [[ -n "$DOMAIN" ]]; then
    validate_domain "$DOMAIN" || die "Некорректный домен: ${DOMAIN}"
    if [[ -n "$EMAIL_ARG" ]]; then
      EMAIL="$EMAIL_ARG"
    fi
    if [[ -z "$EMAIL" && "$interactive" == "1" && "$LIST_ONLY" != "1" && "$ASSUME_YES" != "1" ]]; then
      read -r -p "Email для Let's Encrypt (можно оставить пустым): " EMAIL || true
      EMAIL="${EMAIL// /}"
    fi
    if [[ -n "$EMAIL" && "$EMAIL" != *@* ]]; then
      die "Некорректный email: ${EMAIL}"
    fi
    if [[ "$DRY_RUN" != "1" && "$SKIP_DNS_CHECK" != "1" && "$LIST_ONLY" != "1" ]]; then
      if ! check_dns "$DOMAIN"; then
        warn "DNS: ${DOMAIN} не указывает на ${PUBLIC_IP}."
        if [[ "$interactive" == "1" && "$ASSUME_YES" != "1" ]]; then
          ask_yes_no "Продолжить всё равно? Сертификат Let's Encrypt может не выдаться" "n" \
            || die "Исправьте A-запись домена на ${PUBLIC_IP} и повторите запуск."
        else
          die "DNS не указывает на ${PUBLIC_IP}. Исправьте A-запись или добавьте --skip-dns-check."
        fi
      fi
    fi
  else
    EMAIL=""
  fi
}

# ------------------------------ TLS / Let's Encrypt --------------------------
html_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'
}

apply_decoy_site_source() {
  # --decoy-site <dir>: копируем собственный статический сайт в state,
  # чтобы он пережил повторный запуск/перенос контейнера.
  [[ -n "${DECOY_SITE_ARG:-}" ]] || return 0
  local src custom_dir
  [[ -d "$DECOY_SITE_ARG" ]] || die "--decoy-site: каталог не найден: ${DECOY_SITE_ARG}"
  [[ -f "${DECOY_SITE_ARG}/index.html" ]] || die "--decoy-site: нет ${DECOY_SITE_ARG}/index.html"
  src=$(cd "$DECOY_SITE_ARG" && pwd) || die "--decoy-site: не удалось открыть каталог ${DECOY_SITE_ARG}"
  custom_dir="${STATE_DIR}/decoy-site"
  if [[ "$src" != "$custom_dir" ]]; then
    mkdir -p "$STATE_DIR" || die "Не удалось создать ${STATE_DIR}"
    rm -rf "$custom_dir" || die "Не удалось очистить ${custom_dir}"
    mkdir -p "$custom_dir" || die "Не удалось создать ${custom_dir}"
    cp -a "${src}/." "$custom_dir/" || die "Не удалось скопировать сайт-заглушку из ${src}"
  fi
  chmod -R u=rwX,go=rX "$custom_dir" 2>/dev/null || true
  DECOY_CUSTOM=1
  ok "Заглушка: используется собственный сайт (${src}); сохранён в ${custom_dir}"
}

write_decoy_site() {
  local custom_dir title desc title_html desc_html year
  custom_dir="${STATE_DIR}/decoy-site"
  mkdir -p "$DECOY_ROOT"
  if [[ "$DRY_RUN" != "1" ]]; then
    chmod 755 "$(dirname "$DECOY_ROOT")" 2>/dev/null || true
  fi
  chmod 755 "$DECOY_ROOT" 2>/dev/null || true
  if [[ "${DECOY_CUSTOM:-0}" == "1" && -s "${custom_dir}/index.html" ]]; then
    find "$DECOY_ROOT" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || true
    cp -a "${custom_dir}/." "${DECOY_ROOT}/" || die "Не удалось скопировать сайт-заглушку в ${DECOY_ROOT}"
    chmod -R u=rwX,go=rX "$DECOY_ROOT" 2>/dev/null || true
    return 0
  fi
  if [[ "${DECOY_CUSTOM:-0}" == "1" ]]; then
    warn "Собственный сайт-заглушка не найден в ${custom_dir}; генерирую стандартную страницу"
  fi
  title="${DECOY_TITLE:-${DOMAIN:-Site}}"
  desc="${DECOY_DESCRIPTION:-Personal page of ${DOMAIN:-this host}.}"
  title_html=$(html_escape "$title")
  desc_html=$(html_escape "$desc")
  year=$(date +%Y 2>/dev/null || echo 2026)
  cat > "${DECOY_ROOT}/index.html" <<EOF
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${title_html}</title>
<meta name="description" content="${desc_html}">
<style>
  body { margin: 0; font: 16px/1.65 -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; color: #1f2328; background: #f6f8fa; }
  main { max-width: 760px; margin: 48px auto; padding: 0 24px; }
  h1 { font-size: 30px; margin: 0 0 8px; }
  p, li { color: #444; }
  footer { margin-top: 48px; color: #888; font-size: 13px; }
</style>
</head>
<body>
<main>
  <h1>${title_html}</h1>
  <p>${desc_html}</p>
  <footer>&copy; ${year} ${title_html}</footer>
</main>
</body>
</html>
EOF
  chmod 644 "${DECOY_ROOT}/index.html" 2>/dev/null || true
}

write_cert_hook() {
  mkdir -p "$(dirname "$CERT_HOOK")"
  cat > "$CERT_HOOK" <<EOF
#!/usr/bin/env bash
set -euo pipefail
install -m 640 -o root -g ma-proxy-tls "/etc/letsencrypt/live/${DOMAIN}/fullchain.pem" "${TLS_DIR}/fullchain.pem"
install -m 640 -o root -g ma-proxy-tls "/etc/letsencrypt/live/${DOMAIN}/privkey.pem" "${TLS_DIR}/privkey.pem"
for s in xray hysteria-server sing-box caddy-naive; do
  if [ "\$(systemctl is-active "\$s" 2>/dev/null)" = "active" ]; then
    systemctl restart "\$s" >/dev/null 2>&1 || true
  fi
done
systemctl reload nginx >/dev/null 2>&1 || true
EOF
  chmod 700 "$CERT_HOOK"
}

write_nginx_site() {
  mkdir -p "$(dirname "$NGINX_SITE")" "$(dirname "$NGINX_LINK")" "$ACME_ROOT"
  chmod 755 "$(dirname "$ACME_ROOT")" 2>/dev/null || true
  chmod 755 "$ACME_ROOT" 2>/dev/null || true
  cat > "$NGINX_SITE" <<EOF
server {
    listen ${NGINX_HTTP_PORT};
$(v6_listen_directive "${NGINX_HTTP_PORT}")
    server_name ${DOMAIN};

    location ^~ /.well-known/acme-challenge/ {
        root ${ACME_ROOT};
        default_type "text/plain";
    }

    location / {
        root ${DECOY_ROOT};
        index index.html;
        try_files \$uri \$uri/ =404;
    }
}
EOF
  ln -sf "$NGINX_SITE" "$NGINX_LINK"
}

cert_matches_domain() {
  local crt="$1" domain="$2"
  [[ -f "$crt" ]] || return 1
  openssl x509 -in "$crt" -noout -ext subjectAltName 2>/dev/null | grep -E "DNS:${domain}\b" >/dev/null && return 0
  openssl x509 -in "$crt" -noout -subject 2>/dev/null | grep -E "CN=.*${domain}" >/dev/null && return 0
  return 1
}

setup_tls() {
  if [[ "$DRY_RUN" == "1" ]]; then
    mkdir -p "$TLS_DIR" "$DECOY_ROOT"
    gen_selfsigned_cert "$DOMAIN" "${TLS_DIR}/fullchain.pem" "${TLS_DIR}/privkey.pem" "DNS:${DOMAIN}"
    write_decoy_site
    CERT_MODE="letsencrypt"
    TLS_READY=1
    ok "TLS dry-run: тестовый сертификат для ${DOMAIN}"
    return 0
  fi

  info "Настройка TLS и сертификата Let's Encrypt..."
  local apt_log
  apt_log=$(mktemp /tmp/proxy-apt.XXXXXX.log)
  if ! apt_with_lock_wait "$apt_log" apt-get -o DPkg::Lock::Timeout=300 install -y --no-install-recommends nginx certbot; then
    tail -n 40 "$apt_log" >&2 || true
    rm -f "$apt_log"
    die "Не удалось установить nginx/certbot (причина выше)"
  fi
  rm -f "$apt_log"

  ensure_tls_group
  mkdir -p "$TLS_DIR" "$DECOY_ROOT" "$ACME_ROOT"
  chmod 755 "$(dirname "$ACME_ROOT")" 2>/dev/null || true
  chmod 755 "$ACME_ROOT" 2>/dev/null || true
  chmod 755 "$DECOY_ROOT" 2>/dev/null || true
  chown root:ma-proxy-tls "$TLS_DIR"
  chmod 750 "$TLS_DIR"
  write_decoy_site
  write_cert_hook
  mkdir -p /etc/letsencrypt/renewal-hooks/deploy
  cp -f "$CERT_HOOK" "/etc/letsencrypt/renewal-hooks/deploy/${TLS_HOOK_NAME}.sh"
  chmod 700 "/etc/letsencrypt/renewal-hooks/deploy/${TLS_HOOK_NAME}.sh"
  write_nginx_site

  rm -f /etc/nginx/sites-enabled/default
  nginx -t >/dev/null 2>&1 || { nginx -t || true; die "nginx: ошибка конфигурации"; }
  systemctl enable nginx >/dev/null 2>&1 || true
  if ! systemctl restart nginx; then
    journalctl -u nginx -n 20 --no-pager 2>/dev/null || true
    die "nginx не запустился (проверьте, не занят ли порт ${NGINX_HTTP_PORT})"
  fi

  if ! ss -lnt 2>/dev/null | awk 'NR>1 {print $4}' | grep -E "[:.]${NGINX_HTTP_PORT}$" >/dev/null; then
    warn "nginx не слушает порт ${NGINX_HTTP_PORT}"
    ss -lntp 2>/dev/null | grep ":${NGINX_HTTP_PORT} " || true
    die "Порт ${NGINX_HTTP_PORT} не слушается nginx — проверьте nginx и конфликт портов"
  fi
  mkdir -p "${ACME_ROOT}/.well-known/acme-challenge"
  chmod 755 "${ACME_ROOT}/.well-known" "${ACME_ROOT}/.well-known/acme-challenge" 2>/dev/null || true
  printf 'ok\n' > "${ACME_ROOT}/.well-known/acme-challenge/proxy-test.txt"
  chmod 644 "${ACME_ROOT}/.well-known/acme-challenge/proxy-test.txt" 2>/dev/null || true
  local acme_code
  acme_code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 -H "Host: ${DOMAIN}" "http://127.0.0.1:${NGINX_HTTP_PORT}/.well-known/acme-challenge/proxy-test.txt" 2>/dev/null || true)
  if [[ "$acme_code" != "200" ]]; then
    warn "Локальная проверка ACME не прошла (HTTP ${acme_code:-000}): nginx не отдаёт файл на порту ${NGINX_HTTP_PORT}"
    ls -ld "$ACME_ROOT" "${ACME_ROOT}/.well-known" "${ACME_ROOT}/.well-known/acme-challenge" 2>/dev/null || true
    ls -l "${ACME_ROOT}/.well-known/acme-challenge/proxy-test.txt" 2>/dev/null || true
    systemctl status nginx --no-pager -l 2>/dev/null | head -n 15 || true
    rm -f "${ACME_ROOT}/.well-known/acme-challenge/proxy-test.txt"
    die "Проверьте nginx и порт ${NGINX_HTTP_PORT}"
  fi
  rm -f "${ACME_ROOT}/.well-known/acme-challenge/proxy-test.txt"

  if cert_matches_domain "${TLS_DIR}/fullchain.pem" "$DOMAIN" \
     && openssl x509 -in "${TLS_DIR}/fullchain.pem" -noout -checkend 604800 >/dev/null 2>&1; then
    ok "Сертификат для ${DOMAIN} уже есть"
  else
    local -a cert_args=(certonly --webroot -w "$ACME_ROOT" -d "$DOMAIN" --non-interactive --agree-tos --deploy-hook "$CERT_HOOK")
    if [[ -n "$EMAIL" ]]; then
      cert_args+=(--email "$EMAIL")
    else
      cert_args+=(--register-unsafely-without-email)
    fi
    if ! certbot "${cert_args[@]}"; then
      warn "Диагностика certbot:"
      if ss -lnt 2>/dev/null | awk 'NR>1 {print $4}' | grep -E "[:.]${NGINX_HTTP_PORT}$" >/dev/null; then
        warn "  nginx слушает порт ${NGINX_HTTP_PORT}"
      else
        warn "  nginx НЕ слушает порт ${NGINX_HTTP_PORT}"
      fi
      local http_code
      http_code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 8 "http://${DOMAIN}/.well-known/acme-challenge/" 2>/dev/null || true)
      if [[ "$http_code" =~ ^[234][0-9][0-9]$ ]]; then
        warn "  http://${DOMAIN} отвечает (код ${http_code})"
      else
        warn "  http://${DOMAIN} снаружи недоступен (код ${http_code:-000}) — откройте TCP ${NGINX_HTTP_PORT} в firewall провайдера/на хосте"
      fi
      die "Не удалось получить сертификат Let's Encrypt. Проверьте DNS, порт ${NGINX_HTTP_PORT} и firewall провайдера."
    fi
    "$CERT_HOOK"
  fi

  [[ -f "${TLS_DIR}/fullchain.pem" && -f "${TLS_DIR}/privkey.pem" ]] || die "Сертификаты не найдены в ${TLS_DIR}"
  chown root:ma-proxy-tls "${TLS_DIR}/fullchain.pem" "${TLS_DIR}/privkey.pem"
  chmod 640 "${TLS_DIR}/fullchain.pem" "${TLS_DIR}/privkey.pem"
  CERT_MODE="letsencrypt"
  TLS_READY=1
  ok "TLS готов: ${DOMAIN}"
}

# ------------------------------ базовые пакеты -------------------------------
# apt-get с повтором при занятых блокировках (apt-daily/unattended-upgrades):
# DPkg::Lock::Timeout ждёт только dpkg-frontend, а lock кэша архивов/списков
# приходится пережидать повтором.
apt_with_lock_wait() {
  local logf="$1"; shift
  local attempt=0
  export DEBIAN_FRONTEND=noninteractive
  while :; do
    if "$@" >>"$logf" 2>&1; then return 0; fi
    if (( attempt < 36 )) && grep -qE 'Could not get lock|Unable to lock|is another process using it|Could not open lock file' "$logf" 2>/dev/null; then
      attempt=$((attempt + 1))
      sleep 10
      continue
    fi
    return 1
  done
}

install_base_packages() {
  if [[ "$DRY_RUN" == "1" ]]; then return 0; fi
  info "Установка базовых пакетов..."
  export DEBIAN_FRONTEND=noninteractive
  local -a pkgs=(curl ca-certificates jq openssl tar xz-utils unzip qrencode iproute2)
  local apt_log
  apt_log=$(mktemp /tmp/proxy-apt.XXXXXX.log)
  if ! apt_with_lock_wait "$apt_log" apt-get -o DPkg::Lock::Timeout=300 update -y; then
    tail -n 40 "$apt_log" >&2 || true
    rm -f "$apt_log"
    die "apt-get update не удался (причина выше)"
  fi
  if ! apt_with_lock_wait "$apt_log" apt-get -o DPkg::Lock::Timeout=300 install -y --no-install-recommends "${pkgs[@]}"; then
    tail -n 60 "$apt_log" >&2 || true
    rm -f "$apt_log"
    die "Не удалось установить базовые пакеты (причина выше)"
  fi
  rm -f "$apt_log"
  ok "Базовые пакеты установлены"
}

# ------------------------------ Xray-core ------------------------------------
install_xray_core() {
  if [[ "$DRY_RUN" != "1" ]]; then
    if ! command -v xray >/dev/null 2>&1; then
      info "Установка Xray-core..."
      local s log
      s=$(mktemp /tmp/xray-install.XXXXXX.sh)
      log=$(mktemp /tmp/xray-install.XXXXXX.log)
      if ! curl -fsSL --retry 3 -o "$s" https://github.com/XTLS/Xray-install/raw/main/install-release.sh; then
        rm -f "$s" "$log"
        die "Не удалось скачать установщик Xray"
      fi
      if ! bash "$s" install >"$log" 2>&1; then
        tail -n 30 "$log" >&2 || true
        rm -f "$s" "$log"
        die "Не удалось установить Xray-core"
      fi
      rm -f "$s" "$log"
      ok "Xray-core установлен"
    fi
    ensure_tls_group
    add_user_to_tls_group xray
    command -v xray >/dev/null 2>&1 || die "xray не найден"
  fi
}

build_xray_inbounds_json() {
  local -a items=()
  local p
  for p in "$@"; do
    case "$p" in
      trojan)
        items+=("$(jq -n --arg pw "$TROJAN_PASSWORD" --argjson port "$TROJAN_PORT" --arg listen "$BIND_ADDR" \
          --arg cert "${TLS_DIR}/fullchain.pem" --arg key "${TLS_DIR}/privkey.pem" '
          {
            "tag": "trojan-tls",
            "listen": $listen,
            "port": $port,
            "protocol": "trojan",
            "settings": {"clients": [{"password": $pw}]},
            "streamSettings": {
              "network": "tcp",
              "security": "tls",
              "tlsSettings": {
                "alpn": ["h2", "http/1.1"],
                "certificates": [{"certificateFile": $cert, "keyFile": $key}]
              }
            },
            "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"]}
          }')")
        ;;
      vision)
        items+=("$(jq -n --arg uuid "$VLESS_UUID" --argjson port "$VISION_PORT" --arg listen "$BIND_ADDR" \
          --arg cert "${TLS_DIR}/fullchain.pem" --arg key "${TLS_DIR}/privkey.pem" '
          {
            "tag": "vless-tls-vision",
            "listen": $listen,
            "port": $port,
            "protocol": "vless",
            "settings": {"clients": [{"id": $uuid, "email": "proxy-vision", "flow": "xtls-rprx-vision"}], "decryption": "none"},
            "streamSettings": {
              "network": "tcp",
              "security": "tls",
              "tlsSettings": {
                "rejectUnknownSni": true,
                "alpn": ["h2", "http/1.1"],
                "certificates": [{"certificateFile": $cert, "keyFile": $key}]
              }
            },
            "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"]}
          }')")
        ;;
      xhttp)
        items+=("$(jq -n --arg uuid "$VLESS_UUID" --argjson port "$XHTTP_TLS_PORT" \
          --arg path "$VLESS_PATH" --arg mode "$XHTTP_MODE" --arg listen "$BIND_ADDR" \
          --arg cert "${TLS_DIR}/fullchain.pem" --arg key "${TLS_DIR}/privkey.pem" '
          {
            "tag": "vless-tls-xhttp",
            "listen": $listen,
            "port": $port,
            "protocol": "vless",
            "settings": {"clients": [{"id": $uuid, "email": "proxy-xhttp"}], "decryption": "none"},
            "streamSettings": {
              "network": "xhttp",
              "security": "tls",
              "tlsSettings": {
                "rejectUnknownSni": true,
                "alpn": ["h2", "http/1.1"],
                "certificates": [{"certificateFile": $cert, "keyFile": $key}]
              },
              "xhttpSettings": {"path": $path, "mode": $mode}
            },
            "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"]}
          }')")
        ;;
      ws)
        items+=("$(jq -n --arg uuid "$VLESS_UUID" --argjson port "$WS_PORT" --arg listen "$BIND_ADDR" \
          --arg path "$VLESS_PATH" \
          --arg cert "${TLS_DIR}/fullchain.pem" --arg key "${TLS_DIR}/privkey.pem" '
          {
            "tag": "vless-tls-ws",
            "listen": $listen,
            "port": $port,
            "protocol": "vless",
            "settings": {"clients": [{"id": $uuid, "email": "proxy-ws"}], "decryption": "none"},
            "streamSettings": {
              "network": "ws",
              "security": "tls",
              "tlsSettings": {
                "rejectUnknownSni": true,
                "alpn": ["http/1.1"],
                "certificates": [{"certificateFile": $cert, "keyFile": $key}]
              },
              "wsSettings": {"path": $path}
            },
            "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"]}
          }')")
        ;;
      grpc)
        items+=("$(jq -n --arg uuid "$VLESS_UUID" --argjson port "$GRPC_PORT" \
          --arg svc "$GRPC_SERVICE" --arg listen "$BIND_ADDR" \
          --arg cert "${TLS_DIR}/fullchain.pem" --arg key "${TLS_DIR}/privkey.pem" '
          {
            "tag": "vless-tls-grpc",
            "listen": $listen,
            "port": $port,
            "protocol": "vless",
            "settings": {"clients": [{"id": $uuid, "email": "proxy-grpc"}], "decryption": "none"},
            "streamSettings": {
              "network": "grpc",
              "security": "tls",
              "tlsSettings": {
                "rejectUnknownSni": true,
                "alpn": ["h2"],
                "certificates": [{"certificateFile": $cert, "keyFile": $key}]
              },
              "grpcSettings": {"serviceName": $svc}
            },
            "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"]}
          }')")
        ;;
      reality)
        items+=("$(jq -n --arg uuid "$VLESS_UUID" --argjson port "$REALITY_PORT" \
          --arg listen "$BIND_ADDR" --arg priv "$REALITY_PRIVATE_KEY" \
          --arg sni "$REALITY_SNI" --arg dest "${REALITY_SNI}:443" \
          --arg sid "$REALITY_SHORT_ID" '
          {
            "tag": "vless-reality-vision",
            "listen": $listen,
            "port": $port,
            "protocol": "vless",
            "settings": {"clients": [{"id": $uuid, "email": "proxy-reality", "flow": "xtls-rprx-vision"}], "decryption": "none"},
            "streamSettings": {
              "network": "tcp",
              "security": "reality",
              "realitySettings": {
                "show": false,
                "dest": $dest,
                "xver": 0,
                "serverNames": [$sni],
                "privateKey": $priv,
                "shortIds": [$sid]
              }
            },
            "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"]}
          }')")
        ;;
    esac
  done
  if (( ${#items[@]} == 0 )); then
    printf '[]\n'
  else
    printf '%s\n' "${items[@]}" | jq -s '.'
  fi
}

apply_xray_inbounds() {
  local -a protos=("$@")
  (( ${#protos[@]} > 0 )) || return 0
  command -v jq >/dev/null 2>&1 || die "jq не установлен"
  local new_json tmp base log backup=""
  new_json=$(build_xray_inbounds_json "${protos[@]}")
  if [[ "$new_json" == "[]" ]]; then return 0; fi
  tmp=$(mktemp /tmp/xray-config.XXXXXX.json)
  base=$(mktemp /tmp/xray-base.XXXXXX.json)
  if [[ -f "$XRAY_CONFIG" ]]; then
    cp -a "$XRAY_CONFIG" "$base"
  else
    cat > "$base" <<'EOF'
{"log":{"loglevel":"warning"},"inbounds":[],"outbounds":[{"tag":"direct","protocol":"freedom","settings":{"domainStrategy":"UseIPv4"}},{"tag":"block","protocol":"blackhole","settings":{}}]}
EOF
  fi
  if ! jq --argjson new "$new_json" '
    ($new | map(.tag)) as $tags
    | (.inbounds = ((((.inbounds // []) | map(select(.tag as $t | ($tags | index($t)) | not))) + $new)))
    | (if (((.outbounds // []) | map(.tag) | index("direct")) != null) then .
       else .outbounds = ([{"tag":"direct","protocol":"freedom","settings":{"domainStrategy":"UseIPv4"}},{"tag":"block","protocol":"blackhole","settings":{}}] + (.outbounds // [])) end)
  ' "$base" > "$tmp"; then
    rm -f "$tmp" "$base"
    die "jq: не удалось обновить конфиг Xray"
  fi
  if [[ "$DRY_RUN" == "1" ]]; then
    if command -v xray >/dev/null 2>&1; then
      log=$(mktemp /tmp/xray-test.XXXXXX.log)
      if ! xray run -test -format=json -config "$tmp" >"$log" 2>&1; then
        cat "$log" >&2 || true
        rm -f "$tmp" "$base" "$log"
        die "Xray: конфигурация не прошла проверку"
      fi
      rm -f "$log"
    else
      warn "Xray dry-run: бинарник xray не установлен, проверка конфигурации пропущена"
    fi
    mkdir -p "$(dirname "$XRAY_CONFIG")"
    cp "$tmp" "$XRAY_CONFIG"
    rm -f "$tmp" "$base"
    ok "Xray dry-run: конфиг ${XRAY_CONFIG} (${protos[*]})"
    return 0
  fi
  log=$(mktemp /tmp/xray-test.XXXXXX.log)
  if ! xray run -test -format=json -config "$tmp" >"$log" 2>&1; then
    cat "$log" >&2 || true
    rm -f "$tmp" "$base" "$log"
    die "Xray: конфигурация не прошла проверку"
  fi
  rm -f "$log"
  mkdir -p "$(dirname "$XRAY_CONFIG")"
  backup=$(backup_file "$XRAY_CONFIG" "xray") || backup=""
  install -m 640 -o root -g xray "$tmp" "$XRAY_CONFIG"
  systemctl enable xray >/dev/null 2>&1 || true
  if ! systemctl restart xray || ! wait_service_active xray 24; then
    journalctl -u xray -n 30 --no-pager || true
    restore_backup_file "$backup" "$XRAY_CONFIG" 640 root xray
    systemctl restart xray >/dev/null 2>&1 || true
    wait_service_active xray 16 || true
    rm -f "$tmp" "$base"
    if [[ -n "$backup" ]]; then
      die "Xray не запустился; восстановлен предыдущий конфиг (${backup})"
    else
      die "Xray не запустился; новый конфиг удалён"
    fi
  fi
  ok "Xray: добавлены/обновлены входы: ${protos[*]}"
  rm -f "$tmp" "$base"
}

# ------------------------------ Hysteria2 ------------------------------------
install_hysteria2() {
  if [[ "$DRY_RUN" != "1" ]]; then
    if ! command -v hysteria >/dev/null 2>&1; then
      info "Установка Hysteria2..."
      local s log
      s=$(mktemp /tmp/hy2-install.XXXXXX.sh)
      log=$(mktemp /tmp/hy2-install.XXXXXX.log)
      if ! curl -fsSL --retry 3 -o "$s" https://get.hy2.sh/; then
        rm -f "$s" "$log"
        die "Не удалось скачать установщик Hysteria2"
      fi
      if ! bash "$s" >"$log" 2>&1; then
        tail -n 30 "$log" >&2 || true
        rm -f "$s" "$log"
        die "Не удалось установить Hysteria2"
      fi
      rm -f "$s" "$log"
      ok "Hysteria2 установлена"
    fi
    ensure_tls_group
    add_user_to_tls_group hysteria
    command -v hysteria >/dev/null 2>&1 || die "hysteria не найден"
  fi

  local cert key config_dir backup=""
  if [[ -n "$DOMAIN" ]]; then
    cert="${TLS_DIR}/fullchain.pem"
    key="${TLS_DIR}/privkey.pem"
    [[ -f "$cert" && -f "$key" ]] || die "Hysteria2: нет TLS-сертификата для ${DOMAIN}"
    HY2_CERT_MODE="letsencrypt"
  else
    cert="${TLS_DIR}/selfsigned.crt"
    key="${TLS_DIR}/selfsigned.key"
    mkdir -p "$TLS_DIR"
    if [[ "$DRY_RUN" != "1" ]]; then
      ensure_tls_group
      chown root:ma-proxy-tls "$TLS_DIR" 2>/dev/null || true
      chmod 750 "$TLS_DIR"
    fi
    if [[ ! -f "$cert" || ! -f "$key" ]]; then
      gen_selfsigned_cert "proxy.local" "$cert" "$key" "DNS:proxy.local,IP:${PUBLIC_IP}"
    fi
    HY2_CERT_MODE="selfsigned"
  fi
  if [[ "$DRY_RUN" != "1" ]]; then
    chown root:ma-proxy-tls "$cert" "$key" 2>/dev/null || true
    chmod 640 "$cert" "$key"
  fi

  mkdir -p "$(dirname "$HY2_CONFIG")"
  config_dir=$(dirname "$HY2_CONFIG")
  backup=$(backup_file "$HY2_CONFIG" "hysteria") || backup=""
  cat > "$HY2_CONFIG" <<EOF
listen: "${HY2_HOST}:${HY2_PORT}"

tls:
  cert: ${cert}
  key: ${key}
  sniGuard: strict

auth:
  type: password
  password: "${HY2_PASSWORD}"

obfs:
  type: salamander
  salamander:
    password: "${HY2_OBFS_PASSWORD}"

outbounds:
  - name: default
    type: direct
    direct:
      mode: 4
EOF
  if [[ "$DRY_RUN" == "1" ]]; then
    ok "Hysteria2 dry-run: конфиг ${HY2_CONFIG}"
    return 0
  fi
  chown root:hysteria "$(dirname "$HY2_CONFIG")" 2>/dev/null || true
  chmod 750 "$(dirname "$HY2_CONFIG")"
  chown root:hysteria "$HY2_CONFIG" 2>/dev/null || true
  chmod 640 "$HY2_CONFIG"
  systemctl enable hysteria-server >/dev/null 2>&1 || true
  if ! systemctl restart hysteria-server || ! wait_service_active hysteria-server 24 || ! wait_port_listening udp "$HY2_PORT" 24; then
    journalctl -u hysteria-server -n 30 --no-pager || true
    restore_backup_file "$backup" "$HY2_CONFIG" 640 root hysteria
    chmod 750 "$config_dir" 2>/dev/null || true
    chown root:hysteria "$config_dir" 2>/dev/null || true
    systemctl restart hysteria-server >/dev/null 2>&1 || true
    wait_service_active hysteria-server 16 || true
    if [[ -n "$backup" ]]; then
      die "Hysteria2 не запустилась; восстановлен предыдущий конфиг (${backup})"
    else
      die "Hysteria2 не запустилась; новый конфиг удалён"
    fi
  fi
  ok "Hysteria2 запущена (UDP ${HY2_PORT})"
}

# ------------------------------ Mieru / mita ---------------------------------
install_mieru() {
  if [[ "$DRY_RUN" != "1" ]]; then
    if ! command -v mita >/dev/null 2>&1; then
      info "Установка Mieru (mita)..."
      local arch rel url tmp log
      arch=$(arch_deb) || die "Mieru: неподдерживаемая архитектура"
      rel=$(curl -fsSL --retry 3 https://api.github.com/repos/enfein/mieru/releases/latest || true)
      url=$(printf '%s' "$rel" | jq -r --arg a "$arch" '[.assets[] | select(.name | test("^mita_[0-9.]+_" + $a + "\\.deb$"))][0].browser_download_url // empty' || true)
      [[ -n "$url" ]] || die "Mieru: не найден deb для ${arch}"
      tmp=$(mktemp /tmp/mita.XXXXXX.deb)
      log=$(mktemp /tmp/mita-install.XXXXXX.log)
      if ! curl -fsSL --retry 3 -o "$tmp" "$url"; then
        rm -f "$tmp" "$log"
        die "Mieru: не удалось скачать пакет"
      fi
      if ! DEBIAN_FRONTEND=noninteractive dpkg -i "$tmp" >"$log" 2>&1; then
        tail -n 20 "$log" >&2 || true
        rm -f "$tmp" "$log"
        die "Mieru: dpkg -i не удался"
      fi
      rm -f "$tmp" "$log"
      ok "Mieru (mita) установлена"
    fi
    id mita >/dev/null 2>&1 || die "Mieru: пользователь mita не создан"
  fi

  local config_dir backup=""
  mkdir -p "$(dirname "$MIERU_JSON")"
  config_dir=$(dirname "$MIERU_JSON")
  backup=$(backup_file "$MIERU_JSON" "mieru") || backup=""
  cat > "$MIERU_JSON" <<EOF
{
  "portBindings": [
    {"port": ${MIERU_PORT}, "protocol": "TCP"}
  ],
  "users": [
    {"name": "${MIERU_USER}", "password": "${MIERU_PASSWORD}"}
  ],
  "loggingLevel": "INFO",
  "mtu": 1400,
  "dns": {"dualStack": "ONLY_IPv4"}
}
EOF
  if [[ "$DRY_RUN" == "1" ]]; then
    ok "Mieru dry-run: конфиг ${MIERU_JSON}"
    return 0
  fi
  # Конфиг и каталог принадлежат root: сервисный пользователь mita не должен
  # иметь возможность подменить файл симлинком перед повторным запуском.
  chown root:mita "$config_dir" 2>/dev/null || true
  chmod 750 "$config_dir"
  chown root:mita "$MIERU_JSON"
  chmod 640 "$MIERU_JSON"

  # systemd unit: пакет обычно ставит свой; на всякий случай создаём fallback
  if ! systemctl list-unit-files 2>/dev/null | grep -E '^mita\.service' >/dev/null; then
    mkdir -p "$(dirname "$MIERU_UNIT")"
    cat > "$MIERU_UNIT" <<'EOF'
[Unit]
Description=Mieru proxy server
After=network-online.target network.service networking.service NetworkManager.service systemd-networkd.service
Wants=network-online.target
StartLimitBurst=5
StartLimitIntervalSec=60

[Service]
Type=exec
User=mita
Group=mita
AmbientCapabilities=CAP_NET_BIND_SERVICE
Environment="MITA_LOG_NO_TIMESTAMP=true"
ExecStartPre=+/usr/bin/mkdir -p /var/run/mita
ExecStartPre=+/usr/bin/chown -R mita:mita /var/run/mita
ExecStartPre=+/usr/bin/chmod 775 /var/run/mita
ExecStart=/usr/bin/mita run
Nice=-10
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
  fi

  mkdir -p "$(dirname "$MIERU_DROPIN")"
  cat > "$MIERU_DROPIN" <<EOF
[Service]
Environment="MITA_CONFIG_JSON_FILE=${MIERU_JSON}"
EOF
  systemctl daemon-reload
  systemctl enable mita >/dev/null 2>&1 || true
  if ! systemctl restart mita || ! wait_service_active mita 24 || ! wait_port_listening tcp "$MIERU_PORT" 24; then
    journalctl -u mita -n 30 --no-pager || true
    restore_backup_file "$backup" "$MIERU_JSON" 640 root mita
    chmod 750 "$config_dir" 2>/dev/null || true
    chown root:mita "$config_dir" 2>/dev/null || true
    systemctl restart mita >/dev/null 2>&1 || true
    wait_service_active mita 16 || true
    if [[ -n "$backup" ]]; then
      die "Mieru (mita) не запустилась; восстановлен предыдущий конфиг (${backup})"
    else
      die "Mieru (mita) не запустилась; новый конфиг удалён"
    fi
  fi
  ok "Mieru запущена (TCP ${MIERU_PORT})"
}

# ------------------------------ AnyTLS / sing-box ----------------------------
install_anytls() {
  if [[ "$DRY_RUN" != "1" ]]; then
    if ! command -v sing-box >/dev/null 2>&1; then
      info "Установка sing-box..."
      local arch rel url tmp log
      arch=$(arch_deb) || die "sing-box: неподдерживаемая архитектура"
      rel=$(curl -fsSL --retry 3 https://api.github.com/repos/SagerNet/sing-box/releases/latest || true)
      url=$(printf '%s' "$rel" | jq -r --arg a "$arch" '[.assets[] | select(.name | test("^sing-box_[0-9.]+_linux_" + $a + "\\.deb$"))][0].browser_download_url // empty' || true)
      [[ -n "$url" ]] || die "sing-box: не найден deb для ${arch}"
      tmp=$(mktemp /tmp/sing-box.XXXXXX.deb)
      log=$(mktemp /tmp/sing-box-install.XXXXXX.log)
      if ! curl -fsSL --retry 3 -o "$tmp" "$url"; then
        rm -f "$tmp" "$log"
        die "sing-box: не удалось скачать пакет"
      fi
      if ! DEBIAN_FRONTEND=noninteractive dpkg -i "$tmp" >"$log" 2>&1; then
        tail -n 20 "$log" >&2 || true
        rm -f "$tmp" "$log"
        die "sing-box: dpkg -i не удался"
      fi
      rm -f "$tmp" "$log"
      ok "sing-box установлен"
    fi
    ensure_tls_group
    add_user_to_tls_group sing-box
    command -v sing-box >/dev/null 2>&1 || die "sing-box не найден"
  fi

  local config_dir backup="" log=""
  mkdir -p "$(dirname "$SINGBOX_CONFIG")"
  config_dir=$(dirname "$SINGBOX_CONFIG")
  backup=$(backup_file "$SINGBOX_CONFIG" "sing-box") || backup=""
  cat > "$SINGBOX_CONFIG" <<EOF
{
  "log": {
    "level": "warn",
    "timestamp": true
  },
  "inbounds": [
    {
      "type": "anytls",
      "tag": "anytls-in",
      "listen": "${BIND_ADDR}",
      "listen_port": ${ANYTLS_PORT},
      "users": [
        {"name": "${ANYTLS_USER}", "password": "${ANYTLS_PASSWORD}"}
      ],
      "tls": {
        "enabled": true,
        "server_name": "${DOMAIN}",
        "certificate_path": "${TLS_DIR}/fullchain.pem",
        "key_path": "${TLS_DIR}/privkey.pem",
        "alpn": ["h2", "http/1.1"]
      }
    }
  ],
  "outbounds": [
    {"type": "direct", "tag": "direct"}
  ]
}
EOF
  if [[ "$DRY_RUN" == "1" ]]; then
    if command -v sing-box >/dev/null 2>&1; then
      log=$(mktemp /tmp/sing-box-check.XXXXXX.log)
      if ! sing-box check -c "$SINGBOX_CONFIG" >"$log" 2>&1; then
        cat "$log" >&2 || true
        rm -f "$log"
        die "sing-box: конфиг не прошёл проверку"
      fi
      rm -f "$log"
    else
      warn "AnyTLS dry-run: бинарник sing-box не установлен, проверка конфигурации пропущена"
    fi
    ok "AnyTLS dry-run: конфиг ${SINGBOX_CONFIG}"
    return 0
  fi
  log=$(mktemp /tmp/sing-box-check.XXXXXX.log)
  if ! sing-box check -c "$SINGBOX_CONFIG" >"$log" 2>&1; then
    cat "$log" >&2 || true
    restore_backup_file "$backup" "$SINGBOX_CONFIG" 640 root sing-box
    rm -f "$log"
    die "sing-box: конфиг не прошёл проверку; предыдущий конфиг восстановлен"
  fi
  rm -f "$log"
  chown root:sing-box "$config_dir" 2>/dev/null || true
  chmod 750 "$config_dir"
  chown root:sing-box "$SINGBOX_CONFIG" 2>/dev/null || true
  chmod 640 "$SINGBOX_CONFIG"
  systemctl enable sing-box >/dev/null 2>&1 || true
  if ! systemctl restart sing-box || ! wait_service_active sing-box 24 || ! wait_port_listening tcp "$ANYTLS_PORT" 24; then
    journalctl -u sing-box -n 30 --no-pager || true
    restore_backup_file "$backup" "$SINGBOX_CONFIG" 640 root sing-box
    chmod 750 "$config_dir" 2>/dev/null || true
    chown root:sing-box "$config_dir" 2>/dev/null || true
    systemctl restart sing-box >/dev/null 2>&1 || true
    wait_service_active sing-box 16 || true
    if [[ -n "$backup" ]]; then
      die "sing-box не запустился; восстановлен предыдущий конфиг (${backup})"
    else
      die "sing-box не запустился; новый конфиг удалён"
    fi
  fi
  ok "AnyTLS запущен (TCP ${ANYTLS_PORT})"
}

# ------------------------------ NaiveProxy / Caddy ---------------------------
install_naive() {
  if [[ "$DRY_RUN" != "1" ]]; then
    if ! command -v caddy >/dev/null 2>&1 || ! caddy list-modules 2>/dev/null | grep -E 'http.handlers.forward_proxy' >/dev/null; then
      info "Установка Caddy с forwardproxy (NaiveProxy)..."
      local rel url tmpdir bin
      rel=$(curl -fsSL --retry 3 https://api.github.com/repos/klzgrad/forwardproxy/releases/latest || true)
      url=$(printf '%s' "$rel" | jq -r '[.assets[] | select(.name == "caddy-forwardproxy-naive.tar.xz")][0].browser_download_url // empty' || true)
      [[ -n "$url" ]] || die "NaiveProxy: не найден релиз caddy-forwardproxy-naive"
      tmpdir=$(mktemp -d /tmp/caddy-naive.XXXXXX)
      if ! curl -fsSL --retry 3 -o "$tmpdir/caddy.tar.xz" "$url"; then
        rm -rf "$tmpdir"
        die "NaiveProxy: не удалось скачать Caddy"
      fi
      if ! tar -xf "$tmpdir/caddy.tar.xz" -C "$tmpdir"; then
        rm -rf "$tmpdir"
        die "NaiveProxy: не удалось распаковать Caddy"
      fi
      bin=$(find "$tmpdir" -maxdepth 2 -type f -name caddy | head -n 1 || true)
      if [[ -z "$bin" ]]; then
        rm -rf "$tmpdir"
        die "NaiveProxy: бинарник caddy не найден в архиве"
      fi
      local want_machine actual_machine
      case "$(uname -m)" in
        x86_64|amd64) want_machine=62 ;;
        aarch64|arm64) want_machine=183 ;;
        *) rm -rf "$tmpdir"; die "NaiveProxy: неподдерживаемая архитектура $(uname -m)" ;;
      esac
      actual_machine=$(od -An -tu2 -j18 -N2 "$bin" 2>/dev/null | tr -d '[:space:]' || true)
      if [[ "$actual_machine" != "$want_machine" ]]; then
        rm -rf "$tmpdir"
        die "NaiveProxy: загруженный caddy не соответствует архитектуре $(uname -m) (e_machine=${actual_machine:-?}, ожидается ${want_machine})"
      fi
      install -m 0755 "$bin" /usr/local/bin/caddy
      rm -rf "$tmpdir"
      ok "Caddy (forwardproxy-naive) установлен"
    fi
    if ! id caddy >/dev/null 2>&1; then
      useradd --system --no-create-home --home-dir /var/lib/caddy --shell /usr/sbin/nologin caddy 2>/dev/null || true
    fi
    ensure_tls_group
    add_user_to_tls_group caddy
    mkdir -p /var/lib/caddy
    chown -R caddy:caddy /var/lib/caddy 2>/dev/null || true
    command -v caddy >/dev/null 2>&1 || die "caddy не найден"
  fi

  local config_dir backup="" log=""
  mkdir -p "$(dirname "$CADDYFILE")"
  config_dir=$(dirname "$CADDYFILE")
  backup=$(backup_file "$CADDYFILE" "caddy") || backup=""
  cat > "$CADDYFILE" <<EOF
{
    admin off
    auto_https off
    order forward_proxy before file_server
}
:${NAIVE_PORT} {
    tls ${TLS_DIR}/fullchain.pem ${TLS_DIR}/privkey.pem
    forward_proxy {
        basic_auth ${NAIVE_USER} ${NAIVE_PASSWORD}
        hide_ip
        hide_via
        probe_resistance
    }
    file_server {
        root ${DECOY_ROOT}
    }
}
EOF
  if [[ "$DRY_RUN" == "1" ]]; then
    if command -v caddy >/dev/null 2>&1; then
      log=$(mktemp /tmp/caddy-validate.XXXXXX.log)
      if ! caddy validate --config "$CADDYFILE" --adapter caddyfile >"$log" 2>&1; then
        cat "$log" >&2 || true
        rm -f "$log"
        die "NaiveProxy: Caddyfile не прошёл проверку"
      fi
      rm -f "$log"
    else
      warn "NaiveProxy dry-run: бинарник caddy не установлен, проверка конфигурации пропущена"
    fi
    ok "NaiveProxy dry-run: конфиг ${CADDYFILE}"
    return 0
  fi
  log=$(mktemp /tmp/caddy-validate.XXXXXX.log)
  if ! caddy validate --config "$CADDYFILE" --adapter caddyfile >"$log" 2>&1; then
    cat "$log" >&2 || true
    restore_backup_file "$backup" "$CADDYFILE" 640 root caddy
    rm -f "$log"
    die "NaiveProxy: Caddyfile не прошёл проверку; предыдущий конфиг восстановлен"
  fi
  rm -f "$log"
  chown root:caddy "$config_dir" 2>/dev/null || true
  chmod 750 "$config_dir"
  chown root:caddy "$CADDYFILE" 2>/dev/null || true
  chmod 640 "$CADDYFILE"
  mkdir -p "$(dirname "$CADDY_UNIT")"
  cat > "$CADDY_UNIT" <<'EOF'
[Unit]
Description=Caddy (NaiveProxy forwardproxy)
After=network-online.target
Wants=network-online.target

[Service]
User=caddy
Group=caddy
Environment=HOME=/var/lib/caddy
ExecStart=/usr/local/bin/caddy run --config /etc/caddy/Caddyfile --adapter caddyfile
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "$CADDY_UNIT"
  systemctl daemon-reload
  systemctl enable caddy-naive >/dev/null 2>&1 || true
  if ! systemctl restart caddy-naive || ! wait_service_active caddy-naive 24 || ! wait_port_listening tcp "$NAIVE_PORT" 24; then
    journalctl -u caddy-naive -n 30 --no-pager || true
    restore_backup_file "$backup" "$CADDYFILE" 640 root caddy
    chmod 750 "$config_dir" 2>/dev/null || true
    chown root:caddy "$config_dir" 2>/dev/null || true
    systemctl restart caddy-naive >/dev/null 2>&1 || true
    wait_service_active caddy-naive 16 || true
    if [[ -n "$backup" ]]; then
      die "NaiveProxy (caddy-naive) не запустился; восстановлен предыдущий конфиг (${backup})"
    else
      die "NaiveProxy (caddy-naive) не запустился; новый конфиг удалён"
    fi
  fi
  ok "NaiveProxy запущен (TCP ${NAIVE_PORT})"
}

# ------------------------------ SSH ------------------------------------------
install_ssh() {
  local ssh_bin
  ssh_bin=$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)
  if [[ "$DRY_RUN" != "1" ]]; then
    if [[ ! -x "$ssh_bin" ]]; then
      local ssh_apt_log
      ssh_apt_log=$(mktemp /tmp/proxy-apt.XXXXXX.log)
      if ! apt_with_lock_wait "$ssh_apt_log" apt-get -o DPkg::Lock::Timeout=300 install -y --no-install-recommends openssh-server; then
        tail -n 40 "$ssh_apt_log" >&2 || true
        rm -f "$ssh_apt_log"
        die "Не удалось установить openssh-server (SSH обязателен; причина выше)"
      fi
      rm -f "$ssh_apt_log"
      ssh_bin=$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)
    fi
    # Разрешаем TCP forwarding: он нужен для ssh -D (SOCKS5)
    if "$ssh_bin" -T >/dev/null 2>&1; then
      local sshd_t fwd_conf="/etc/ssh/sshd_config.d/00-ma-proxy-installer-forwarding.conf" fwd_backup=""
      sshd_t=$("$ssh_bin" -T 2>/dev/null || true)
      if ! printf '%s\n' "$sshd_t" | grep -i '^allowtcpforwarding yes' >/dev/null; then
        mkdir -p /etc/ssh/sshd_config.d
        if [[ -f "$fwd_conf" ]]; then
          fwd_backup=$(backup_file "$fwd_conf" "ssh-forwarding") || fwd_backup=""
        fi
        printf 'AllowTcpForwarding yes\n' > "$fwd_conf"
        chmod 600 "$fwd_conf"
        if ! "$ssh_bin" -t >/dev/null 2>&1; then
          if [[ -n "$fwd_backup" ]]; then cp -a "$fwd_backup" "$fwd_conf"; else rm -f "$fwd_conf"; fi
          die "sshd: drop-in AllowTcpForwarding не прошёл sshd -t"
        fi
        if service_active ssh; then
          systemctl reload ssh >/dev/null 2>&1 || die "sshd: не удалось перезагрузить ssh для AllowTcpForwarding"
        elif service_active sshd; then
          systemctl reload sshd >/dev/null 2>&1 || die "sshd: не удалось перезагрузить sshd для AllowTcpForwarding"
        fi
        sleep 0.5
        sshd_t=$("$ssh_bin" -T 2>/dev/null || true)
        if ! grep -iq '^allowtcpforwarding yes' <<< "$sshd_t"; then
          if [[ -n "$fwd_backup" ]]; then cp -a "$fwd_backup" "$fwd_conf"; else rm -f "$fwd_conf"; fi
          die "sshd: AllowTcpForwarding остался выключенным — проверьте более ранние drop-in файлы"
        fi
      fi
    fi
    systemctl enable ssh >/dev/null 2>&1 || systemctl enable sshd >/dev/null 2>&1 || true
    systemctl start ssh >/dev/null 2>&1 || systemctl start sshd >/dev/null 2>&1 || true
    if ! service_active ssh && ! service_active sshd; then
      journalctl -u ssh -n 10 --no-pager 2>/dev/null || journalctl -u sshd -n 10 --no-pager 2>/dev/null || true
      die "SSH (sshd) не активен, а SSH обязателен. Проверьте /etc/ssh/sshd_config и порт 22."
    fi
  fi
  local ports ssh_user
  ports=$(ssh_ports | tr '\n' ' ' | sed 's/ $//')
  ssh_user=$(pick_tunnel_user)
  ok "SSH-туннель доступен (порт(ы): ${ports:-22}; пользователь: ${ssh_user})"
}

# ------------------------------ подписка -------------------------------------
nginx_worker_group() {
  local g
  for g in www-data nginx; do
    if getent group "$g" >/dev/null 2>&1; then
      printf '%s\n' "$g"
      return 0
    fi
  done
  printf 'nogroup\n'
}

load_subscription_state() {
  SUB_DOMAIN=""
  SUB_PORT="443"
  SUB_TOKEN=""
  if [[ -f "$SUB_STATE" ]]; then
    # shellcheck disable=SC1090
    . "$SUB_STATE"
  fi
  SUB_DOMAIN="${SUB_DOMAIN:-}"
  SUB_PORT="${SUB_PORT:-443}"
  SUB_TOKEN="${SUB_TOKEN:-}"
}

subscription_file_stem() {
  # Имя файла подписки = домен (например route-02.example.com.txt).
  # Домен уже валидирован; на всякий случай оставляем только безопасные символы.
  local d="${DOMAIN:-${SUB_DOMAIN:-}}"
  d="${d//[^A-Za-z0-9._-]/_}"
  printf '%s' "${d:-proxy}"
}

subscription_client_file() {
  # Канонический локальный файл по домену; fallback на старые subscription.*
  local ext="$1" named legacy
  named="${CLIENT_DIR}/$(subscription_file_stem).${ext}"
  legacy="${CLIENT_DIR}/subscription.${ext}"
  if [[ -e "$named" ]]; then printf '%s\n' "$named"; else printf '%s\n' "$legacy"; fi
}

save_subscription_state() {
  mkdir -p "$STATE_DIR"
  local tmp
  tmp=$(mktemp "${STATE_DIR}/.subscription.XXXXXX") || return 1
  {
    printf 'SUB_DOMAIN=%q\n' "$SUB_DOMAIN"
    printf 'SUB_PORT=%q\n' "$SUB_PORT"
    printf 'SUB_TOKEN=%q\n' "$SUB_TOKEN"
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  chmod 600 "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$SUB_STATE" || { rm -f "$tmp"; return 1; }
}

build_subscription_urls() {
  local base="https://${SUB_DOMAIN}" stem
  if [[ "$SUB_PORT" != "443" ]]; then base="${base}:${SUB_PORT}"; fi
  stem=$(subscription_file_stem)
  SUB_URL_B64="${base}/s/${SUB_TOKEN}/${stem}.b64"
  SUB_URL_TXT="${base}/s/${SUB_TOKEN}/${stem}.txt"
}

subscription_port_owner() {
  ss -lntp 2>/dev/null | awk -v p="$1" '$4 ~ (":" p "$") {print $0}' || true
}

validate_subscription_port() {
  local port="$1" sp label proto pv port_val
  local -A reserved=()
  if [[ ! "$port" =~ ^[0-9]+$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then
    die "Некорректный порт подписки: ${port}"
  fi
  SUB_PORT=$((10#$port))
  while read -r sp; do
    [[ -n "$sp" ]] && reserved["$sp"]="SSH"
  done < <(ssh_ports)
  reserved["$NGINX_HTTP_PORT"]="nginx HTTP"
  # hysteria2 слушает UDP (по умолчанию 9443) — с TCP-портом подписки не конфликтует
  for proto in mieru trojan vision xhttp anytls naive ws grpc reality; do
    pv=$(proto_port_var "$proto") || continue
    port_val="${!pv}"
    label=$(port_reservation_label "$proto" "$port_val" tcp) || continue
    reserved["$port_val"]="$label"
  done
  for label in "${!reserved[@]}"; do
    if [[ "$SUB_PORT" == "$label" ]]; then
      die "Порт подписки ${SUB_PORT}/tcp уже используется: ${reserved[$label]} (установлен/выбран/слушается). Укажите --subscription-port."
    fi
  done
}

validate_subscription_preflight() {
  [[ "$PUBLISH_SUBSCRIPTION" == "1" || -f "$SUB_STATE" ]] || return 0
  [[ -n "$DOMAIN" ]] || return 0
  local requested="${SUB_PORT_ARG:-}"
  load_subscription_state
  if [[ -n "$requested" ]]; then SUB_PORT="$requested"; fi
  validate_subscription_port "$SUB_PORT"
}

atomic_install_file() {
  local src="$1" dst="$2" mode="$3" owner="$4" group="$5" tmp
  tmp=$(mktemp "$(dirname "$dst")/.$(basename "$dst").XXXXXX") || return 1
  if ! install -m "$mode" -o "$owner" -g "$group" "$src" "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  mv -f "$tmp" "$dst" || { rm -f "$tmp"; return 1; }
}

update_published_subscription_files() {
  [[ "$DRY_RUN" == "1" ]] && return 0
  [[ -f "$SUB_STATE" && -d "$SUB_WEBROOT" ]] || return 0
  local sub_txt sub_b64 group stem web_txt web_b64
  sub_txt=$(subscription_client_file txt)
  sub_b64=$(subscription_client_file b64)
  stem=$(subscription_file_stem)
  web_txt="${SUB_WEBROOT}/${stem}.txt"
  web_b64="${SUB_WEBROOT}/${stem}.b64"
  [[ -s "$sub_txt" && -s "$sub_b64" ]] || die "Подписка уже опубликована, но список ссылок пуст. Не обновляю webroot, чтобы не отдавать пустую/устаревшую подписку."
  group=$(nginx_worker_group)
  install -d -m 0750 -o root -g "$group" "$SUB_WEBROOT" || die "Не удалось подготовить ${SUB_WEBROOT}"
  chown root:"$group" "$SUB_WEBROOT" || die "Не удалось выставить владельца ${SUB_WEBROOT}"
  chmod 0750 "$SUB_WEBROOT" || die "Не удалось выставить права на ${SUB_WEBROOT}"
  atomic_install_file "$sub_txt" "$web_txt" 0640 root "$group" || die "Не удалось обновить ${web_txt}"
  atomic_install_file "$sub_b64" "$web_b64" 0640 root "$group" || die "Не удалось обновить ${web_b64}"
  cmp -s "$sub_b64" "$web_b64" || die "Проверка обновления ${web_b64} не прошла"
  # Совместимость со старыми ссылками /s/<token>/proxy.*
  atomic_install_file "$sub_txt" "${SUB_WEBROOT}/proxy.txt" 0640 root "$group" || die "Не удалось обновить ${SUB_WEBROOT}/proxy.txt"
  atomic_install_file "$sub_b64" "${SUB_WEBROOT}/proxy.b64" 0640 root "$group" || die "Не удалось обновить ${SUB_WEBROOT}/proxy.b64"
  ok "Опубликованная подписка обновлена в ${SUB_WEBROOT}"
}

restore_subscription_site() {
  local tmpdir="$1" had_site="$2" had_link="$3" old_link="$4"
  if (( had_site == 1 )); then
    install -m 600 -o root -g root "${tmpdir}/site.old" "$NGINX_SUB_SITE"
  else
    rm -f "$NGINX_SUB_SITE"
  fi
  if (( had_link == 1 )); then
    ln -sfn "$old_link" "$NGINX_SUB_LINK"
  elif (( had_link == 2 )); then
    cp -a "${tmpdir}/link.old" "$NGINX_SUB_LINK"
  else
    rm -f "$NGINX_SUB_LINK"
  fi
  if nginx -t >/dev/null 2>&1; then systemctl reload nginx >/dev/null 2>&1 || true; fi
}

publish_subscription() {
  local sub_txt sub_b64 stem web_txt web_b64
  local group tmpdir log checkfile site_tmp had_site=0 had_link=0 old_link=""

  if [[ -z "$DOMAIN" ]]; then
    die "Для HTTPS-подписки нужен домен и сертификат. Запустите установку с --domain."
  fi
  validate_domain "$DOMAIN" || die "Некорректный домен для подписки: ${DOMAIN}"
  load_subscription_state
  if [[ -n "$SUB_PORT_ARG" ]]; then SUB_PORT="$SUB_PORT_ARG"; fi
  SUB_DOMAIN="$DOMAIN"
  validate_subscription_port "$SUB_PORT"
  if [[ "$ROTATE_SUBSCRIPTION_TOKEN" == "1" || -z "$SUB_TOKEN" ]]; then
    if [[ "$DRY_RUN" == "1" ]]; then
      SUB_TOKEN="<new-token>"
    else
      SUB_TOKEN=$(openssl rand -hex 16) || die "Не удалось сгенерировать токен подписки"
    fi
  fi
  build_subscription_urls
  stem=$(subscription_file_stem)
  sub_txt=$(subscription_client_file txt)
  sub_b64=$(subscription_client_file b64)
  web_txt="${SUB_WEBROOT}/${stem}.txt"
  web_b64="${SUB_WEBROOT}/${stem}.b64"

  if [[ "$DRY_RUN" == "1" ]]; then
    info "DRY-RUN: подписка не публикуется."
    printf 'Домен: %s\nПорт:  %s\nURL:   %s\nTXT:   %s\n' "$SUB_DOMAIN" "$SUB_PORT" "$SUB_URL_B64" "$SUB_URL_TXT"
    return 0
  fi

  command -v nginx >/dev/null 2>&1 || die "nginx не установлен"
  if ! systemctl is-active --quiet nginx; then
    if [[ "$PUBLISH_SUBSCRIPTION" == "1" ]]; then
      die "nginx не активен. Сначала установите TLS-стек или запустите nginx."
    fi
    warn "nginx не активен — автопубликация подписки пропущена (${SUB_WEBROOT} остаётся в sync; --subscription публикует принудительно)"
    return 0
  fi
  [[ -s "${TLS_DIR}/fullchain.pem" && -s "${TLS_DIR}/privkey.pem" ]] || die "Нет TLS-сертификата в ${TLS_DIR}"
  cert_matches_domain "${TLS_DIR}/fullchain.pem" "$DOMAIN" || die "Сертификат в ${TLS_DIR} не соответствует домену ${DOMAIN}"
  # Если стек обновлён со старой версии и есть только subscription.*,
  # создаём доменные имена перед публикацией.
  if [[ ! -e "${CLIENT_DIR}/${stem}.txt" && -s "${CLIENT_DIR}/subscription.txt" ]]; then
    cp -f "${CLIENT_DIR}/subscription.txt" "${CLIENT_DIR}/${stem}.txt"
    chmod 600 "${CLIENT_DIR}/${stem}.txt"
    sub_txt="${CLIENT_DIR}/${stem}.txt"
  fi
  if [[ ! -e "${CLIENT_DIR}/${stem}.b64" && -s "${CLIENT_DIR}/subscription.b64" ]]; then
    cp -f "${CLIENT_DIR}/subscription.b64" "${CLIENT_DIR}/${stem}.b64"
    chmod 600 "${CLIENT_DIR}/${stem}.b64"
    sub_b64="${CLIENT_DIR}/${stem}.b64"
  fi
  [[ -s "$sub_txt" && -s "$sub_b64" ]] || die "Нет ${sub_b64}. Сначала сгенерируйте клиентские файлы (ma-proxy-installer.sh)."

  local owner
  owner=$(subscription_port_owner "$SUB_PORT")
  if [[ -n "$owner" ]] && ! grep -q 'nginx' <<< "$owner"; then
    printf '%s\n' "$owner" >&2
    die "Порт ${SUB_PORT}/tcp занят не nginx. Укажите другой --subscription-port."
  fi

  tmpdir=$(mktemp -d /tmp/ma-proxy-subscription.XXXXXX) || die "Не удалось создать временный каталог подписки"
  SUB_TMPDIR="$tmpdir"
  trap 'rm -rf "${SUB_TMPDIR:-}"' EXIT
  group=$(nginx_worker_group)

  # Сначала обновляем webroot атомарно. Права 0640/0750 не дают локальным
  # пользователям читать ключи, но оставляют доступ nginx worker-процессу.
  install -d -m 0750 -o root -g "$group" "$SUB_WEBROOT" || die "Не удалось создать ${SUB_WEBROOT}"
  chown root:"$group" "$SUB_WEBROOT" || die "Не удалось выставить владельца ${SUB_WEBROOT}"
  chmod 0750 "$SUB_WEBROOT" || die "Не удалось выставить права на ${SUB_WEBROOT}"
  atomic_install_file "$sub_txt" "$web_txt" 0640 root "$group" || die "Не удалось записать ${web_txt}"
  atomic_install_file "$sub_b64" "$web_b64" 0640 root "$group" || die "Не удалось записать ${web_b64}"
  cmp -s "$sub_b64" "$web_b64" || die "Записанный ${stem}.b64 не совпадает с исходным"
  # Совместимость со старыми ссылками /s/<token>/proxy.*
  atomic_install_file "$sub_txt" "${SUB_WEBROOT}/proxy.txt" 0640 root "$group" || die "Не удалось записать ${SUB_WEBROOT}/proxy.txt"
  atomic_install_file "$sub_b64" "${SUB_WEBROOT}/proxy.b64" 0640 root "$group" || die "Не удалось записать ${SUB_WEBROOT}/proxy.b64"

  mkdir -p "$(dirname "$NGINX_SUB_SITE")" "$(dirname "$NGINX_SUB_LINK")" || die "Не удалось создать каталоги nginx"
  if [[ -f "$NGINX_SUB_SITE" ]]; then
    cp -a "$NGINX_SUB_SITE" "${tmpdir}/site.old" || die "Не удалось сохранить старый конфиг подписки"
    had_site=1
  fi
  if [[ -L "$NGINX_SUB_LINK" ]]; then
    old_link=$(readlink "$NGINX_SUB_LINK" || true)
    had_link=1
  elif [[ -e "$NGINX_SUB_LINK" ]]; then
    cp -a "$NGINX_SUB_LINK" "${tmpdir}/link.old" || die "Не удалось сохранить старую ссылку sites-enabled"
    had_link=2
  fi

  site_tmp=$(mktemp "${NGINX_SUB_SITE}.XXXXXX") || die "Не удалось создать временный конфиг nginx"
  cat > "$site_tmp" <<EOF
server {
    listen ${SUB_PORT} ssl;
$(v6_listen_directive "${SUB_PORT}" " ssl")
    http2 on;
    server_name ${SUB_DOMAIN};

    ssl_certificate     ${TLS_DIR}/fullchain.pem;
    ssl_certificate_key ${TLS_DIR}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;

    access_log off;
    server_tokens off;

    location = /s/${SUB_TOKEN}/${stem}.b64 {
        alias ${web_b64};
        default_type text/plain;
        add_header Cache-Control "no-store, max-age=0";
        add_header X-Content-Type-Options "nosniff";
    }
    location = /s/${SUB_TOKEN}/${stem}.txt {
        alias ${web_txt};
        default_type text/plain;
        add_header Cache-Control "no-store, max-age=0";
        add_header X-Content-Type-Options "nosniff";
    }
    # Старые URL (совместимость с уже настроенными клиентами)
    location = /s/${SUB_TOKEN}/proxy.b64 {
        alias ${web_b64};
        default_type text/plain;
        add_header Cache-Control "no-store, max-age=0";
        add_header X-Content-Type-Options "nosniff";
    }
    location = /s/${SUB_TOKEN}/proxy.txt {
        alias ${web_txt};
        default_type text/plain;
        add_header Cache-Control "no-store, max-age=0";
        add_header X-Content-Type-Options "nosniff";
    }
    location / {
        return 404;
    }
}
EOF
  chmod 600 "$site_tmp"
  mv -f "$site_tmp" "$NGINX_SUB_SITE" || die "Не удалось установить конфиг nginx подписки"
  ln -sfn "$NGINX_SUB_SITE" "$NGINX_SUB_LINK" || die "Не удалось включить конфиг nginx подписки"

  log="${tmpdir}/nginx-test.log"
  if ! nginx -t >"$log" 2>&1; then
    cat "$log" >&2 || true
    restore_subscription_site "$tmpdir" "$had_site" "$had_link" "$old_link"
    die "nginx: конфигурация подписки не прошла проверку; предыдущий сайт восстановлен"
  fi
  if ! systemctl reload nginx >"$log" 2>&1; then
    cat "$log" >&2 || true
    restore_subscription_site "$tmpdir" "$had_site" "$had_link" "$old_link"
    die "nginx: не удалось перезагрузить конфигурацию подписки; предыдущий сайт восстановлен"
  fi
  sleep 0.5
  if ! tcp_port_listening "$SUB_PORT"; then
    journalctl -u nginx -n 20 --no-pager 2>/dev/null || true
    restore_subscription_site "$tmpdir" "$had_site" "$had_link" "$old_link"
    die "nginx не слушает порт подписки ${SUB_PORT}; предыдущий сайт восстановлен"
  fi

  if command -v curl >/dev/null 2>&1; then
    checkfile="${tmpdir}/served.b64"
    if ! curl -fsS --noproxy '*' --max-time 10 \
        --resolve "${SUB_DOMAIN}:${SUB_PORT}:127.0.0.1" \
        "${SUB_URL_B64}" -o "$checkfile"; then
      restore_subscription_site "$tmpdir" "$had_site" "$had_link" "$old_link"
      die "Локальная HTTPS-проверка подписки не прошла (${SUB_DOMAIN}:${SUB_PORT})"
    fi
    if ! cmp -s "$sub_b64" "$checkfile"; then
      restore_subscription_site "$tmpdir" "$had_site" "$had_link" "$old_link"
      die "nginx отдаёт не тот файл подписки (проверка по HTTPS не прошла)"
    fi
  else
    warn "curl не установлен — проверка отдачи подписки по HTTPS пропущена"
  fi

  save_subscription_state || {
    restore_subscription_site "$tmpdir" "$had_site" "$had_link" "$old_link"
    die "Не удалось сохранить ${SUB_STATE}; изменения подписки откатаны"
  }
  mkdir -p "$CLIENT_DIR" && chmod 700 "$CLIENT_DIR"
  local url_tmp
  url_tmp=$(mktemp "${CLIENT_DIR}/.subscription-url.XXXXXX") || die "Не удалось создать ${CLIENT_DIR}/subscription-url.txt"
  {
    printf 'proxy subscription URL (keep secret)\n'
    printf 'BASE64: %s\n' "$SUB_URL_B64"
    printf 'PLAIN:  %s\n' "$SUB_URL_TXT"
    printf '\nHiddify/Karing/v2rayN: добавьте BASE64-URL как подписку (subscription URL).\n'
    printf 'Секретный токен в URL; не публикуйте его. Сменить: ma-proxy-installer.sh --subscription-only --rotate-subscription-token\n'
  } > "$url_tmp" || { rm -f "$url_tmp"; die "Не удалось записать URL подписки"; }
  chmod 600 "$url_tmp"
  mv -f "$url_tmp" "${CLIENT_DIR}/subscription-url.txt" || { rm -f "$url_tmp"; die "Не удалось сохранить URL подписки"; }
  rm -rf "$tmpdir"
  SUB_TMPDIR=""
  trap - EXIT
  ok "Подписка опубликована"
  printf '  URL (base64): %s\n' "$SUB_URL_B64"
  printf '  URL (plain):  %s\n' "$SUB_URL_TXT"
  printf '  Файл:         %s/subscription-url.txt\n' "$CLIENT_DIR"
  warn "Порт ${SUB_PORT}/tcp должен быть открыт в firewall (nftables/хосте/провайдере)."
}

# ------------------------------ клиентские файлы -----------------------------
append_key_section() {
  local title="$1" body="$2" file="$3"
  printf '\n== %s ==\n%s\n' "$title" "$body" >> "$file"
}

make_qr() {
  local link="$1" outfile="$2"
  if command -v qrencode >/dev/null 2>&1; then
    qrencode -l M -s 6 -o "$outfile" "$link" 2>/dev/null || warn "QR не создан: ${outfile}"
  fi
}

write_client_files() {
  info "Генерация клиентских файлов..."
  mkdir -p "$CLIENT_DIR"
  chmod 700 "$CLIENT_DIR"

  local keys="${CLIENT_DIR}/proxy-keys.txt"
  local readme="${CLIENT_DIR}/README.txt"
  local sub_stem
  sub_stem=$(subscription_file_stem)
  local link link_host="${DOMAIN:-$PUBLIC_IP}" enc_path sni insecure ssh_user
  enc_path="${VLESS_PATH//\//%2F}"
  ssh_user=$(pick_tunnel_user)
  if ssh_root_login_disabled && id "$ADMIN_USER" >/dev/null 2>&1; then
    ssh_user="$ADMIN_USER"
  fi

  {
    printf 'proxy connection keys (keep secret)\n'
    printf 'Generated: %s\n' "$(date '+%Y-%m-%d %H:%M %Z' 2>/dev/null || date)"
    printf 'Server: %s\n' "$PUBLIC_IP"
    printf 'Domain: %s\n' "${DOMAIN:-none}"
    printf 'IPv6:   %s\n' "${PUBLIC_IPV6:-не обнаружен}"
  } > "$keys"

  # --- SSH ---
  if is_installed ssh; then
    local -a sport_list=()
    local sp cmd ssh_cmds=""
    while read -r sp; do
      if [[ -n "$sp" ]]; then sport_list+=("$sp"); fi
    done < <(ssh_ports)
    if [[ ${#sport_list[@]} -eq 0 ]]; then sport_list=(22); fi
    for sp in "${sport_list[@]}"; do
      if [[ "$sp" == "22" ]]; then
        cmd="ssh -N -D 1080 ${ssh_user}@${PUBLIC_IP}"
      else
        cmd="ssh -N -D 1080 -p ${sp} ${ssh_user}@${PUBLIC_IP}"
      fi
      ssh_cmds+="${cmd}"$'\n'
    done
    ssh_cmds="${ssh_cmds%$'\n'}"
    {
      printf '\n== SSH-туннель (TCP %s) ==\n' "$(printf '%s' "${sport_list[*]}" | tr ' ' ',')"
      printf '%s\n' "$ssh_cmds"
      printf '# Пользователь: %s\n' "$ssh_user"
      printf '# В браузере/системе укажите SOCKS5 127.0.0.1:1080\n'
      printf '# Для SSH-ключа добавьте -i ~/.ssh/id_ed25519 и -o IdentitiesOnly=yes\n'
    } >> "$keys"
    if [[ "$ssh_user" == "root" ]]; then
      printf '\n# ВНИМАНИЕ: SSH-туннель использует root. Для отдельного пользователя задайте PROXY_TUNNEL_USER=<имя> при установке.\n' >> "$keys"
    fi
    cat > "${CLIENT_DIR}/ssh-tunnel.txt" <<EOF
SSH-туннель (SOCKS5):
${ssh_cmds}
Пользователь: ${ssh_user}
Затем укажите в браузере/системе прокси SOCKS5 127.0.0.1:1080.
EOF
  fi

  # --- Mieru ---
  if is_installed mieru; then
    if [[ -n "$MIERU_PASSWORD" ]]; then
      local mieru_host="${DOMAIN:-$PUBLIC_IP}" mieru_domain_name="" mieru_ip_address="$PUBLIC_IP"
      if [[ -n "$DOMAIN" ]]; then
        mieru_domain_name="$DOMAIN"
        mieru_ip_address=""
      fi
      link="mierus://${MIERU_USER}:${MIERU_PASSWORD}@${mieru_host}?handshake-mode=HANDSHAKE_STANDARD&mtu=1400&multiplexing=MULTIPLEXING_LOW&port=${MIERU_PORT}&profile=${MIERU_USER}&protocol=TCP#$(proto_node_uri mieru)"
      printf '%s\n' "$link" > "${CLIENT_DIR}/mieru.txt"
      make_qr "$link" "${CLIENT_DIR}/mieru-qr.png"
      cat > "${CLIENT_DIR}/mieru-client-config.json" <<EOF
{
  "profiles": [
    {
      "profileName": "${MIERU_USER}",
      "user": {"name": "${MIERU_USER}", "password": "${MIERU_PASSWORD}"},
      "servers": [
        {
          "ipAddress": "${mieru_ip_address}",
          "domainName": "${mieru_domain_name}",
          "portBindings": [{"port": ${MIERU_PORT}, "protocol": "TCP"}]
        }
      ],
      "mtu": 1400,
      "multiplexing": {"level": "MULTIPLEXING_LOW"},
      "handshakeMode": "HANDSHAKE_STANDARD"
    }
  ],
  "activeProfile": "${MIERU_USER}",
  "rpcPort": 8965,
  "socks5Port": 10810,
  "loggingLevel": "INFO",
  "socks5ListenLAN": false
}
EOF
      append_key_section "Mieru (TCP ${MIERU_PORT})" "$link" "$keys"
    else
      warn "Mieru установлена, но пароль в state отсутствует — пропускаю ссылку"
    fi
  fi

  # --- Hysteria2 ---
  if is_installed hysteria2; then
    if [[ -n "$HY2_PASSWORD" ]]; then
      local skip_hy=0 hy_insecure_bool="false"
      if [[ "$HY2_CERT_MODE" == "letsencrypt" ]]; then
        if [[ -n "$DOMAIN" ]]; then
          sni="$DOMAIN"; insecure="0"
        else
          skip_hy=1
        fi
      else
        sni="proxy.local"; insecure="1"
      fi
      if [[ "$skip_hy" == "1" ]]; then
        warn "Hysteria2 установлена с Let's Encrypt, но домен не задан — пропускаю ссылку"
      else
      link="hysteria2://${HY2_PASSWORD}@${link_host}:${HY2_PORT}/?sni=${sni}&insecure=${insecure}&obfs=salamander&obfs-password=${HY2_OBFS_PASSWORD}#$(proto_node_uri hysteria2)"
      printf '%s\n' "$link" > "${CLIENT_DIR}/hysteria2.txt"
      make_qr "$link" "${CLIENT_DIR}/hysteria2-qr.png"
      if [[ "$insecure" == "1" ]]; then hy_insecure_bool="true"; fi
      cat > "${CLIENT_DIR}/hysteria-client.yaml" <<EOF
server: ${link_host}:${HY2_PORT}
auth: ${HY2_PASSWORD}
tls:
  sni: ${sni}
  insecure: ${hy_insecure_bool}
obfs:
  type: salamander
  salamander:
    password: ${HY2_OBFS_PASSWORD}
socks5:
  listen: 127.0.0.1:10809
EOF
      append_key_section "Hysteria2 (UDP ${HY2_PORT})" "$link" "$keys"
      fi
    else
      warn "Hysteria2 установлена, но пароль в state отсутствует — пропускаю ссылку"
    fi
  fi

  # --- Trojan ---
  if is_installed trojan; then
    if [[ -n "$TROJAN_PASSWORD" && -n "$DOMAIN" ]]; then
      link="trojan://${TROJAN_PASSWORD}@${link_host}:${TROJAN_PORT}?sni=${DOMAIN}&type=tcp&security=tls#$(proto_node_uri trojan)"
      printf '%s\n' "$link" > "${CLIENT_DIR}/trojan.txt"
      make_qr "$link" "${CLIENT_DIR}/trojan-qr.png"
      cat > "${CLIENT_DIR}/xray-client-trojan.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [{"tag": "socks-in", "listen": "127.0.0.1", "port": 10814, "protocol": "socks", "settings": {"auth": "noauth", "udp": true}}],
  "outbounds": [{
    "tag": "proxy",
    "protocol": "trojan",
    "settings": {"servers": [{"address": "${link_host}", "port": ${TROJAN_PORT}, "password": "${TROJAN_PASSWORD}"}]},
    "streamSettings": {"network": "tcp", "security": "tls", "tlsSettings": {"serverName": "${DOMAIN}", "fingerprint": "${FINGERPRINT}"}}
  }]
}
EOF
      append_key_section "Trojan TLS (TCP ${TROJAN_PORT})" "$link" "$keys"
    else
      warn "Trojan установлен, но не хватает секретов/домена — пропускаю ссылку"
    fi
  fi

  # --- VLESS + TLS + Vision ---
  if is_installed vision; then
    if [[ -n "$VLESS_UUID" && -n "$DOMAIN" ]]; then
      link="vless://${VLESS_UUID}@${link_host}:${VISION_PORT}?encryption=none&flow=xtls-rprx-vision&security=tls&sni=${DOMAIN}&fp=${FINGERPRINT}&type=tcp#$(proto_node_uri vision)"
      printf '%s\n' "$link" > "${CLIENT_DIR}/vless-vision.txt"
      make_qr "$link" "${CLIENT_DIR}/vless-vision-qr.png"
      cat > "${CLIENT_DIR}/xray-client-vision.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [{"tag": "socks-in", "listen": "127.0.0.1", "port": 10812, "protocol": "socks", "settings": {"auth": "noauth", "udp": true}}],
  "outbounds": [{
    "tag": "proxy",
    "protocol": "vless",
    "settings": {"vnext": [{"address": "${link_host}", "port": ${VISION_PORT}, "users": [{"id": "${VLESS_UUID}", "encryption": "none", "flow": "xtls-rprx-vision"}]}]},
    "streamSettings": {
      "network": "tcp",
      "security": "tls",
      "tlsSettings": {"serverName": "${DOMAIN}", "fingerprint": "${FINGERPRINT}"}
    }
  }]
}
EOF
      append_key_section "VLESS + TLS + TCP + Vision (TCP ${VISION_PORT})" "$link" "$keys"
    else
      warn "Vision установлен, но не хватает секретов/домена — пропускаю ссылку"
    fi
  fi

  # --- VLESS + TLS + XHTTP ---
  if is_installed xhttp; then
    if [[ -n "$VLESS_UUID" && -n "$DOMAIN" ]]; then
      link="vless://${VLESS_UUID}@${link_host}:${XHTTP_TLS_PORT}?encryption=none&security=tls&sni=${DOMAIN}&fp=${FINGERPRINT}&type=xhttp&mode=${XHTTP_MODE}&path=${enc_path}&host=${DOMAIN}#$(proto_node_uri xhttp)"
      printf '%s\n' "$link" > "${CLIENT_DIR}/vless-xhttp-tls.txt"
      make_qr "$link" "${CLIENT_DIR}/vless-xhttp-tls-qr.png"
      cat > "${CLIENT_DIR}/xray-client-xhttp-tls.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [{"tag": "socks-in", "listen": "127.0.0.1", "port": 10813, "protocol": "socks", "settings": {"auth": "noauth", "udp": true}}],
  "outbounds": [{
    "tag": "proxy",
    "protocol": "vless",
    "settings": {"vnext": [{"address": "${link_host}", "port": ${XHTTP_TLS_PORT}, "users": [{"id": "${VLESS_UUID}", "encryption": "none"}]}]},
    "streamSettings": {
      "network": "xhttp",
      "security": "tls",
      "tlsSettings": {"serverName": "${DOMAIN}", "fingerprint": "${FINGERPRINT}"},
      "xhttpSettings": {
        "host": "${DOMAIN}",
        "path": "${VLESS_PATH}",
        "mode": "${XHTTP_MODE}",
        "extra": {
          "xPaddingBytes": "100-1000",
          "xmux": {
            "maxConnections": "2-3",
            "cMaxReuseTimes": 0,
            "hMaxRequestTimes": "600-900",
            "hMaxReusableSecs": "1800-3000",
            "hKeepAlivePeriod": 0
          }
        }
      }
    }
  }]
}
EOF
      append_key_section "VLESS + TLS + XHTTP (TCP ${XHTTP_TLS_PORT})" "$link" "$keys"
    else
      warn "XHTTP установлен, но не хватает секретов/домена — пропускаю ссылку"
    fi
  fi

  # --- AnyTLS ---
  if is_installed anytls; then
    if [[ -n "$ANYTLS_PASSWORD" && -n "$DOMAIN" ]]; then
      link="anytls://${ANYTLS_PASSWORD}@${link_host}:${ANYTLS_PORT}?sni=${DOMAIN}#$(proto_node_uri anytls)"
      printf '%s\n' "$link" > "${CLIENT_DIR}/anytls.txt"
      make_qr "$link" "${CLIENT_DIR}/anytls-qr.png"
      cat > "${CLIENT_DIR}/sing-box-client-anytls.json" <<EOF
{
  "log": {"level": "warn"},
  "inbounds": [{"type": "socks", "tag": "socks-in", "listen": "127.0.0.1", "listen_port": 10817}],
  "outbounds": [{
    "type": "anytls",
    "tag": "proxy",
    "server": "${link_host}",
    "server_port": ${ANYTLS_PORT},
    "password": "${ANYTLS_PASSWORD}",
    "tls": {
      "enabled": true,
      "server_name": "${DOMAIN}",
      "utls": {"enabled": true, "fingerprint": "${FINGERPRINT}"}
    }
  }]
}
EOF
      append_key_section "AnyTLS (TCP ${ANYTLS_PORT})" "$link" "$keys"
    else
      warn "AnyTLS установлен, но не хватает секретов/домена — пропускаю ссылку"
    fi
  fi

  # --- NaiveProxy ---
  if is_installed naive; then
    if [[ -n "$NAIVE_PASSWORD" && -n "$DOMAIN" ]]; then
      link="naive+https://${NAIVE_USER}:${NAIVE_PASSWORD}@${DOMAIN}:${NAIVE_PORT}#$(proto_node_uri naive)"
      printf '%s\n' "$link" > "${CLIENT_DIR}/naive.txt"
      make_qr "$link" "${CLIENT_DIR}/naive-qr.png"
      cat > "${CLIENT_DIR}/naive-client.json" <<EOF
{
  "listen": "socks://127.0.0.1:10818",
  "proxy": "https://${NAIVE_USER}:${NAIVE_PASSWORD}@${DOMAIN}:${NAIVE_PORT}"
}
EOF
      cat > "${CLIENT_DIR}/sing-box-client-naive.json" <<EOF
{
  "log": {"level": "warn"},
  "inbounds": [{"type": "socks", "tag": "socks-in", "listen": "127.0.0.1", "listen_port": 10818}],
  "outbounds": [{
    "type": "naive",
    "tag": "proxy",
    "server": "${DOMAIN}",
    "server_port": ${NAIVE_PORT},
    "username": "${NAIVE_USER}",
    "password": "${NAIVE_PASSWORD}",
    "tls": {"enabled": true, "server_name": "${DOMAIN}"}
  }]
}
EOF
      append_key_section "NaiveProxy (HTTPS/HTTP2, TCP ${NAIVE_PORT})" "$link" "$keys"
    else
      warn "NaiveProxy установлен, но не хватает секретов/домена — пропускаю ссылку"
    fi
  fi

  # --- VLESS + TLS + WebSocket ---
  if is_installed ws; then
    if [[ -n "$VLESS_UUID" && -n "$DOMAIN" ]]; then
      link="vless://${VLESS_UUID}@${link_host}:${WS_PORT}?encryption=none&security=tls&sni=${DOMAIN}&fp=${FINGERPRINT}&type=ws&path=${enc_path}&host=${DOMAIN}#$(proto_node_uri ws)"
      printf '%s\n' "$link" > "${CLIENT_DIR}/vless-ws-tls.txt"
      make_qr "$link" "${CLIENT_DIR}/vless-ws-tls-qr.png"
      cat > "${CLIENT_DIR}/xray-client-ws.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [{"tag": "socks-in", "listen": "127.0.0.1", "port": 10819, "protocol": "socks", "settings": {"auth": "noauth", "udp": true}}],
  "outbounds": [{
    "tag": "proxy",
    "protocol": "vless",
    "settings": {"vnext": [{"address": "${link_host}", "port": ${WS_PORT}, "users": [{"id": "${VLESS_UUID}", "encryption": "none"}]}]},
    "streamSettings": {
      "network": "ws",
      "security": "tls",
      "tlsSettings": {"serverName": "${DOMAIN}", "fingerprint": "${FINGERPRINT}"},
      "wsSettings": {"path": "${VLESS_PATH}"}
    }
  }]
}
EOF
      append_key_section "VLESS + TLS + WebSocket (TCP ${WS_PORT})" "$link" "$keys"
    else
      warn "WebSocket установлен, но не хватает секретов/домена — пропускаю ссылку"
    fi
  fi

  # --- VLESS + TLS + gRPC ---
  if is_installed grpc; then
    if [[ -n "$VLESS_UUID" && -n "$DOMAIN" ]]; then
      link="vless://${VLESS_UUID}@${link_host}:${GRPC_PORT}?encryption=none&security=tls&sni=${DOMAIN}&fp=${FINGERPRINT}&type=grpc&serviceName=${GRPC_SERVICE}#$(proto_node_uri grpc)"
      printf '%s\n' "$link" > "${CLIENT_DIR}/vless-grpc-tls.txt"
      make_qr "$link" "${CLIENT_DIR}/vless-grpc-tls-qr.png"
      cat > "${CLIENT_DIR}/xray-client-grpc.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [{"tag": "socks-in", "listen": "127.0.0.1", "port": 10820, "protocol": "socks", "settings": {"auth": "noauth", "udp": true}}],
  "outbounds": [{
    "tag": "proxy",
    "protocol": "vless",
    "settings": {"vnext": [{"address": "${link_host}", "port": ${GRPC_PORT}, "users": [{"id": "${VLESS_UUID}", "encryption": "none"}]}]},
    "streamSettings": {
      "network": "grpc",
      "security": "tls",
      "tlsSettings": {"serverName": "${DOMAIN}", "fingerprint": "${FINGERPRINT}"},
      "grpcSettings": {"serviceName": "${GRPC_SERVICE}"}
    }
  }]
}
EOF
      append_key_section "VLESS + TLS + gRPC (TCP ${GRPC_PORT})" "$link" "$keys"
    else
      warn "gRPC установлен, но не хватает секретов/домена — пропускаю ссылку"
    fi
  fi

  # --- VLESS + REALITY + Vision ---
  if is_installed reality; then
    if [[ -n "$VLESS_UUID" && -n "$REALITY_PUBLIC_KEY" && -n "$REALITY_SNI" && -n "$REALITY_SHORT_ID" ]]; then
      link="vless://${VLESS_UUID}@${link_host}:${REALITY_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=${FINGERPRINT}&pbk=${REALITY_PUBLIC_KEY}&sid=${REALITY_SHORT_ID}&spx=%2F&type=tcp#$(proto_node_uri reality)"
      printf '%s\n' "$link" > "${CLIENT_DIR}/vless-reality.txt"
      make_qr "$link" "${CLIENT_DIR}/vless-reality-qr.png"
      cat > "${CLIENT_DIR}/xray-client-reality.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [{"tag": "socks-in", "listen": "127.0.0.1", "port": 10821, "protocol": "socks", "settings": {"auth": "noauth", "udp": true}}],
  "outbounds": [{
    "tag": "proxy",
    "protocol": "vless",
    "settings": {"vnext": [{"address": "${link_host}", "port": ${REALITY_PORT}, "users": [{"id": "${VLESS_UUID}", "encryption": "none", "flow": "xtls-rprx-vision"}]}]},
    "streamSettings": {
      "network": "tcp",
      "security": "reality",
      "realitySettings": {
        "serverName": "${REALITY_SNI}",
        "fingerprint": "${FINGERPRINT}",
        "publicKey": "${REALITY_PUBLIC_KEY}",
        "shortId": "${REALITY_SHORT_ID}",
        "spiderX": "/"
      }
    }
  }]
}
EOF
      append_key_section "VLESS + REALITY + Vision (TCP ${REALITY_PORT})" "$link" "$keys"
    else
      warn "REALITY установлен, но не хватает секретов (ключи/SNI/shortId) — пропускаю ссылку"
    fi
  fi

  # --- Импорт / статус ---
  {
    printf '\n== Import ==\n'
    printf '%s\n' '- VLESS (Vision/XHTTP/WS/gRPC): Karing, Happ, v2rayN, Hiddify, Clash Verge Rev.'
    printf '%s\n' '- VLESS + REALITY + Vision: Karing, Happ, v2rayN, Hiddify, Clash Verge Rev (нужен клиент с поддержкой REALITY).'
    printf '%s\n' '- Trojan: Karing, Happ, v2rayN, Hiddify, Clash Verge Rev.'
    printf '%s\n' '- AnyTLS: Karing, Hiddify, v2rayN (sing-box core), Clash Verge Rev.'
    printf '%s\n' '- NaiveProxy: Karing, Hiddify, v2rayN (sing-box core), Netch, официальный naive.'
    printf '%s\n' '- Hysteria2: Hiddify, Karing, v2rayN (sing-box core), Clash Verge Rev / FlClash.'
    printf '%s\n' '- Mieru: Karing, Hiddify; часы клиента и сервера должны быть синхронизированы.'
    printf -- '- SSH: любой SSH-клиент (ssh -N -D 1080 %s@IP).\n' "$ssh_user"
    printf '\n== Status ==\n'
    printf 'Works: %s\n' "${INSTALLED_NOW:-none}"
    if [[ "$HY2_CERT_MODE" == "selfsigned" ]]; then
      printf '%s\n' 'Hysteria2: self-signed certificate, client uses insecure=1 / sni=proxy.local.'
    fi
  } >> "$keys"

  # --- README ---
  {
    printf 'Self-hosted proxy: клиентские данные (храните в секрете)\n\n'
    printf 'Сервер: %s\n' "$PUBLIC_IP"
    printf 'Домен: %s\n' "${DOMAIN:-не используется}"
    printf 'Установленные протоколы: %s\n\n' "${INSTALLED_NOW:-нет}"
    printf 'Файлы:\n'
    if is_installed ssh; then printf '  ssh-tunnel.txt        — команда SSH-туннеля\n'; fi
    if is_installed mieru; then printf '  mieru.txt             — ссылка Mieru\n  mieru-client-config.json — конфиг mieru CLI (SOCKS5 127.0.0.1:10810)\n'; fi
    if is_installed hysteria2; then printf '  hysteria2.txt         — ссылка Hysteria2\n  hysteria-client.yaml  — конфиг hysteria CLI (SOCKS5 127.0.0.1:10809)\n'; fi
    if is_installed trojan; then printf '  trojan.txt            — ссылка Trojan\n  xray-client-trojan.json — конфиг Xray CLI (SOCKS5 127.0.0.1:10814)\n'; fi
    if is_installed vision; then printf '  vless-vision.txt      — ссылка VLESS+TLS+Vision\n  xray-client-vision.json — конфиг Xray CLI (SOCKS5 127.0.0.1:10812)\n'; fi
    if is_installed xhttp; then printf '  vless-xhttp-tls.txt   — ссылка VLESS+TLS+XHTTP\n  xray-client-xhttp-tls.json — конфиг Xray CLI (SOCKS5 127.0.0.1:10813)\n'; fi
    if is_installed anytls; then printf '  anytls.txt            — ссылка AnyTLS\n  sing-box-client-anytls.json — конфиг sing-box CLI (SOCKS5 127.0.0.1:10817)\n'; fi
    if is_installed naive; then printf '  naive.txt             — ссылка NaiveProxy\n  naive-client.json     — конфиг naive CLI (SOCKS5 127.0.0.1:10818)\n  sing-box-client-naive.json — конфиг sing-box CLI (SOCKS5 127.0.0.1:10818)\n'; fi
    if is_installed ws; then printf '  vless-ws-tls.txt      — ссылка VLESS+TLS+WebSocket\n  xray-client-ws.json   — конфиг Xray CLI (SOCKS5 127.0.0.1:10819)\n'; fi
    if is_installed grpc; then printf '  vless-grpc-tls.txt    — ссылка VLESS+TLS+gRPC\n  xray-client-grpc.json — конфиг Xray CLI (SOCKS5 127.0.0.1:10820)\n'; fi
    if is_installed reality; then printf '  vless-reality.txt     — ссылка VLESS+REALITY+Vision\n  xray-client-reality.json — конфиг Xray CLI (SOCKS5 127.0.0.1:10821)\n'; fi
    printf '  *-qr.png              — QR-коды для телефона\n'
    printf '  proxy-keys.txt          — все ссылки и заметки по импорту\n\n'
    printf '  %s.txt — все ссылки (без SSH) для импорта списком (по домену)\n' "$sub_stem"
    printf '  %s.b64 — base64-список для подписки по URL (по домену)\n' "$sub_stem"
    printf '  subscription.txt/.b64 — копии для совместимости со старыми инструкциями\n\n'
    printf 'Важно:\n'
    printf '  - Ссылки и конфиги содержат секреты; не пересылайте их в открытых чатах.\n'
    if [[ "$HY2_CERT_MODE" == "selfsigned" ]]; then
      printf '  - Hysteria2 без домена использует самоподписанный сертификат: в клиенте insecure=1, sni=proxy.local.\n'
    fi
    printf '  - TLS-протоколам (Trojan, Vision, XHTTP, AnyTLS, Naive, WS, gRPC) нужен домен и сертификат.\n'
    printf '  - На мобильных сетях с белыми списками сервер может быть недоступен; нужен CDN-фронт (XHTTP/WS) или каскад.\n'
  } > "$readme"

  # --- подписка: чистый список ссылок и base64 ---
  local sub_txt="${CLIENT_DIR}/${sub_stem}.txt"
  local sub_b64="${CLIENT_DIR}/${sub_stem}.b64"
  grep -E '^(vless|trojan|hysteria2|mierus|anytls|naive\+https|ss)://' "$keys" > "$sub_txt" 2>/dev/null || true
  if [[ -s "$sub_txt" ]]; then
    base64 -w0 "$sub_txt" > "$sub_b64"
  else
    : > "$sub_b64"
  fi
  chmod 600 "$sub_txt" "$sub_b64" 2>/dev/null || true
  # Совместимость: старые имена локальных файлов остаются актуальными копиями.
  cp -f "$sub_txt" "${CLIENT_DIR}/subscription.txt"
  cp -f "$sub_b64" "${CLIENT_DIR}/subscription.b64"
  chmod 600 "${CLIENT_DIR}/subscription.txt" "${CLIENT_DIR}/subscription.b64" 2>/dev/null || true
  update_published_subscription_files

  chmod 600 "${CLIENT_DIR}"/* 2>/dev/null || true
  ok "Клиентские файлы: ${CLIENT_DIR}"
}
# ------------------------------ меню и выбор ---------------------------------
SELECTED=()
SELECTED_ALL=0
SELECTION_EXIT=0

print_proto_line() {
  local p="$1" n status avail="" label sp pt
  n="${PROTO_NUM[$p]}"
  label="${PROTO_LABEL[$p]}"
  if [[ "$p" == "ssh" ]]; then
    sp=$(ssh_ports | tr '\n' ',' | sed 's/,$//')
    label="${label}, TCP ${sp:-22}"
  else
    pt=$(proto_port "$p")
    if [[ -n "$pt" ]]; then
      if [[ "$p" == "hysteria2" ]]; then
        label="${label} (UDP ${pt})"
      else
        label="${label} (TCP ${pt})"
      fi
    fi
  fi
  if [[ "$p" == "ssh" ]]; then
    if is_installed "$p"; then
      status="${C_GREEN}активен (обязателен)${C_RESET}"
    else
      status="${C_YELLOW}будет установлен (обязателен)${C_RESET}"
    fi
  elif is_installed "$p"; then
    status="${C_GREEN}установлен${C_RESET}"
  else
    status="${C_YELLOW}не установлен${C_RESET}"
  fi
  if proto_requires_domain "$p" && [[ -z "$DOMAIN" ]]; then
    avail=" ${C_RED}[нужен домен]${C_RESET}"
  fi
  printf '  %2d) %-38s %s%s\n' "$n" "$label" "$status" "$avail"
}

print_protocol_list() {
  local p
  printf '\n%sПротоколы:%s\n' "$C_BOLD" "$C_RESET"
  printf '  %s— без домена (работают всегда) —%s\n' "$C_BOLD" "$C_RESET"
  for p in "${DOMAINLESS_PROTOCOLS[@]}"; do
    print_proto_line "$p"
  done
  printf '  %s— требуют домен и сертификат —%s\n' "$C_BOLD" "$C_RESET"
  for p in "${TLS_PROTOCOLS[@]}"; do
    print_proto_line "$p"
  done
}

show_status() {
  printf '\n%sСтатус proxy-сервера%s\n' "$C_BOLD" "$C_RESET"
  printf '  IP:     %s\n' "${PUBLIC_IP:-?}"
  printf '  IPv6:   %s\n' "${PUBLIC_IPV6:-не обнаружен}"
  printf '  Домен:  %s\n' "${DOMAIN:-не задан}"
  if [[ -f "${TLS_DIR}/fullchain.pem" ]]; then
    printf '  TLS:    сертификат есть (%s)\n' "${TLS_DIR}/fullchain.pem"
  else
    printf '  TLS:    не настроен\n'
  fi
  if command -v sshd >/dev/null 2>&1; then
    local sshp rl
    sshp=$(ssh_ports | tr '\n' ' ' | sed 's/ $//')
    rl=$(sshd -T 2>/dev/null | awk '$1=="permitrootlogin"{print $2; exit}' || true)
    printf '  SSH:    порты %s; root-логин: %s\n' "${sshp:-?}" "${rl:-?}"
  fi
  if id "$ADMIN_USER" >/dev/null 2>&1; then
    printf '  Админ:  %s (sudo)\n' "$ADMIN_USER"
  fi
  print_protocol_list
  printf '\n  Установлены: %s\n' "${INSTALLED_NOW:-нет}"
  printf '  Клиентские файлы: %s\n' "$CLIENT_DIR"
  if [[ -s "${CLIENT_DIR}/subscription-url.txt" ]]; then
    local sub_line
    sub_line=$(awk '/^BASE64:/ {print $2; exit}' "${CLIENT_DIR}/subscription-url.txt" 2>/dev/null || true)
    if [[ -n "$sub_line" ]]; then printf '  Подписка: %s\n' "$sub_line"; fi
  fi
}

resolve_selection() {
  local input="$1" tok p q seen found
  local -a requested=()
  SELECTION_EXIT=0
  SELECTED_ALL=0
  input="${input//,/ }"
  input="${input#"${input%%[![:space:]]*}"}"
  input="${input%"${input##*[![:space:]]}"}"
  if [[ -z "$input" || "$input" == "none" || "$input" == "no" || "$input" == "exit" || "$input" == "q" ]]; then
    SELECTION_EXIT=1
    SELECTED=()
    return 0
  fi
  for tok in $input; do
    case "$tok" in
      all)
        SELECTED_ALL=1
        for p in "${ALL_PROTOCOLS[@]}"; do
          if proto_requires_domain "$p" && [[ -z "$DOMAIN" ]]; then continue; fi
          if is_installed "$p" && [[ "$FORCE" != "1" ]]; then continue; fi
          requested+=("$p")
        done
        ;;
      domainless|nodomain)
        for p in "${DOMAINLESS_PROTOCOLS[@]}"; do
          if is_installed "$p" && [[ "$FORCE" != "1" ]]; then continue; fi
          requested+=("$p")
        done
        ;;
      none|no|exit|q) ;;
      *)
        found=0
        for p in "${ALL_PROTOCOLS[@]}"; do
          if [[ "${PROTO_NUM[$p]}" == "$tok" || "$p" == "$tok" ]]; then
            requested+=("$p")
            found=1
            break
          fi
        done
        if [[ "$found" == "0" ]]; then
          warn "Неизвестный протокол: ${tok}"
        fi
        ;;
    esac
  done

  SELECTED=()
  for p in "${requested[@]}"; do
    seen=0
    for q in "${SELECTED[@]:-}"; do
      if [[ "$q" == "$p" ]]; then seen=1; break; fi
    done
    if [[ "$seen" == "1" ]]; then continue; fi
    if proto_requires_domain "$p" && [[ -z "$DOMAIN" ]]; then
      warn "Пропускаю ${PROTO_LABEL[$p]}: нужен домен (--domain)."
      continue
    fi
    if is_installed "$p" && [[ "$FORCE" != "1" ]]; then
      warn "Пропускаю ${PROTO_LABEL[$p]}: уже установлен (используйте --force для перенастройки)."
      continue
    fi
    SELECTED+=("$p")
  done
}

prompt_node_names() {
  # Интерактивный запрос названия узла для устанавливаемых протоколов.
  # Пропускается при --yes/без TTY и для протоколов, которым имя задано через --name.
  [[ -t 0 ]] || return 0
  [[ "$ASSUME_YES" == "1" ]] && return 0
  local p v cur def ans
  for p in "${SELECTED[@]}"; do
    [[ "$p" == "ssh" ]] && continue
    if [[ -n "${NAME_OVERRIDES[$p]:-}" ]]; then continue; fi
    v="NODE_NAME_${p}"
    cur="${!v:-}"
    def="${cur:-${NODE_DEFAULT_NAME[$p]:-proxy-$p}}"
    printf '\n'
    read -r -p "Название узла для «${PROTO_LABEL[$p]}» [${def}] (Enter — оставить): " ans || ans=""
    ans="${ans#"${ans%%[![:space:]]*}"}"
    ans="${ans%"${ans##*[![:space:]]}"}"
    [[ -z "$ans" ]] && continue
    printf -v "NODE_NAME_${p}" '%s' "$ans"
  done
}

select_protocols() {
  local input=""
  print_protocol_list
  printf '\nSSH устанавливается всегда. Введите номера через пробел/запятую (all — все доступные неустановленные, none/Enter — выход):\n'
  read -r -p '> ' input || true
  resolve_selection "$input"
}

print_summary() {
  printf '\n%s=== Готово ===%s\n' "$C_BOLD" "$C_RESET"
  printf '  IP:               %s\n' "$PUBLIC_IP"
  printf '  IPv6:             %s\n' "${PUBLIC_IPV6:-не обнаружен}"
  printf '  Домен:            %s\n' "${DOMAIN:-не используется}"
  printf '  Протоколы:        %s\n' "${INSTALLED_NOW:-нет}"
  printf '  Клиентские файлы: %s\n' "$CLIENT_DIR"
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '  DRY-RUN: конфиги в %s, сервисы не запускались.\n' "${DRY_RUN_DIR:-?}"
    printf '  Сгенерированные файлы:\n'
    if [[ -n "$DRY_RUN_DIR" ]]; then
      find "$DRY_RUN_DIR" -type f 2>/dev/null | sort | sed 's/^/    /' || true
    fi
    return 0
  fi
  local sshp rl
  sshp=$(ssh_ports | tr '\n' ' ' | sed 's/ $//')
  rl=$(sshd -T 2>/dev/null | awk '$1=="permitrootlogin"{print $2; exit}' || true)
  printf '  SSH:              порты %s; root-логин: %s\n' "${sshp:-?}" "${rl:-?}"
  printf '  Ключи:            %s/proxy-keys.txt\n' "$CLIENT_DIR"
  printf '\n'
  if [[ -f "${CLIENT_DIR}/proxy-keys.txt" ]]; then
    if [[ "${PRINT_SECRETS:-1}" == "1" && -t 1 ]]; then
      cat "${CLIENT_DIR}/proxy-keys.txt"
    else
      printf '  Ключи:            %s/proxy-keys.txt (содержимое не печатается: stdout не терминал или --no-print-secrets)\n' "$CLIENT_DIR"
    fi
  fi
}

subscription_only_main() {
  check_root
  load_state
  if [[ -n "$DOMAIN_ARG" ]]; then DOMAIN="$DOMAIN_ARG"; fi
  detect_installed
  detect_ipv6
  normalize_validate_ports
  load_subscription_state

  if [[ "$LIST_ONLY" == "1" ]]; then
    if [[ -z "$SUB_TOKEN" ]]; then
      info "Подписка ещё не опубликована (запустите: ma-proxy-installer.sh --subscription-only)."
      exit 0
    fi
    if [[ -n "$DOMAIN" ]]; then SUB_DOMAIN="$DOMAIN"; fi
    if [[ -n "$SUB_PORT_ARG" ]]; then SUB_PORT="$SUB_PORT_ARG"; fi
    validate_subscription_port "$SUB_PORT"
    build_subscription_urls
    printf 'Домен: %s\nПорт:  %s\nURL:   %s\nTXT:   %s\n' "$SUB_DOMAIN" "$SUB_PORT" "$SUB_URL_B64" "$SUB_URL_TXT"
    exit 0
  fi

  if [[ -z "$DOMAIN" ]]; then
    die "Домен не задан: укажите --domain или сначала установите протоколы с доменом."
  fi
  validate_domain "$DOMAIN" || die "Некорректный домен для подписки: ${DOMAIN}"
  publish_subscription
}

# ------------------------------ проверка и восстановление --------------------
HC_FAILS=0
HC_WARNS=0
hc_ok()   { printf '  [ OK ] %s\n' "$*"; }
hc_warn() { printf '  [!]  %s\n' "$*"; HC_WARNS=$((HC_WARNS + 1)); }
hc_fail() { printf '  [FAIL] %s\n' "$*"; HC_FAILS=$((HC_FAILS + 1)); }
hc_info() { printf '  [info] %s\n' "$*"; }

cert_key_match() {
  local crt="$1" key="$2" a b
  [[ -s "$crt" && -s "$key" ]] || return 1
  a=$(openssl x509 -in "$crt" -noout -pubkey 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | awk '{print $1}')
  b=$(openssl pkey -in "$key" -pubout -outform DER 2>/dev/null | sha256sum | awk '{print $1}')
  [[ -n "$a" && "$a" == "$b" ]]
}

health_check() {
  # Только чтение: ничего не меняет на диске (кроме временного файла в /tmp).
  HC_FAILS=0
  HC_WARNS=0
  local saved_ip="${PUBLIC_IP:-}" ip p svc tag port cert key logf code tmpfile
  local all=" ${INSTALLED} ${INSTALLED_NOW} "
  local need_xray=0 need_le=0
  info "Проверка proxy-стека..."
  if [[ ! -f "$STATE_FILE" ]]; then
    hc_fail "нет файла состояния ${STATE_FILE}"
    printf '\nИтого: ошибок 1, предупреждений 0\n'
    return 1
  fi
  hc_ok "state.env найден"

  ip="$(get_public_ip || true)"
  if [[ -z "$ip" ]]; then
    hc_fail "не удалось определить внешний IPv4 (используйте --public-ip)"
    ip="$saved_ip"
  else
    if [[ -z "$saved_ip" ]]; then
      hc_warn "PUBLIC_IP не сохранён в state.env"
    elif [[ "$saved_ip" == "$ip" ]]; then
      hc_ok "внешний IP: ${ip} (совпадает со state)"
    else
      hc_warn "внешний IP изменился: state=${saved_ip}, сейчас=${ip} — выполните --migrate (или --mieru-update)"
    fi
    PUBLIC_IP="$ip"
  fi

  if [[ -n "$DOMAIN" ]]; then
    if validate_domain "$DOMAIN"; then
      if [[ -z "$ip" ]]; then
        hc_fail "DNS: не с чем сравнить A-запись ${DOMAIN} — неизвестен внешний IP"
      elif [[ "$SKIP_DNS_CHECK" == "1" ]]; then
        hc_warn "DNS: проверка A-записи ${DOMAIN} пропущена (--skip-dns-check)"
      elif check_dns "$DOMAIN"; then
        hc_ok "DNS A: ${DOMAIN} -> ${PUBLIC_IP}"
      else
        local dns_ips
        dns_ips=$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ' || true)
        hc_fail "DNS: ${DOMAIN} -> [${dns_ips% }] не указывает на ${PUBLIC_IP} (смените A-запись и дождитесь TTL)"
      fi
    else
      hc_fail "некорректный домен в state: ${DOMAIN}"
    fi
  else
    hc_info "домен не задан — TLS-протоколы и HTTPS-подписка не применяются"
  fi

  # SSH
  if [[ " $all " == *" ssh "* ]]; then
    if service_active ssh || service_active sshd; then
      hc_ok "ssh: сервис sshd активен"
    else
      hc_fail "ssh: сервис ssh/sshd не активен"
    fi
    local sshd_bin sshp any_ssh=0
    sshd_bin=$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)
    if [[ -x "$sshd_bin" ]] && "$sshd_bin" -t >/dev/null 2>&1; then
      hc_ok "ssh: конфиг sshd валиден"
    else
      hc_fail "ssh: sshd не найден или конфиг не проходит sshd -t"
    fi
    while read -r sshp; do
      [[ -n "$sshp" ]] || continue
      if tcp_port_listening "$sshp"; then any_ssh=1; fi
    done < <(ssh_ports)
    if (( any_ssh )); then
      hc_ok "ssh: слушает порт(ы) $(ssh_ports | tr '\n' ' ' | sed 's/ $//')"
    else
      hc_fail "ssh: sshd не слушает ожидаемые порты"
    fi
  fi

  # Xray: проверяем конфиг один раз
  for p in "${ALL_PROTOCOLS[@]}"; do
    case "$p" in
      trojan|vision|xhttp|ws|grpc|reality)
        if [[ " $all " == *" $p "* ]]; then need_xray=1; fi
        ;;
    esac
  done
  if (( need_xray )); then
    if ! command -v xray >/dev/null 2>&1; then
      hc_fail "xray: бинарник не найден"
    elif [[ ! -f "$XRAY_CONFIG" ]]; then
      hc_fail "xray: нет конфига ${XRAY_CONFIG}"
    else
      logf=$(mktemp /tmp/proxy-xray-check.XXXXXX.log)
      if xray run -test -format=json -config "$XRAY_CONFIG" >"$logf" 2>&1; then
        hc_ok "xray: конфиг проходит xray run -test"
      else
        hc_fail "xray: конфиг не проходит проверку: $(tail -n 1 "$logf" 2>/dev/null | tr -d '\r\n')"
      fi
      rm -f "$logf"
    fi
  fi

  # Сервисы, слушатели и конфиги по каждому установленному протоколу
  for p in "${ALL_PROTOCOLS[@]}"; do
    [[ " $all " == *" $p "* ]] || continue
    [[ "$p" == "ssh" ]] && continue
    svc=$(proto_service_name "$p") || { hc_fail "$p: неизвестный протокол"; continue; }
    if service_active "$svc"; then
      hc_ok "$p: сервис ${svc} активен"
    else
      hc_fail "$p: сервис ${svc} не активен"
    fi
    port=$(proto_port "$p")
    if [[ -z "$port" ]]; then
      hc_fail "$p: не задан порт"
    elif [[ "$p" == "hysteria2" ]]; then
      if udp_port_listening "$port"; then hc_ok "$p: UDP/${port} слушается"; else hc_fail "$p: UDP/${port} не слушается"; fi
    else
      if tcp_port_listening "$port"; then hc_ok "$p: TCP/${port} слушается"; else hc_fail "$p: TCP/${port} не слушается"; fi
    fi
    case "$p" in
      trojan|vision|xhttp|ws|grpc|reality)
        tag=$(proto_xray_tag "$p")
        if jq -e --arg t "$tag" '.inbounds[]? | select(.tag==$t)' "$XRAY_CONFIG" >/dev/null 2>&1; then
          hc_ok "$p: inbound ${tag} присутствует в конфиге"
        else
          hc_fail "$p: в ${XRAY_CONFIG} нет inbound ${tag}"
        fi
        ;;
      anytls)
        if command -v sing-box >/dev/null 2>&1 && sing-box check -c "$SINGBOX_CONFIG" >/dev/null 2>&1; then
          hc_ok "anytls: sing-box check OK"
        else
          hc_fail "anytls: конфиг sing-box отсутствует или не проходит проверку"
        fi
        ;;
      naive)
        if command -v caddy >/dev/null 2>&1 && caddy validate --config "$CADDYFILE" --adapter caddyfile >/dev/null 2>&1; then
          hc_ok "naive: Caddyfile валиден"
        else
          hc_fail "naive: Caddyfile отсутствует или не проходит проверку"
        fi
        ;;
      mieru)
        if [[ -f "$MIERU_JSON" ]] && jq -e . "$MIERU_JSON" >/dev/null 2>&1; then
          hc_ok "mieru: JSON-конфиг валиден"
        else
          hc_fail "mieru: конфиг ${MIERU_JSON} отсутствует или невалиден"
        fi
        ;;
      hysteria2)
        if [[ -s "$HY2_CONFIG" ]] && grep -qE '^[[:space:]]*listen:' "$HY2_CONFIG"; then
          hc_ok "hysteria2: конфиг на месте"
        else
          hc_fail "hysteria2: нет ${HY2_CONFIG} или в нём нет listen"
        fi
        ;;
    esac
  done

  # TLS/Let's Encrypt и nginx
  for p in "${TLS_PROTOCOLS[@]}"; do
    if [[ " $all " == *" $p "* ]]; then need_le=1; fi
  done
  if [[ " $all " == *" hysteria2 "* && "$HY2_CERT_MODE" == "letsencrypt" ]]; then need_le=1; fi
  if [[ -f "$SUB_STATE" && -n "$DOMAIN" ]]; then need_le=1; fi
  if (( need_le )); then
    if [[ -z "$DOMAIN" ]]; then
      hc_fail "TLS-протоколы/подписка установлены, но DOMAIN пуст"
    else
      cert="${TLS_DIR}/fullchain.pem"
      key="${TLS_DIR}/privkey.pem"
      if [[ -s "$cert" && -s "$key" ]]; then
        if cert_matches_domain "$cert" "$DOMAIN"; then
          hc_ok "TLS: сертификат соответствует ${DOMAIN}"
        else
          hc_fail "TLS: сертификат в ${TLS_DIR} не соответствует ${DOMAIN}"
        fi
        if cert_key_match "$cert" "$key"; then
          hc_ok "TLS: сертификат и приватный ключ совпадают"
        else
          hc_fail "TLS: сертификат и приватный ключ не совпадают"
        fi
        if openssl x509 -in "$cert" -noout -checkend 0 >/dev/null 2>&1; then
          hc_ok "TLS: сертификат действителен до $(openssl x509 -in "$cert" -noout -enddate 2>/dev/null | sed 's/^notAfter=//')"
          if ! openssl x509 -in "$cert" -noout -checkend 604800 >/dev/null 2>&1; then
            hc_warn "TLS: сертификат истекает менее чем через 7 дней"
          fi
        else
          hc_fail "TLS: сертификат истёк или не читается"
        fi
      else
        hc_fail "TLS: нет ${cert} или ${key}"
      fi
      if systemctl is-active --quiet certbot.timer 2>/dev/null; then
        hc_ok "TLS: certbot.timer активен"
      else
        hc_warn "TLS: certbot.timer не активен — автопродление может не работать"
      fi
      if [[ -r "/etc/letsencrypt/renewal/${DOMAIN}.conf" ]]; then
        hc_ok "TLS: renewal-конфиг certbot на месте"
      else
        hc_warn "TLS: нет /etc/letsencrypt/renewal/${DOMAIN}.conf"
      fi
      if service_active nginx; then
        hc_ok "nginx: активен"
      else
        hc_fail "nginx: не активен"
      fi
      if command -v nginx >/dev/null 2>&1 && nginx -t >/dev/null 2>&1; then
        hc_ok "nginx: конфигурация валидна"
      else
        hc_fail "nginx: конфигурация не проходит nginx -t"
      fi
      if tcp_port_listening "$NGINX_HTTP_PORT"; then
        hc_ok "nginx: TCP/${NGINX_HTTP_PORT} (HTTP для ACME/заглушки) слушается"
      else
        hc_fail "nginx: TCP/${NGINX_HTTP_PORT} не слушается — HTTP-01 продление сломано"
      fi
      if command -v curl >/dev/null 2>&1; then
        code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 -H "Host: ${DOMAIN}" "http://127.0.0.1:${NGINX_HTTP_PORT}/" 2>/dev/null || true)
        if [[ "$code" == "200" ]]; then
          hc_ok "nginx: локально отдаёт заглушку (HTTP 200)"
        else
          hc_fail "nginx: локальная проверка http://127.0.0.1:${NGINX_HTTP_PORT}/ (Host: ${DOMAIN}) вернула HTTP ${code:-000}"
        fi
      fi
    fi
  fi

  # HTTPS-подписка
  if [[ -f "$SUB_STATE" ]]; then
    load_subscription_state
    if [[ -z "$SUB_DOMAIN" || -z "$SUB_TOKEN" ]]; then
      hc_fail "subscription.env неполный (нет SUB_DOMAIN/SUB_TOKEN)"
    elif [[ -n "$DOMAIN" && "$SUB_DOMAIN" != "$DOMAIN" ]]; then
      hc_fail "подписка: SUB_DOMAIN=${SUB_DOMAIN} не совпадает с DOMAIN=${DOMAIN} — выполните --repair/--migrate"
    else
      local stem local_b64
      stem=$(subscription_file_stem)
      local_b64=$(subscription_client_file b64)
      build_subscription_urls
      if service_active nginx && tcp_port_listening "$SUB_PORT"; then
        hc_ok "подписка: nginx слушает порт ${SUB_PORT}/tcp"
      else
        hc_fail "подписка: nginx не активен или не слушает ${SUB_PORT}/tcp"
      fi
      if [[ -s "$local_b64" ]]; then
        if command -v curl >/dev/null 2>&1; then
          tmpfile=$(mktemp /tmp/proxy-sub-check.XXXXXX.b64)
          if curl -fsS --noproxy '*' --max-time 10 \
              --resolve "${SUB_DOMAIN}:${SUB_PORT}:127.0.0.1" \
              "$SUB_URL_B64" -o "$tmpfile" 2>/dev/null; then
            if cmp -s "$tmpfile" "$local_b64"; then
              hc_ok "подписка: HTTPS-URL отвечает, содержимое совпадает с ${stem}.b64"
            else
              hc_fail "подписка: HTTPS-URL отдаёт файл, отличающийся от ${stem}.b64"
            fi
          else
            hc_fail "подписка: локальная HTTPS-проверка не прошла (${SUB_DOMAIN}:${SUB_PORT})"
          fi
          rm -f "$tmpfile"
        else
          hc_warn "подписка: curl не установлен — HTTPS-проверка пропущена"
        fi
      else
        hc_fail "подписка: нет ${local_b64} (${stem}.b64)"
      fi
      if [[ -s "${CLIENT_DIR}/subscription-url.txt" ]]; then
        hc_ok "подписка: ${CLIENT_DIR}/subscription-url.txt на месте"
      else
        hc_warn "подписка: нет ${CLIENT_DIR}/subscription-url.txt"
      fi
    fi
  else
    hc_info "HTTPS-подписка не опубликована (subscription.env отсутствует) — пропускаю проверку"
  fi

  # Клиентские файлы
  local check_b64
  check_b64=$(subscription_client_file b64)
  if [[ -d "$CLIENT_DIR" && -s "${CLIENT_DIR}/proxy-keys.txt" && -s "$check_b64" ]]; then
    hc_ok "клиентские файлы на месте (${CLIENT_DIR})"
  else
    hc_fail "клиентские файлы отсутствуют или пусты (${CLIENT_DIR})"
  fi
  if [[ -n "$saved_ip" && "$saved_ip" != "$PUBLIC_IP" ]]; then
    if grep -rqsF -- "$saved_ip" "$CLIENT_DIR" 2>/dev/null; then
      hc_warn "в клиентских файлах упоминается старый IP ${saved_ip} — выполните --mieru-update или --migrate"
    fi
  fi

  printf '\nИтого: ошибок %d, предупреждений %d\n' "$HC_FAILS" "$HC_WARNS"
  (( HC_FAILS == 0 ))
}

check_only_main() {
  check_root
  load_state
  if [[ -n "$DOMAIN_ARG" ]]; then DOMAIN="$DOMAIN_ARG"; fi
  if [[ -n "$REALITY_SNI_ARG" ]]; then REALITY_SNI="$REALITY_SNI_ARG"; fi
  detect_ipv6
  detect_installed
  if health_check; then exit 0; else exit 1; fi
}

client_refresh_main() {
  check_root
  [[ -f "$STATE_FILE" ]] || die "Нет ${STATE_FILE}: обновлять нечего (стек не установлен)"
  load_state
  if [[ -n "$DOMAIN_ARG" ]]; then DOMAIN="$DOMAIN_ARG"; fi
  if [[ -n "$REALITY_SNI_ARG" ]]; then REALITY_SNI="$REALITY_SNI_ARG"; fi
  if [[ -n "$DOMAIN" ]]; then validate_domain "$DOMAIN" || die "Некорректный домен: ${DOMAIN}"; fi
  local new_ip p
  new_ip="$(get_public_ip || true)"
  [[ -n "$new_ip" ]] || die "Не удалось определить внешний IPv4. Укажите --public-ip."
  PUBLIC_IP="$new_ip"
  info "Внешний IP: ${PUBLIC_IP}"
  detect_ipv6
  normalize_validate_ports
  detect_installed
  # Для обновления клиентских ссылок берём все протоколы из state, даже если
  # какой-то сервис сейчас остановлен (это покажет --check).
  for p in ${INSTALLED:-}; do
    if [[ " ${INSTALLED_NOW} " != *" ${p} "* ]]; then
      INSTALLED_NOW="${INSTALLED_NOW:+$INSTALLED_NOW }${p}"
    fi
  done
  write_client_files
  save_state
  if [[ -f "$SUB_STATE" && -n "$DOMAIN" ]]; then
    PUBLISH_SUBSCRIPTION=1
    publish_subscription
  else
    info "Подписка не опубликована (нет subscription.env) — обновлены только локальные файлы."
  fi
  ok "Клиентские файлы обновлены (IP ${PUBLIC_IP})."
}

maintenance_main() {
  # Восстановление по state.env: переустанавливает конфиги установленных
  # протоколов с теми же секретами, запускает сервисы, перегенерирует клиентские
  # файлы, переопубликовывает подписку и проверяет здоровье стека.
  check_root
  check_os
  [[ -f "$STATE_FILE" ]] || die "Нет ${STATE_FILE}: стек не установлен — восстанавливать нечего"
  if [[ "$MIGRATE" == "1" ]]; then info "Восстановление proxy-стека после переноса (migrate)..."; else info "Восстановление proxy-стека (repair)..."; fi
  load_state
  apply_decoy_site_source
  if [[ -n "$DOMAIN_ARG" ]]; then DOMAIN="$DOMAIN_ARG"; fi
  if [[ -n "$REALITY_SNI_ARG" ]]; then REALITY_SNI="$REALITY_SNI_ARG"; fi
  if [[ -n "$DOMAIN" ]]; then validate_domain "$DOMAIN" || die "Некорректный домен: ${DOMAIN}"; fi

  detect_ipv6
  local old_ip="$PUBLIC_IP" new_ip
  new_ip="$(get_public_ip || true)"
  [[ -n "$new_ip" ]] || die "Не удалось определить внешний IPv4. Укажите --public-ip."
  PUBLIC_IP="$new_ip"
  if [[ -z "$old_ip" ]]; then
    info "Внешний IP: ${PUBLIC_IP}"
  elif [[ "$old_ip" != "$PUBLIC_IP" ]]; then
    ok "Внешний IP изменился: ${old_ip} -> ${PUBLIC_IP}"
  else
    info "Внешний IP: ${PUBLIC_IP} (без изменений)"
  fi
  if [[ -n "$DOMAIN" && "$SKIP_DNS_CHECK" != "1" ]]; then
    if ! check_dns "$DOMAIN"; then
      die "DNS: ${DOMAIN} не указывает на ${PUBLIC_IP}. Переключите A-запись (или запустите с --skip-dns-check, затем проверьте --check)."
    fi
    ok "DNS: ${DOMAIN} -> ${PUBLIC_IP}"
  fi

  normalize_validate_ports
  install_base_packages
  detect_installed
  local -a targets=()
  local p
  for p in "${ALL_PROTOCOLS[@]}"; do
    if [[ " ${INSTALLED} " == *" ${p} "* || " ${INSTALLED_NOW} " == *" ${p} "* ]]; then
      targets+=("$p")
    fi
  done
  if (( ${#targets[@]} == 0 )); then
    die "В ${STATE_FILE} не перечислено ни одного установленного протокола — восстанавливать нечего"
  fi
  info "Будут восстановлены протоколы: ${targets[*]}"

  assert_existing_secret_state
  ensure_secrets
  ensure_tls_group
  if list_contains ssh "${targets[@]}"; then install_ssh; fi

  local needs_tls=0
  for p in "${targets[@]}"; do
    case "$p" in
      trojan|vision|xhttp|anytls|naive|ws|grpc) needs_tls=1 ;;
      hysteria2) [[ -n "$DOMAIN" ]] && needs_tls=1 ;;
    esac
  done
  if [[ -f "$SUB_STATE" && -n "$DOMAIN" ]]; then needs_tls=1; fi
  if [[ "$needs_tls" == "1" && -z "$DOMAIN" ]]; then
    die "В state установлены TLS-протоколы/подписка, но DOMAIN пуст — укажите --domain"
  fi
  if [[ "$needs_tls" == "1" ]]; then setup_tls; fi

  local -a xray_protos=()
  for p in "${targets[@]}"; do
    case "$p" in
      ssh) ;;
      mieru) install_mieru ;;
      hysteria2) install_hysteria2 ;;
      trojan|vision|xhttp|ws|grpc|reality) xray_protos+=("$p") ;;
      anytls) install_anytls ;;
      naive) install_naive ;;
    esac
  done
  if (( ${#xray_protos[@]} > 0 )); then
    install_xray_core
    if list_contains reality "${xray_protos[@]}"; then ensure_reality_secrets; fi
    apply_xray_inbounds "${xray_protos[@]}"
  fi

  INSTALLED="${targets[*]}"
  detect_installed
  write_client_files
  save_state
  if [[ -f "$SUB_STATE" && -n "$DOMAIN" && "$NO_REPUBLISH_SUB" != "1" ]]; then
    publish_subscription
  fi
  print_summary

  info "Проверка состояния после восстановления..."
  if ! health_check; then
    die "Восстановление выполнено, но проверка выявила ошибки (см. выше)"
  fi
  ok "Восстановление завершено; проверки пройдены."
}

# ------------------------------ main ----------------------------------------
main() {
  parse_args "$@"
  if [[ "$CHECK_ONLY" == "1" ]]; then
    check_only_main
    exit $?
  fi
  if [[ "$REPAIR" == "1" || "$MIGRATE" == "1" ]]; then
    maintenance_main
    exit 0
  fi
  if [[ "$MIERU_UPDATE" == "1" ]]; then
    client_refresh_main
    exit 0
  fi
  if [[ "$SUBSCRIPTION_ONLY" == "1" ]]; then
    subscription_only_main
    exit 0
  fi
  apply_dry_run_paths

  if [[ "$LIST_ONLY" == "1" ]]; then
    load_state
    PUBLIC_IP="${PUBLIC_IP:-$(get_public_ip || true)}"
    resolve_domain || true
    if [[ -f "${TLS_DIR}/fullchain.pem" ]]; then TLS_READY=1; fi
    detect_ipv6
    detect_installed
    show_status
    exit 0
  fi

  check_root
  check_os
  info "MA Proxy Installer ${SCRIPT_VERSION}"
  load_state
  apply_decoy_site_source
  normalize_validate_ports
  install_base_packages
  if [[ -t 0 && -z "$PROTOCOLS_ARG" ]]; then
    info "Интерактивный режим: протоколы выбираются в меню; без выбора установка не начнётся."
  fi

  PUBLIC_IP="$(get_public_ip || true)"
  if [[ -z "$PUBLIC_IP" ]]; then
    die "Не удалось определить внешний IPv4. Укажите --public-ip."
  fi
  info "Внешний IP: ${PUBLIC_IP}"
  detect_ipv6

  resolve_domain
  if [[ "$PUBLISH_SUBSCRIPTION" == "1" && -z "$DOMAIN" ]]; then
    die "Для HTTPS-подписки нужен домен и сертификат. Уберите --subscription или запустите с --domain."
  fi
  detect_installed
  if [[ -f "${TLS_DIR}/fullchain.pem" ]]; then TLS_READY=1; fi
  if [[ -z "$DOMAIN" ]]; then
    for p in "${TLS_PROTOCOLS[@]}"; do
      if is_installed "$p"; then
        warn "Домен не задан, но TLS-протоколы уже установлены (${p}). Укажите --domain, чтобы обновить ссылки."
        break
      fi
    done
  fi

  if [[ -n "$PROTOCOLS_ARG" ]]; then
    resolve_selection "$PROTOCOLS_ARG"
  else
    if [[ ! -t 0 ]]; then
      die "Нет TTY для интерактивного выбора. Используйте --protocols или --list."
    fi
    select_protocols
  fi

  if [[ ${#SELECTED[@]} -eq 0 && -z "$INSTALLED_NOW" ]]; then
    info "Ничего не выбрано — выход."
    exit 0
  fi
  if [[ "$SELECTION_EXIT" == "1" ]]; then
    info "Выход без изменений."
    exit 0
  fi

  # Защита от случайной установки всего списка через --protocols all / пункт all
  if [[ "$SELECTED_ALL" == "1" && ${#SELECTED[@]} -gt 0 ]]; then
    info "Выбрано протоколов: ${#SELECTED[@]} — ${SELECTED[*]}"
    if [[ "$ASSUME_YES" != "1" ]]; then
      if [[ ! -t 0 ]]; then
        die "--protocols all требует подтверждения: добавьте --yes или перечислите протоколы явно."
      fi
      if ! ask_yes_no "Установить все перечисленные протоколы?" "n"; then
        info "Отменено пользователем — ничего не установлено."
        exit 0
      fi
    fi
  fi

  # Интерактивно спросить название узла для каждого выбранного протокола
  # (не спрашивается при --yes/без TTY и для протоколов с --name).
  prompt_node_names

  # Проверка конфликта SUB_PORT с уже установленными И выбранными в этом запуске протоколами
  # (должна выполняться после resolve_selection: port_reservation_label смотрит на SELECTED).
  validate_subscription_preflight

  # Нужен ли TLS (домен + Let's Encrypt)
  local needs_tls=0 p
  for p in "${SELECTED[@]}"; do
    case "$p" in
      trojan|vision|xhttp|anytls|naive|ws|grpc) needs_tls=1 ;;
      hysteria2)
        if [[ -n "$DOMAIN" ]]; then needs_tls=1; fi
        ;;
    esac
  done
  for p in "${TLS_PROTOCOLS[@]}"; do
    if is_installed "$p" && [[ -n "$DOMAIN" ]]; then needs_tls=1; fi
  done
  if [[ -n "$DOMAIN" && ( "$PUBLISH_SUBSCRIPTION" == "1" || -f "$SUB_STATE" ) ]]; then needs_tls=1; fi
  if [[ "$needs_tls" == "1" && -z "$DOMAIN" ]]; then
    die "Для выбранных протоколов нужен домен (--domain)."
  fi

  validate_port_changes_after_selection
  assert_existing_secret_state
  ensure_secrets
  save_state
  ensure_tls_group

  # SSH обязателен: проверяем/устанавливаем первым, чтобы всегда был рабочий вариант
  install_ssh
  mark_installed ssh

  if [[ "$needs_tls" == "1" ]]; then
    setup_tls
  fi

  # Установка выбранных протоколов
  local -a xray_protos=()
  for p in "${SELECTED[@]}"; do
    case "$p" in
      ssh) ;;
      mieru) install_mieru; mark_installed mieru ;;
      hysteria2) install_hysteria2; mark_installed hysteria2 ;;
      trojan|vision|xhttp|ws|grpc|reality) xray_protos+=("$p") ;;
      anytls) install_anytls; mark_installed anytls ;;
      naive) install_naive; mark_installed naive ;;
    esac
  done
  if (( ${#xray_protos[@]} > 0 )); then
    install_xray_core
    if list_contains reality "${xray_protos[@]}"; then ensure_reality_secrets; save_state; fi
    apply_xray_inbounds "${xray_protos[@]}"
    for p in "${xray_protos[@]}"; do mark_installed "$p"; done
  fi

  detect_installed
  write_client_files
  save_state
  if [[ "$PUBLISH_SUBSCRIPTION" == "1" || ( -f "$SUB_STATE" && -n "$DOMAIN" && "$NO_REPUBLISH_SUB" != "1" ) ]]; then
    publish_subscription
  fi
  print_summary
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
