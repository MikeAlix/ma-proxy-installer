#!/usr/bin/env bash
# =============================================================================
#  ma-proxy-route-installer.sh — автономный установщик входного route-узла
#  MA Proxy для Debian 13.
#
#  Назначение: принимать трафик от клиентов на этом узле и маршрутизировать
#  его: российские домены/IP — напрямую (direct, через IP этого узла),
#  остальное — на зарубежный основной сервер по выбранному upstream-протоколу
#  (VLESS+TLS+Vision, VLESS+REALITY+Vision, VLESS+TLS+XHTTP/WS/gRPC).
#
#  Скрипт самодостаточен и не требует основного ma-proxy-installer.sh.
#  Он НЕ устанавливает SSH, не настраивает firewall/UFW/nftables, не меняет
#  систему. Устанавливаются только зависимости, Xray нужных inbound-протоколов,
#  nginx/certbot (только если нужен TLS/сертификат/подписка), а также
#  генерируются клиентские файлы и файл подписки.
#
#  Поддерживаемые ВХОДНЫЕ протоколы:
#    vision   — VLESS + TLS + Vision (TCP 443 по умолчанию)
#    reality  — VLESS + REALITY + Vision (TCP 8446; домен/сертификат не нужен)
#    xhttp    — VLESS + TLS + XHTTP (TCP 8448)
#    ws       — VLESS + TLS + WebSocket (TCP 8451)
#    grpc     — VLESS + TLS + gRPC (TCP 8452)
#
#  Upstream (маршрут на зарубежный сервер) сейчас: VLESS + TLS + Vision.
# =============================================================================

set -Eeuo pipefail
umask 077

ROUTE_VERSION="1.5.2"

# ------------------------------ вывод ----------------------------------------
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

# ------------------------------ пути route-узла ------------------------------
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
XRAY_CONFIG="/usr/local/etc/xray/config.json"

ROUTE_PROTOCOLS=(vision reality xhttp ws grpc)
ROUTE_TLS_PROTOCOLS=(vision xhttp ws grpc)
ROUTE_EXTERNAL_PROTOCOLS=(xhttp ws grpc)
ROUTE_SELECTED=(vision)
INSTALLED_NOW=""
INSTALLED=""

# ------------------------------ параметры запуска -----------------------------
DOMAIN_ARG=""
EMAIL_ARG=""
PUBLIC_IP_ARG=""
PROTOCOLS_ARG=""
LISTEN_PORT_ARG=""
REALITY_SNI_ARG=""
DECOY_SITE_ARG=""
DECOY_TITLE_ARG=""
DECOY_DESCRIPTION_ARG=""
DRY_RUN=0
DRY_RUN_DIR=""
ASSUME_YES=0
SKIP_DNS_CHECK=0
LIST_ONLY=0
NO_DOMAIN=0
PRINT_SECRETS=1
PUBLISH_SUBSCRIPTION=0
SUBSCRIPTION_ONLY=0
SUB_PORT_ARG=""
ROTATE_SUBSCRIPTION_TOKEN=0
NO_REPUBLISH_SUB=0
APPLY_ONLY=0
NO_SSL=0
SSL_EXPLICIT=0
EXTERNAL_TLS=0
EXTERNAL_TLS_ARG=""
PUBLIC_PORT_ARG=""
PUBLIC_PORT="${PUBLIC_PORT:-443}"
TLS_CERT_ARG=""
TLS_KEY_ARG=""
IPV6_MODE="${IPV6_MODE:-auto}"
PUBLIC_IPV6=""
IPV6_AVAILABLE=0
BIND_ADDR="0.0.0.0"
BIND_HOST="0.0.0.0"

# Параметры upstream (сохраняются в route.env).
UPSTREAM_PROTOCOL="vision"
UPSTREAM_PROTOCOL_EXPLICIT=0
UPSTREAM_AUTO=0
UPSTREAM_HOST=""
UPSTREAM_PORT=""
UPSTREAM_UUID=""
UPSTREAM_FLOW="xtls-rprx-vision"
UPSTREAM_SNI=""
UPSTREAM_FP="firefox"
UPSTREAM_PUBLIC_KEY=""
UPSTREAM_SHORT_ID=""
UPSTREAM_PATH=""
UPSTREAM_XHTTP_MODE=""
UPSTREAM_SERVICE_NAME=""
UPSTREAM_HOST_HEADER=""
UPSTREAM_SPIDER_X="/"
UPSTREAM_STATE_ARG=""
UPSTREAM_PROTOCOL_ARG=""
UPSTREAM_HOST_ARG=""
UPSTREAM_PORT_ARG=""
UPSTREAM_UUID_ARG=""
UPSTREAM_FLOW_ARG=""
UPSTREAM_SNI_ARG=""
UPSTREAM_FP_ARG=""
UPSTREAM_PUBLIC_KEY_ARG=""
UPSTREAM_SHORT_ID_ARG=""
UPSTREAM_PATH_ARG=""
UPSTREAM_XHTTP_MODE_ARG=""
UPSTREAM_SERVICE_NAME_ARG=""
UPSTREAM_HOST_HEADER_ARG=""
UPSTREAM_SPIDER_X_ARG=""
UPS_INSTALLED=""

# ------------------------------ порты -----------------------------------------
PORT_VARS=(VISION_PORT REALITY_PORT XHTTP_TLS_PORT WS_PORT GRPC_PORT NGINX_HTTP_PORT)
declare -A PORT_ENV_OVERRIDES=()
for _port_var in "${PORT_VARS[@]}"; do
  if [[ -n "${!_port_var+x}" ]]; then
    PORT_ENV_OVERRIDES["$_port_var"]="${!_port_var}"
  fi
done
unset _port_var
# Вход route-узла по умолчанию — 443/tcp (как у прежнего route-02).
VISION_PORT="${VISION_PORT:-443}"
REALITY_PORT="${REALITY_PORT:-8446}"
XHTTP_TLS_PORT="${XHTTP_TLS_PORT:-8448}"
WS_PORT="${WS_PORT:-8451}"
GRPC_PORT="${GRPC_PORT:-8452}"
NGINX_HTTP_PORT="${NGINX_HTTP_PORT:-80}"

# ------------------------------ состояние ------------------------------------
DOMAIN=""
EMAIL=""
PUBLIC_IP=""
CERT_MODE="none"
TLS_READY=0
VLESS_UUID=""
VLESS_PATH=""
GRPC_SERVICE=""
XHTTP_PATH=""
WS_PATH=""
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

NODE_NAME_vision=""
NODE_NAME_reality=""
NODE_NAME_xhttp=""
NODE_NAME_ws=""
NODE_NAME_grpc=""
declare -A NODE_DEFAULT_NAME=(
  [vision]="proxy-vision-tls"
  [reality]="proxy-reality"
  [xhttp]="proxy-xhttp-tls"
  [ws]="proxy-ws-tls"
  [grpc]="proxy-grpc-tls"
)
declare -A NAME_OVERRIDES=()

# ------------------------------ маршрут-хелперы -------------------------------
route_proto_port() {
  case "$1" in
    vision) echo "$VISION_PORT" ;;
    reality) echo "$REALITY_PORT" ;;
    xhttp) echo "$XHTTP_TLS_PORT" ;;
    ws) echo "$WS_PORT" ;;
    grpc) echo "$GRPC_PORT" ;;
    *) return 1 ;;
  esac
}

upstream_default_port() {
  case "$1" in
    vision) echo "8445" ;;
    reality) echo "8446" ;;
    xhttp) echo "8448" ;;
    ws) echo "8451" ;;
    grpc) echo "8452" ;;
    *) return 1 ;;
  esac
}

upstream_default_flow() {
  case "$1" in
    vision|reality) echo "xtls-rprx-vision" ;;
    xhttp|ws|grpc) echo "" ;;
    *) return 1 ;;
  esac
}

upstream_proto_label() {
  case "$1" in
    vision) echo "VLESS+TLS+Vision" ;;
    reality) echo "VLESS+REALITY+Vision" ;;
    xhttp) echo "VLESS+TLS+XHTTP" ;;
    ws) echo "VLESS+TLS+WebSocket" ;;
    grpc) echo "VLESS+TLS+gRPC" ;;
    *) echo "$1" ;;
  esac
}

route_ask() {
  local prompt="$1" def="${2:-}" var="$3" reply=""
  if [[ -n "$def" ]]; then
    read -r -p "${prompt} [${def}]: " reply || true
    reply="${reply:-$def}"
  else
    read -r -p "${prompt}: " reply || true
  fi
  printf -v "$var" '%s' "$reply"
}

route_ask_required() {
  local prompt="$1" def="${2:-}" var="$3"
  while :; do
    route_ask "$prompt" "$def" "$var"
    if [[ -n "${!var:-}" ]]; then return 0; fi
    warn "Значение обязательно."
    def=""
  done
}

route_ask_yes_no() {
  local prompt="$1" def="$2" var="$3" reply=""
  while :; do
    read -r -p "${prompt} [$([[ "$def" == "y" ]] && echo "Y/n" || echo "y/N")]: " reply || true
    reply="${reply:-$def}"
    case "${reply,,}" in
      y|yes|д|да) printf -v "$var" 'y'; return 0 ;;
      n|no|н|нет) printf -v "$var" 'n'; return 0 ;;
      *) warn "Ответьте y или n" ;;
    esac
  done
}

route_prepare_external_tls() {
  local target_cert="${TLS_DIR}/fullchain.pem"
  local target_key="${TLS_DIR}/privkey.pem"
  local src_cert="${TLS_CERT_ARG:-$target_cert}"
  local src_key="${TLS_KEY_ARG:-$target_key}"
  [[ -s "$src_cert" ]] || die "SSL-установка отключена, но не найден сертификат: ${src_cert}. Положите fullchain.pem/privkey.pem в ${TLS_DIR} или укажите --tls-cert/--tls-key."
  [[ -s "$src_key" ]] || die "SSL-установка отключена, но не найден ключ: ${src_key}. Положите fullchain.pem/privkey.pem в ${TLS_DIR} или укажите --tls-cert/--tls-key."
  ensure_tls_group
  install -d -m 750 -o root -g ma-proxy-tls "$TLS_DIR" || die "Не удалось создать ${TLS_DIR}"
  if [[ "$src_cert" != "$target_cert" ]]; then
    install -m 640 -o root -g ma-proxy-tls "$src_cert" "$target_cert" || die "Не удалось скопировать сертификат в ${target_cert}"
  fi
  if [[ "$src_key" != "$target_key" ]]; then
    install -m 640 -o root -g ma-proxy-tls "$src_key" "$target_key" || die "Не удалось скопировать ключ в ${target_key}"
  fi
  chown root:ma-proxy-tls "$target_cert" "$target_key" 2>/dev/null || true
  chmod 640 "$target_cert" "$target_key" 2>/dev/null || true
  CERT_MODE="external"
  TLS_READY=1
  ok "SSL: используются внешние сертификаты из proxy-контейнера (${src_cert})"
}

proto_node_name() {
  local p="$1" v="NODE_NAME_${1}"
  if [[ -n "${!v:-}" ]]; then
    printf '%s' "${!v}"
  else
    printf '%s' "${NODE_DEFAULT_NAME[$p]:-proxy-$p}"
  fi
}

proto_node_uri() {
  jq -rn --arg s "$(proto_node_name "$1")" '$s|@uri'
}

add_node_name() {
  local spec="$1" proto name p ok
  [[ "$spec" =~ [[:cntrl:]] ]] && die "--name: имя не должно содержать управляющих символов/переводов строк"
  if [[ "$spec" != *=* ]]; then
    name="$spec"
    for p in "${ROUTE_PROTOCOLS[@]}"; do
      NAME_OVERRIDES["$p"]="$name"
      printf -v "NODE_NAME_${p}" '%s' "$name"
    done
    return 0
  fi
  proto="${spec%%=*}"
  name="${spec#*=}"
  ok=0
  for p in "${ROUTE_PROTOCOLS[@]}"; do
    if [[ "$p" == "$proto" ]]; then ok=1; break; fi
  done
  [[ "$ok" == "1" ]] || die "Неизвестный протокол в --name: ${proto} (доступны: ${ROUTE_PROTOCOLS[*]})"
  NAME_OVERRIDES["$proto"]="$name"
  printf -v "NODE_NAME_${proto}" '%s' "$name"
}

is_installed() {
  [[ " ${INSTALLED_NOW} " == *" $1 "* ]]
}

random_hex() { openssl rand -hex "${1:-16}"; }

find_route_tls_needed() {
  local p
  if [[ "${PUBLISH_SUBSCRIPTION:-0}" == "1" || -f "$SUB_STATE" ]]; then
    # Подписка публикуется по HTTPS и требует домен/сертификат.
    [[ -n "$DOMAIN" ]] || return 2
  fi
  for p in "${ROUTE_SELECTED[@]}"; do
    if [[ " ${ROUTE_TLS_PROTOCOLS[*]} " == *" ${p} "* ]]; then
      [[ -n "$DOMAIN" ]] || return 2
      return 0
    fi
  done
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
  ss -lntH 2>/dev/null | awk -v p="$port" '{ n=split($4,a,":"); if (a[n]==p) found=1 } END { exit(found ? 0 : 1) }'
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

random_uuid() {
  if command -v uuidgen >/dev/null 2>&1; then uuidgen | tr '[:upper:]' '[:lower:]'
  else cat /proc/sys/kernel/random/uuid; fi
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
  [[ -s "$sub_txt" && -s "$sub_b64" ]] || die "Нет ${sub_b64}. Сначала сгенерируйте клиентские файлы (ma-proxy-route-installer.sh)."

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
    printf 'Секретный токен в URL; не публикуйте его. Сменить: ma-proxy-route-installer.sh --subscription-only --rotate-subscription-token\n'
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

# ------------------------------ состояние route-узла --------------------------
load_state() {
  local pv np nv
  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    . "$STATE_FILE"
  fi
  DOMAIN="${DOMAIN:-}"
  EMAIL="${EMAIL:-}"
  PUBLIC_IP="${PUBLIC_IP:-}"
  CERT_MODE="${CERT_MODE:-none}"
  INSTALLED="${INSTALLED:-}"
  VLESS_UUID="${VLESS_UUID:-}"
  VLESS_PATH="${VLESS_PATH:-}"
  GRPC_SERVICE="${GRPC_SERVICE:-}"
  XHTTP_PATH="${XHTTP_PATH:-}"
  WS_PATH="${WS_PATH:-}"
  FINGERPRINT="${FINGERPRINT:-firefox}"
  XHTTP_MODE="${XHTTP_MODE:-auto}"
  EXTERNAL_TLS="${EXTERNAL_TLS:-0}"
  PUBLIC_PORT="${PUBLIC_PORT:-443}"
  DECOY_TITLE="${DECOY_TITLE:-}"
  DECOY_DESCRIPTION="${DECOY_DESCRIPTION:-}"
  DECOY_CUSTOM="${DECOY_CUSTOM:-0}"
  REALITY_PRIVATE_KEY="${REALITY_PRIVATE_KEY:-}"
  REALITY_PUBLIC_KEY="${REALITY_PUBLIC_KEY:-}"
  REALITY_SHORT_ID="${REALITY_SHORT_ID:-}"
  REALITY_SNI="${REALITY_SNI:-www.microsoft.com}"
  VISION_PORT="${VISION_PORT:-443}"
  REALITY_PORT="${REALITY_PORT:-8446}"
  XHTTP_TLS_PORT="${XHTTP_TLS_PORT:-8448}"
  WS_PORT="${WS_PORT:-8451}"
  GRPC_PORT="${GRPC_PORT:-8452}"
  NGINX_HTTP_PORT="${NGINX_HTTP_PORT:-80}"

  for pv in "${PORT_VARS[@]}"; do
    if [[ -n "${PORT_ENV_OVERRIDES[$pv]:-}" ]]; then
      printf -v "$pv" '%s' "${PORT_ENV_OVERRIDES[$pv]}"
    fi
  done
  for np in "${ROUTE_PROTOCOLS[@]}"; do
    nv="NODE_NAME_${np}"
    printf -v "$nv" '%s' "${!nv:-}"
  done
  if [[ -n "${REALITY_SNI_ARG:-}" ]]; then REALITY_SNI="$REALITY_SNI_ARG"; fi
  if [[ -n "${DECOY_TITLE_ARG:-}" ]]; then DECOY_TITLE="$DECOY_TITLE_ARG"; fi
  if [[ -n "${DECOY_DESCRIPTION_ARG:-}" ]]; then DECOY_DESCRIPTION="$DECOY_DESCRIPTION_ARG"; fi
  if [[ "$CERT_MODE" == "letsencrypt" || "$CERT_MODE" == "external" ]]; then TLS_READY=1; else TLS_READY=0; fi
  if [[ -n "${NAME_OVERRIDES[*]:-}" ]]; then
    for np in "${!NAME_OVERRIDES[@]}"; do
      printf -v "NODE_NAME_${np}" '%s' "${NAME_OVERRIDES[$np]}"
    done
  fi
}

save_state() {
  mkdir -p "$STATE_DIR" || die "Не удалось создать ${STATE_DIR}"
  if [[ "$DRY_RUN" != "1" ]]; then
    ensure_tls_group
    if getent group ma-proxy-tls >/dev/null 2>&1; then
      chown root:ma-proxy-tls "$STATE_DIR" 2>/dev/null || true
      chmod 750 "$STATE_DIR" 2>/dev/null || true
    else
      chmod 700 "$STATE_DIR" 2>/dev/null || true
    fi
  else
    chmod 700 "$STATE_DIR" 2>/dev/null || true
  fi
  local tmp pv np nv
  tmp=$(mktemp "${STATE_DIR}/.state.XXXXXX") || die "Не удалось создать временный файл state.env"
  {
    printf 'DOMAIN=%q\n' "$DOMAIN"
    printf 'EMAIL=%q\n' "$EMAIL"
    printf 'PUBLIC_IP=%q\n' "$PUBLIC_IP"
    printf 'CERT_MODE=%q\n' "$CERT_MODE"
    printf 'INSTALLED=%q\n' "$INSTALLED"
    printf 'VLESS_UUID=%q\n' "$VLESS_UUID"
    printf 'VLESS_PATH=%q\n' "$VLESS_PATH"
    printf 'GRPC_SERVICE=%q\n' "$GRPC_SERVICE"
    printf 'XHTTP_PATH=%q\n' "$XHTTP_PATH"
    printf 'WS_PATH=%q\n' "$WS_PATH"
    printf 'FINGERPRINT=%q\n' "$FINGERPRINT"
    printf 'XHTTP_MODE=%q\n' "$XHTTP_MODE"
    printf 'EXTERNAL_TLS=%q\n' "$EXTERNAL_TLS"
    printf 'PUBLIC_PORT=%q\n' "$PUBLIC_PORT"
    printf 'DECOY_TITLE=%q\n' "$DECOY_TITLE"
    printf 'DECOY_DESCRIPTION=%q\n' "$DECOY_DESCRIPTION"
    printf 'DECOY_CUSTOM=%q\n' "$DECOY_CUSTOM"
    printf 'REALITY_PRIVATE_KEY=%q\n' "$REALITY_PRIVATE_KEY"
    printf 'REALITY_PUBLIC_KEY=%q\n' "$REALITY_PUBLIC_KEY"
    printf 'REALITY_SHORT_ID=%q\n' "$REALITY_SHORT_ID"
    printf 'REALITY_SNI=%q\n' "$REALITY_SNI"
    for pv in "${PORT_VARS[@]}"; do
      printf '%s=%q\n' "$pv" "${!pv}"
    done
    for np in "${ROUTE_PROTOCOLS[@]}"; do
      nv="NODE_NAME_${np}"
      printf 'NODE_NAME_%s=%q\n' "$np" "${!nv}"
    done
  } > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$STATE_FILE"
}

route_load_route_state() {
  local had_flow=0
  if [[ -f "$ROUTE_STATE" ]]; then
    if grep -q '^UPSTREAM_FLOW=' "$ROUTE_STATE" 2>/dev/null; then had_flow=1; fi
    # shellcheck disable=SC1090
    . "$ROUTE_STATE"
  fi
  UPSTREAM_PROTOCOL="${UPSTREAM_PROTOCOL:-vision}"
  UPSTREAM_HOST="${UPSTREAM_HOST:-}"
  UPSTREAM_PORT="${UPSTREAM_PORT:-}"
  UPSTREAM_UUID="${UPSTREAM_UUID:-}"
  if [[ "$had_flow" == "0" && ! -f "$ROUTE_STATE" ]]; then
    UPSTREAM_FLOW="$(upstream_default_flow "$UPSTREAM_PROTOCOL")"
  elif [[ "$had_flow" == "0" ]]; then
    UPSTREAM_FLOW="$(upstream_default_flow "$UPSTREAM_PROTOCOL")"
  fi
  UPSTREAM_SNI="${UPSTREAM_SNI:-}"
  UPSTREAM_FP="${UPSTREAM_FP:-firefox}"
  UPSTREAM_PUBLIC_KEY="${UPSTREAM_PUBLIC_KEY:-}"
  UPSTREAM_SHORT_ID="${UPSTREAM_SHORT_ID:-}"
  UPSTREAM_PATH="${UPSTREAM_PATH:-}"
  UPSTREAM_XHTTP_MODE="${UPSTREAM_XHTTP_MODE:-auto}"
  UPSTREAM_SERVICE_NAME="${UPSTREAM_SERVICE_NAME:-}"
  UPSTREAM_HOST_HEADER="${UPSTREAM_HOST_HEADER:-}"
  UPSTREAM_SPIDER_X="${UPSTREAM_SPIDER_X:-/}"
}

save_route_state() {
  mkdir -p "$STATE_DIR" || die "Не удалось создать ${STATE_DIR}"
  local tmp
  tmp=$(mktemp "${STATE_DIR}/.route.XXXXXX") || die "Не удалось создать временный файл route.env"
  {
    printf 'UPSTREAM_PROTOCOL=%q\n' "$UPSTREAM_PROTOCOL"
    printf 'UPSTREAM_HOST=%q\n' "$UPSTREAM_HOST"
    printf 'UPSTREAM_PORT=%q\n' "$UPSTREAM_PORT"
    printf 'UPSTREAM_UUID=%q\n' "$UPSTREAM_UUID"
    printf 'UPSTREAM_FLOW=%q\n' "$UPSTREAM_FLOW"
    printf 'UPSTREAM_SNI=%q\n' "$UPSTREAM_SNI"
    printf 'UPSTREAM_FP=%q\n' "$UPSTREAM_FP"
    printf 'UPSTREAM_PUBLIC_KEY=%q\n' "$UPSTREAM_PUBLIC_KEY"
    printf 'UPSTREAM_SHORT_ID=%q\n' "$UPSTREAM_SHORT_ID"
    printf 'UPSTREAM_PATH=%q\n' "$UPSTREAM_PATH"
    printf 'UPSTREAM_XHTTP_MODE=%q\n' "$UPSTREAM_XHTTP_MODE"
    printf 'UPSTREAM_SERVICE_NAME=%q\n' "$UPSTREAM_SERVICE_NAME"
    printf 'UPSTREAM_HOST_HEADER=%q\n' "$UPSTREAM_HOST_HEADER"
    printf 'UPSTREAM_SPIDER_X=%q\n' "$UPSTREAM_SPIDER_X"
  } > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$ROUTE_STATE"
}

route_read_upstream_state() {
  local f="$1"
  local -a vals=()
  [[ -f "$f" ]] || die "Нет файла состояния основного сервера: $f"
  mapfile -t vals < <(
    unset DOMAIN PUBLIC_IP VISION_PORT REALITY_PORT XHTTP_TLS_PORT WS_PORT GRPC_PORT \
      FINGERPRINT VLESS_UUID VLESS_PATH GRPC_SERVICE XHTTP_MODE \
      REALITY_PUBLIC_KEY REALITY_SHORT_ID REALITY_SNI INSTALLED
    set +u
    # shellcheck disable=SC1090
    . "$f" >/dev/null 2>&1 || true
    printf '%s\n' \
      "${DOMAIN:-}" "${PUBLIC_IP:-}" \
      "${VISION_PORT:-}" "${REALITY_PORT:-}" "${XHTTP_TLS_PORT:-}" "${WS_PORT:-}" "${GRPC_PORT:-}" \
      "${FINGERPRINT:-}" "${VLESS_UUID:-}" "${VLESS_PATH:-}" "${GRPC_SERVICE:-}" "${XHTTP_MODE:-}" \
      "${REALITY_PUBLIC_KEY:-}" "${REALITY_SHORT_ID:-}" "${REALITY_SNI:-}" "${INSTALLED:-}"
  )
  UPS_DOMAIN="${vals[0]:-}"
  UPS_IP="${vals[1]:-}"
  UPS_PORT_VISION="${vals[2]:-}"
  UPS_PORT_REALITY="${vals[3]:-}"
  UPS_PORT_XHTTP="${vals[4]:-}"
  UPS_PORT_WS="${vals[5]:-}"
  UPS_PORT_GRPC="${vals[6]:-}"
  UPS_FP="${vals[7]:-}"
  UPS_UUID="${vals[8]:-}"
  UPS_VLESS_PATH="${vals[9]:-}"
  UPS_GRPC_SERVICE="${vals[10]:-}"
  UPS_XHTTP_MODE="${vals[11]:-}"
  UPS_REALITY_PUBLIC_KEY="${vals[12]:-}"
  UPS_REALITY_SHORT_ID="${vals[13]:-}"
  UPS_REALITY_SNI="${vals[14]:-}"
  UPS_INSTALLED="${vals[15]:-}"
}

route_find_upstream_state() {
  local f candidate
  local -a candidates=(
    /root/route-01-state.env
    /root/main-state.env
    /root/state.env
    /root/route-01/state.env
    /etc/ma-proxy-installer/state.env
    /etc/vpn-installer/state.env
    /tmp/route-01-state.env
  )
  for candidate in "${candidates[@]}"; do
    [[ -f "$candidate" ]] || continue
    [[ "$candidate" != "$STATE_FILE" && "$candidate" != "$ROUTE_STATE" ]] || continue
    case "$candidate" in "$STATE_DIR"/*) continue ;; esac
    if grep -q '^VLESS_UUID=' "$candidate" 2>/dev/null; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  while IFS= read -r f; do
    [[ "$f" == "$STATE_DIR"/* || "$f" == "$STATE_FILE" || "$f" == "$ROUTE_STATE" ]] && continue
    if grep -q '^VLESS_UUID=' "$f" 2>/dev/null && grep -q '^INSTALLED=' "$f" 2>/dev/null; then
      printf '%s' "$f"
      return 0
    fi
  done < <(find /root /etc -maxdepth 3 -type f -name 'state.env' 2>/dev/null)
  return 1
}

route_auto_select_upstream_protocol() {
  local installed=" ${UPS_INSTALLED:-} " p
  local -a preference=(vision reality ws grpc xhttp)
  for p in "${preference[@]}"; do
    if [[ "$installed" == *" ${p} "* ]]; then
      printf '%s' "$p"
      return 0
    fi
  done
  return 1
}

ensure_route_secrets() {
  [[ -n "$VLESS_UUID" ]] || VLESS_UUID=$(random_uuid)
  [[ -n "$VLESS_PATH" ]] || VLESS_PATH="/$(random_hex 8)"
  [[ -n "$GRPC_SERVICE" ]] || GRPC_SERVICE="grpc-$(random_hex 8)"
  if [[ " ${ROUTE_SELECTED[*]} " == *" reality "* ]]; then
    ensure_reality_secrets
  fi
}

# ------------------------------ разбор аргументов -----------------------------
route_usage() {
  cat <<'EOF'
ma-proxy-route-installer.sh — автономный установщик входного route-узла MA Proxy.
  Принимает VLESS+TLS/REALITY и маршрутизирует: RU -> direct, остальное -> upstream.

Опции:
  --domain <d>              Домен route-узла (нужен для TLS-протоколов и HTTPS-подписки;
                            для REALITY-only можно не указывать)
  --email <e>               Email для Let's Encrypt (необязательно)
  --protocols <list>        Входные протоколы через запятую: vision,reality,xhttp,ws,grpc
                            или all. По умолчанию: vision (если state уже есть — INSTALLED)
  --listen-port <n>         Порт входа Vision (по умолчанию 443; остальные порты
                            задаются REALITY_PORT/XHTTP_TLS_PORT/WS_PORT/GRPC_PORT)
  --reality-sni <host>      SNI/dest для REALITY (по умолчанию www.microsoft.com)
  --upstream-protocol <p>   Тип upstream: vision (без state по умолчанию), reality, xhttp, ws, grpc
  --upstream-auto           Автоматически выбрать первый установленный на основном
                            сервере upstream-протокол из state.env (порядок:
                            vision, reality, ws, grpc, xhttp)
  --upstream-host <h>       Адрес зарубежного основного сервера
  --upstream-port <n>       Порт upstream (по умолчанию: vision 8445, reality 8446,
                            xhttp 8448, ws 8451, grpc 8452)
  --upstream-uuid <uuid>    VLESS_UUID основного сервера
  --upstream-state <file>   state.env основного сервера (домен/IP, порт, UUID, fingerprint
                            и параметры выбранного upstream-протокола; явные флаги приоритетнее)
  --upstream-flow <f>       flow VLESS на основном сервере (по умолчанию xtls-rprx-vision;
                            "none" — без flow)
  --upstream-sni <h>        SNI/TLS serverName (или REALITY serverName); по умолчанию host
  --upstream-fp <fp>        fingerprint TLS к основному серверу (по умолчанию firefox)
  --upstream-public-key <k> Публичный ключ REALITY (pbk) для upstream reality
  --upstream-short-id <id>  shortId REALITY (sid) для upstream reality
  --upstream-spider-x <p>   spiderX для upstream reality (по умолчанию /)
  --upstream-path <p>       path для upstream xhttp/ws (например /abc123)
  --upstream-xhttp-mode <m> mode XHTTP (auto/packet-up/stream-up; по умолчанию auto)
  --upstream-service-name <s> serviceName для upstream grpc
  --upstream-host-header <h> Host/HTTP-заголовок для xhttp/ws (по умолчанию = SNI)
  --no-ssl                  Не устанавливать nginx/certbot и не выпускать SSL
                            в этом контейнере: использовать сертификат из
                            proxy-контейнера (--tls-cert/--tls-key или файлы
                            в /etc/ma-proxy-route-installer/tls/)
  --ssl                     Устанавливать SSL/nginx/certbot локально (по умолчанию)
  --tls-cert <file>         fullchain сертификат из proxy-контейнера (для --no-ssl)
  --tls-key <file>          privkey сертификат из proxy-контейнера (для --no-ssl)
  --external-tls            TLS завершает внешний proxy-контейнер (nginx);
                            внутренние xhttp/ws/grpc работают без TLS,
                            клиентские ссылки используют домен и --public-port
  --public-port <n>         Публичный TLS-порт внешнего nginx (по умолчанию 443)
  --apply-only              Не устанавливать/не менять TLS и Xray: только
                            переприменить маршрутизацию и клиентские файлы
  --subscription            Опубликовать локальную подписку по HTTPS (nginx)
  --subscription-only       Только опубликовать уже существующую подписку
  --subscription-port <n>   HTTPS-порт подписки (по умолчанию 443; если вход занял
                            443/tcp новой подписке назначается 8443/tcp)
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

Скрипт НЕ настраивает SSH, firewall/UFW/nftables и систему. Firewall и проброс
портов в контейнер настраиваются отдельно на хосте. Для TLS-протоколов и
HTTPS-подписки нужен домен с A-записью на этот узел и открытый TCP 80 для ACME.
EOF
}

parse_route_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --domain)            [[ $# -ge 2 ]] || die "--domain требует значение"; DOMAIN_ARG="$2"; shift 2 ;;
      --domain=*)          DOMAIN_ARG="${1#*=}"; shift ;;
      --email)             [[ $# -ge 2 ]] || die "--email требует значение"; EMAIL_ARG="$2"; shift 2 ;;
      --email=*)           EMAIL_ARG="${1#*=}"; shift ;;
      --protocols)         [[ $# -ge 2 ]] || die "--protocols требует значение"; PROTOCOLS_ARG="$2"; shift 2 ;;
      --protocols=*)       PROTOCOLS_ARG="${1#*=}"; shift ;;
      --listen-port)       [[ $# -ge 2 ]] || die "--listen-port требует значение"; LISTEN_PORT_ARG="$2"; shift 2 ;;
      --listen-port=*)     LISTEN_PORT_ARG="${1#*=}"; shift ;;
      --reality-sni)       [[ $# -ge 2 ]] || die "--reality-sni требует значение"; REALITY_SNI_ARG="$2"; shift 2 ;;
      --reality-sni=*)     REALITY_SNI_ARG="${1#*=}"; shift ;;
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
      --upstream-protocol) [[ $# -ge 2 ]] || die "--upstream-protocol требует значение"; UPSTREAM_PROTOCOL_ARG="$2"; UPSTREAM_PROTOCOL_EXPLICIT=1; shift 2 ;;
      --upstream-protocol=*) UPSTREAM_PROTOCOL_ARG="${1#*=}"; UPSTREAM_PROTOCOL_EXPLICIT=1; shift ;;
      --upstream-auto)   UPSTREAM_AUTO=1; shift ;;
      --upstream-public-key) [[ $# -ge 2 ]] || die "--upstream-public-key требует значение"; UPSTREAM_PUBLIC_KEY_ARG="$2"; shift 2 ;;
      --upstream-public-key=*) UPSTREAM_PUBLIC_KEY_ARG="${1#*=}"; shift ;;
      --upstream-short-id) [[ $# -ge 2 ]] || die "--upstream-short-id требует значение"; UPSTREAM_SHORT_ID_ARG="$2"; shift 2 ;;
      --upstream-short-id=*) UPSTREAM_SHORT_ID_ARG="${1#*=}"; shift ;;
      --upstream-spider-x) [[ $# -ge 2 ]] || die "--upstream-spider-x требует значение"; UPSTREAM_SPIDER_X_ARG="$2"; shift 2 ;;
      --upstream-spider-x=*) UPSTREAM_SPIDER_X_ARG="${1#*=}"; shift ;;
      --upstream-path)     [[ $# -ge 2 ]] || die "--upstream-path требует значение"; UPSTREAM_PATH_ARG="$2"; shift 2 ;;
      --upstream-path=*)   UPSTREAM_PATH_ARG="${1#*=}"; shift ;;
      --upstream-xhttp-mode) [[ $# -ge 2 ]] || die "--upstream-xhttp-mode требует значение"; UPSTREAM_XHTTP_MODE_ARG="$2"; shift 2 ;;
      --upstream-xhttp-mode=*) UPSTREAM_XHTTP_MODE_ARG="${1#*=}"; shift ;;
      --upstream-service-name) [[ $# -ge 2 ]] || die "--upstream-service-name требует значение"; UPSTREAM_SERVICE_NAME_ARG="$2"; shift 2 ;;
      --upstream-service-name=*) UPSTREAM_SERVICE_NAME_ARG="${1#*=}"; shift ;;
      --upstream-host-header) [[ $# -ge 2 ]] || die "--upstream-host-header требует значение"; UPSTREAM_HOST_HEADER_ARG="$2"; shift 2 ;;
      --upstream-host-header=*) UPSTREAM_HOST_HEADER_ARG="${1#*=}"; shift ;;
      --apply-only)        APPLY_ONLY=1; shift ;;
      --no-ssl|--no-tls-install) NO_SSL=1; SSL_EXPLICIT=1; shift ;;
      --ssl|--tls-install) NO_SSL=0; SSL_EXPLICIT=1; shift ;;
      --tls-cert)          [[ $# -ge 2 ]] || die "--tls-cert требует значение"; TLS_CERT_ARG="$2"; shift 2 ;;
      --tls-cert=*)        TLS_CERT_ARG="${1#*=}"; shift ;;
      --tls-key)           [[ $# -ge 2 ]] || die "--tls-key требует значение"; TLS_KEY_ARG="$2"; shift 2 ;;
      --tls-key=*)         TLS_KEY_ARG="${1#*=}"; shift ;;
      --external-tls|--behind-nginx) EXTERNAL_TLS=1; EXTERNAL_TLS_ARG=1; NO_SSL=1; SSL_EXPLICIT=1; shift ;;
      --no-external-tls)   EXTERNAL_TLS=0; EXTERNAL_TLS_ARG=0; shift ;;
      --public-port)       [[ $# -ge 2 ]] || die "--public-port требует значение"; PUBLIC_PORT="$2"; PUBLIC_PORT_ARG="$2"; shift 2 ;;
      --public-port=*)     PUBLIC_PORT="${1#*=}"; PUBLIC_PORT_ARG="${1#*=}"; shift ;;
      --subscription)      PUBLISH_SUBSCRIPTION=1; shift ;;
      --subscription-only) SUBSCRIPTION_ONLY=1; PUBLISH_SUBSCRIPTION=1; shift ;;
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
      --version)           printf 'ma-proxy-route-installer %s\n' "$ROUTE_VERSION"; exit 0 ;;
      *)                   die "Неизвестный аргумент: $1 (см. --help)" ;;
    esac
  done
}

validate_route_args() {
  local p
  local -a plist=()
  if [[ -n "$PROTOCOLS_ARG" ]]; then
    IFS=',' read -r -a plist <<< "$PROTOCOLS_ARG"
    for p in "${plist[@]}"; do
      case "$p" in
        all|vision|reality|xhttp|ws|grpc) ;;
        *) die "Неизвестный протокол: ${p} (доступны: ${ROUTE_PROTOCOLS[*]} или all)" ;;
      esac
    done
  fi
  if [[ -n "$LISTEN_PORT_ARG" ]]; then
    [[ "$LISTEN_PORT_ARG" =~ ^[0-9]{1,5}$ ]] || die "Некорректный --listen-port: $LISTEN_PORT_ARG"
    (( 10#$LISTEN_PORT_ARG >= 1 && 10#$LISTEN_PORT_ARG <= 65535 )) || die "Порт --listen-port вне диапазона 1..65535"
    LISTEN_PORT_ARG=$((10#$LISTEN_PORT_ARG))
    PORT_ENV_OVERRIDES[VISION_PORT]="$LISTEN_PORT_ARG"
  fi
  if [[ -n "$UPSTREAM_PORT_ARG" ]]; then
    [[ "$UPSTREAM_PORT_ARG" =~ ^[0-9]{1,5}$ ]] || die "Некорректный --upstream-port: $UPSTREAM_PORT_ARG"
    (( 10#$UPSTREAM_PORT_ARG >= 1 && 10#$UPSTREAM_PORT_ARG <= 65535 )) || die "Порт --upstream-port вне диапазона 1..65535"
    UPSTREAM_PORT_ARG=$((10#$UPSTREAM_PORT_ARG))
  fi
  [[ "$PUBLIC_PORT" =~ ^[0-9]{1,5}$ ]] || die "Некорректный --public-port: $PUBLIC_PORT"
  (( 10#$PUBLIC_PORT >= 1 && 10#$PUBLIC_PORT <= 65535 )) || die "Порт --public-port вне диапазона 1..65535"
  PUBLIC_PORT=$((10#$PUBLIC_PORT))
}

select_route_protocols() {
  local p item
  local -a req=()
  local -a base=()
  local -a wanted=()
  if [[ -n "${INSTALLED:-}" && "$APPLY_ONLY" == "1" ]]; then
    # shellcheck disable=SC2206
    base=($INSTALLED)
  elif [[ -n "${INSTALLED:-}" ]]; then
    # shellcheck disable=SC2206
    base=($INSTALLED)
  fi
  if [[ "$EXTERNAL_TLS" == "1" ]]; then
    local -a external_base=()
    for p in "${base[@]}"; do
      if [[ " ${ROUTE_EXTERNAL_PROTOCOLS[*]} " == *" ${p} "* ]]; then external_base+=("$p"); fi
    done
    base=("${external_base[@]}")
  fi
  if [[ -n "$PROTOCOLS_ARG" ]]; then
    if [[ "$PROTOCOLS_ARG" == "all" ]]; then
      if [[ "$EXTERNAL_TLS" == "1" ]]; then wanted=("${ROUTE_EXTERNAL_PROTOCOLS[@]}"); else wanted=("${ROUTE_PROTOCOLS[@]}"); fi
    else
      IFS=',' read -r -a req <<< "$PROTOCOLS_ARG"
      for item in "${req[@]}"; do
        [[ -n "$item" ]] || continue
        for p in "${ROUTE_PROTOCOLS[@]}"; do
          if [[ "$p" == "$item" ]]; then
            if [[ " ${wanted[*]} " != *" ${p} "* ]]; then wanted+=("$p"); fi
            break
          fi
        done
      done
    fi
    ROUTE_SELECTED=()
    for p in "${base[@]}" "${wanted[@]}"; do
      if [[ -n "$p" && " ${ROUTE_PROTOCOLS[*]} " == *" ${p} "* && " ${ROUTE_SELECTED[*]} " != *" ${p} "* ]]; then
        ROUTE_SELECTED+=("$p")
      fi
    done
  elif (( ${#base[@]} > 0 )); then
    ROUTE_SELECTED=("${base[@]}")
  else
    if [[ "$EXTERNAL_TLS" == "1" ]]; then
      ROUTE_SELECTED=("${ROUTE_EXTERNAL_PROTOCOLS[@]}")
    else
      ROUTE_SELECTED=(vision)
    fi
  fi
  (( ${#ROUTE_SELECTED[@]} > 0 )) || die "Не выбран ни один входной протокол"
  for p in "${ROUTE_SELECTED[@]}"; do
    [[ " ${ROUTE_PROTOCOLS[*]} " == *" ${p} "* ]] || die "Неподдерживаемый протокол в state/config: ${p}"
    if [[ "$EXTERNAL_TLS" == "1" && " ${ROUTE_EXTERNAL_PROTOCOLS[*]} " != *" ${p} "* ]]; then
      die "--external-tls поддерживает только входные xhttp, ws и grpc. Для ${p} нужен TLS-сертификат в Xray (используйте --no-ssl с сертификатом или локальную установку SSL)."
    fi
  done
}

validate_domain_name() {
  local d="$1"
  [[ "$d" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]] || return 1
}

resolve_route_domain() {
  local skip_dns="${1:-0}"
  if [[ -n "$DOMAIN_ARG" ]]; then DOMAIN="$DOMAIN_ARG"; fi
  DOMAIN="${DOMAIN// /}"
  if [[ -n "$EMAIL_ARG" ]]; then EMAIL="$EMAIL_ARG"; fi
  if [[ -n "$DOMAIN" ]]; then
    validate_domain_name "$DOMAIN" || die "Некорректный домен: ${DOMAIN}"
    if [[ -n "$EMAIL" && "$EMAIL" != *@* ]]; then die "Некорректный email: ${EMAIL}"; fi
    if [[ "$DRY_RUN" != "1" && "$SKIP_DNS_CHECK" != "1" && "$APPLY_ONLY" != "1" && "$skip_dns" != "1" ]]; then
      if ! check_dns "$DOMAIN"; then
        die "DNS: ${DOMAIN} не указывает на ${PUBLIC_IP}. Исправьте A-запись или добавьте --skip-dns-check."
      fi
    fi
  else
    EMAIL=""
  fi
}

route_derive_client_paths() {
  local pv has_x=0 has_w=0
  if [[ "$EXTERNAL_TLS" == "1" ]]; then
    for pv in "${ROUTE_SELECTED[@]}"; do
      case "$pv" in
        xhttp) has_x=1 ;;
        ws) has_w=1 ;;
      esac
    done
    XHTTP_PATH="$VLESS_PATH"
    WS_PATH="$VLESS_PATH"
    if [[ "$has_x" == "1" && "$has_w" == "1" ]]; then
      WS_PATH="${XHTTP_PATH%/}/ws"
    fi
  else
    XHTTP_PATH="$VLESS_PATH"
    WS_PATH="$VLESS_PATH"
  fi
}

route_load_config() {
  local had_route_state=0
  if [[ -f "$ROUTE_STATE" ]]; then had_route_state=1; fi
  load_state
  route_load_route_state
  if [[ -n "$EXTERNAL_TLS_ARG" ]]; then EXTERNAL_TLS="$EXTERNAL_TLS_ARG"; fi
  if [[ -n "$PUBLIC_PORT_ARG" ]]; then PUBLIC_PORT="$PUBLIC_PORT_ARG"; fi
  if [[ "$EXTERNAL_TLS" == "1" ]]; then NO_SSL=1; fi

  local interactive=0
  if [[ -t 0 && -t 1 && "${ASSUME_YES:-0}" != "1" && "${APPLY_ONLY:-0}" != "1" ]]; then
    interactive=1
  fi
  local detected_upstream_state=""
  detected_upstream_state=$(route_find_upstream_state || true)
  if [[ -z "$UPSTREAM_STATE_ARG" && "$interactive" != "1" && -n "$detected_upstream_state" ]]; then
    UPSTREAM_STATE_ARG="$detected_upstream_state"
    info "Найден state.env основного сервера: ${UPSTREAM_STATE_ARG}"
  fi
  if [[ "$interactive" == "1" ]]; then
    if [[ -z "$UPSTREAM_STATE_ARG" ]]; then
      route_ask "Путь к state.env основного сервера (Enter — ввести параметры вручную)" "${detected_upstream_state}" UPSTREAM_STATE_ARG
    fi
  fi
  if [[ -n "$UPSTREAM_STATE_ARG" ]]; then
    route_read_upstream_state "$UPSTREAM_STATE_ARG"
  fi
  local auto_upstream=0
  if [[ "$UPSTREAM_AUTO" == "1" ]]; then
    auto_upstream=1
  elif [[ "$UPSTREAM_PROTOCOL_EXPLICIT" != "1" && "$had_route_state" != "1" ]]; then
    auto_upstream=1
  fi
  if [[ "$auto_upstream" == "1" && "$UPSTREAM_PROTOCOL_EXPLICIT" != "1" && -n "$UPSTREAM_STATE_ARG" ]]; then
    local auto_proto=""
    auto_proto=$(route_auto_select_upstream_protocol || true)
    if [[ -n "$auto_proto" ]]; then
      if [[ "$UPSTREAM_PROTOCOL" != "$auto_proto" ]]; then
        info "Upstream протокол автоматически выбран из state.env: ${auto_proto} (установлены: ${UPS_INSTALLED:-—})"
      fi
      UPSTREAM_PROTOCOL="$auto_proto"
    fi
  fi
  if [[ "$interactive" == "1" && -z "$UPSTREAM_PROTOCOL_ARG" ]]; then
    route_ask "Протокол upstream (vision, reality, xhttp, ws, grpc)" "$UPSTREAM_PROTOCOL" UPSTREAM_PROTOCOL_ARG
  fi

  local saved_proto="$UPSTREAM_PROTOCOL"
  local reset_flow=0 flow_explicit=0 ups_port="" ups_sni=""
  if [[ -n "$DOMAIN_ARG" ]]; then DOMAIN="$DOMAIN_ARG"; fi
  if [[ -n "$EMAIL_ARG" ]]; then EMAIL="$EMAIL_ARG"; fi
  if [[ -n "$REALITY_SNI_ARG" ]]; then REALITY_SNI="$REALITY_SNI_ARG"; fi

  if [[ -n "$UPSTREAM_PROTOCOL_ARG" ]]; then UPSTREAM_PROTOCOL="$UPSTREAM_PROTOCOL_ARG"; fi
  case "$UPSTREAM_PROTOCOL" in
    vision|reality|xhttp|ws|grpc) ;;
    *) die "Неизвестный --upstream-protocol: ${UPSTREAM_PROTOCOL} (доступны: vision reality xhttp ws grpc)" ;;
  esac
  # При смене типа upstream сбрасываем сохранённые protocol-specific поля,
  # которых нет в явных аргументах текущего запуска.
  if [[ "$UPSTREAM_PROTOCOL" != "$saved_proto" ]]; then
    reset_flow=1
    [[ -z "$UPSTREAM_PORT_ARG" ]] && UPSTREAM_PORT=""
    [[ -z "$UPSTREAM_SNI_ARG" ]] && UPSTREAM_SNI=""
    [[ -z "$UPSTREAM_FLOW_ARG" ]] && UPSTREAM_FLOW=""
    [[ -z "$UPSTREAM_PUBLIC_KEY_ARG" ]] && UPSTREAM_PUBLIC_KEY=""
    [[ -z "$UPSTREAM_SHORT_ID_ARG" ]] && UPSTREAM_SHORT_ID=""
    [[ -z "$UPSTREAM_PATH_ARG" ]] && UPSTREAM_PATH=""
    [[ -z "$UPSTREAM_XHTTP_MODE_ARG" ]] && UPSTREAM_XHTTP_MODE=""
    [[ -z "$UPSTREAM_SERVICE_NAME_ARG" ]] && UPSTREAM_SERVICE_NAME=""
    [[ -z "$UPSTREAM_HOST_HEADER_ARG" ]] && UPSTREAM_HOST_HEADER=""
  fi

  if [[ -n "$UPSTREAM_HOST_ARG" ]]; then UPSTREAM_HOST="$UPSTREAM_HOST_ARG"; fi
  if [[ -n "$UPSTREAM_PORT_ARG" ]]; then UPSTREAM_PORT="$UPSTREAM_PORT_ARG"; fi
  if [[ -n "$UPSTREAM_UUID_ARG" ]]; then UPSTREAM_UUID="$UPSTREAM_UUID_ARG"; fi
  if [[ -n "$UPSTREAM_FLOW_ARG" ]]; then
    flow_explicit=1
    if [[ "$UPSTREAM_FLOW_ARG" == "none" ]]; then UPSTREAM_FLOW=""; else UPSTREAM_FLOW="$UPSTREAM_FLOW_ARG"; fi
  fi
  if [[ -n "$UPSTREAM_SNI_ARG" ]]; then UPSTREAM_SNI="$UPSTREAM_SNI_ARG"; fi
  if [[ -n "$UPSTREAM_FP_ARG" ]]; then UPSTREAM_FP="$UPSTREAM_FP_ARG"; fi
  if [[ -n "$UPSTREAM_PUBLIC_KEY_ARG" ]]; then UPSTREAM_PUBLIC_KEY="$UPSTREAM_PUBLIC_KEY_ARG"; fi
  if [[ -n "$UPSTREAM_SHORT_ID_ARG" ]]; then UPSTREAM_SHORT_ID="$UPSTREAM_SHORT_ID_ARG"; fi
  if [[ -n "$UPSTREAM_PATH_ARG" ]]; then UPSTREAM_PATH="$UPSTREAM_PATH_ARG"; fi
  if [[ -n "$UPSTREAM_XHTTP_MODE_ARG" ]]; then UPSTREAM_XHTTP_MODE="$UPSTREAM_XHTTP_MODE_ARG"; fi
  if [[ -n "$UPSTREAM_SERVICE_NAME_ARG" ]]; then UPSTREAM_SERVICE_NAME="$UPSTREAM_SERVICE_NAME_ARG"; fi
  if [[ -n "$UPSTREAM_HOST_HEADER_ARG" ]]; then UPSTREAM_HOST_HEADER="$UPSTREAM_HOST_HEADER_ARG"; fi
  if [[ -n "$UPSTREAM_SPIDER_X_ARG" ]]; then UPSTREAM_SPIDER_X="$UPSTREAM_SPIDER_X_ARG"; fi

  if [[ -n "$UPSTREAM_STATE_ARG" ]]; then
    route_read_upstream_state "$UPSTREAM_STATE_ARG"
    case "$UPSTREAM_PROTOCOL" in
      vision)  ups_port="$UPS_PORT_VISION";  ups_sni="$UPS_DOMAIN" ;;
      reality) ups_port="$UPS_PORT_REALITY"; ups_sni="$UPS_REALITY_SNI" ;;
      xhttp)   ups_port="$UPS_PORT_XHTTP";   ups_sni="$UPS_DOMAIN" ;;
      ws)      ups_port="$UPS_PORT_WS";      ups_sni="$UPS_DOMAIN" ;;
      grpc)    ups_port="$UPS_PORT_GRPC";    ups_sni="$UPS_DOMAIN" ;;
    esac
    if [[ -z "$UPSTREAM_HOST_ARG" ]]; then
      if [[ -n "$UPS_DOMAIN" ]]; then UPSTREAM_HOST="$UPS_DOMAIN"; elif [[ -n "$UPS_IP" ]]; then UPSTREAM_HOST="$UPS_IP"; fi
    fi
    if [[ -z "$UPSTREAM_PORT_ARG" && -n "$ups_port" ]]; then UPSTREAM_PORT="$ups_port"; fi
    if [[ -z "$UPSTREAM_UUID_ARG" && -n "$UPS_UUID" ]]; then UPSTREAM_UUID="$UPS_UUID"; fi
    if [[ -z "$UPSTREAM_FP_ARG" && -n "$UPS_FP" ]]; then UPSTREAM_FP="$UPS_FP"; fi
    if [[ -z "$UPSTREAM_SNI_ARG" ]]; then UPSTREAM_SNI="$ups_sni"; fi
    if [[ -z "$UPSTREAM_PUBLIC_KEY_ARG" && -n "$UPS_REALITY_PUBLIC_KEY" ]]; then UPSTREAM_PUBLIC_KEY="$UPS_REALITY_PUBLIC_KEY"; fi
    if [[ -z "$UPSTREAM_SHORT_ID_ARG" && -n "$UPS_REALITY_SHORT_ID" ]]; then UPSTREAM_SHORT_ID="$UPS_REALITY_SHORT_ID"; fi
    if [[ -z "$UPSTREAM_PATH_ARG" && -n "$UPS_VLESS_PATH" ]]; then UPSTREAM_PATH="$UPS_VLESS_PATH"; fi
    if [[ -z "$UPSTREAM_XHTTP_MODE_ARG" && -n "$UPS_XHTTP_MODE" ]]; then UPSTREAM_XHTTP_MODE="$UPS_XHTTP_MODE"; fi
    if [[ -z "$UPSTREAM_SERVICE_NAME_ARG" && -n "$UPS_GRPC_SERVICE" ]]; then UPSTREAM_SERVICE_NAME="$UPS_GRPC_SERVICE"; fi
  fi

  if [[ "$interactive" == "1" ]]; then
    local default_protocols="${INSTALLED:-vision}"
    if [[ "$EXTERNAL_TLS" == "1" ]]; then
      local _filtered=() _p
      if [[ -n "$INSTALLED" ]]; then
        for _p in $INSTALLED; do
          if [[ " ${ROUTE_EXTERNAL_PROTOCOLS[*]} " == *" ${_p} "* ]]; then _filtered+=("$_p"); fi
        done
      fi
      if (( ${#_filtered[@]} > 0 )); then
        default_protocols="${_filtered[*]}"
      else
        default_protocols="${ROUTE_EXTERNAL_PROTOCOLS[*]}"
      fi
    fi
    default_protocols="${default_protocols// /,}"
    if [[ -z "$PROTOCOLS_ARG" ]]; then
      route_ask "Входные протоколы (vision,reality,xhttp,ws,grpc или all)" "$default_protocols" PROTOCOLS_ARG
    fi
    if [[ -z "$DOMAIN" && -z "$DOMAIN_ARG" ]]; then
      route_ask "Домен route-узла (Enter — без домена, только для REALITY)" "" DOMAIN
    fi
    if [[ -n "$DOMAIN" && -z "$EMAIL" ]]; then
      route_ask "Email для Let's Encrypt (необязательно)" "" EMAIL
    fi
    if [[ -z "$UPSTREAM_HOST" ]]; then
      route_ask_required "Upstream host — домен/IP основного сервера" "" UPSTREAM_HOST
    fi
    if [[ -z "$UPSTREAM_PORT" ]]; then
      route_ask "Upstream порт" "$(upstream_default_port "$UPSTREAM_PROTOCOL")" UPSTREAM_PORT
    fi
    if [[ -z "$UPSTREAM_UUID" ]]; then
      route_ask_required "VLESS_UUID основного сервера (найти на основном (зарубежном) сервере: sudo find /etc -maxdepth 3 -name state.env -exec grep -H '^VLESS_UUID=' {} +)" "" UPSTREAM_UUID
    fi
    if [[ -z "$UPSTREAM_SNI" ]]; then
      if [[ "$UPSTREAM_PROTOCOL" == "reality" ]]; then
        route_ask "REALITY SNI (serverName)" "www.microsoft.com" UPSTREAM_SNI
      else
        route_ask "SNI/TLS serverName" "$UPSTREAM_HOST" UPSTREAM_SNI
      fi
    fi
    case "$UPSTREAM_PROTOCOL" in
      reality)
        [[ -n "$UPSTREAM_PUBLIC_KEY" ]] || route_ask_required "REALITY public key (pbk)" "" UPSTREAM_PUBLIC_KEY
        [[ -n "$UPSTREAM_SHORT_ID" ]] || route_ask_required "REALITY shortId (sid)" "" UPSTREAM_SHORT_ID
        ;;
      xhttp)
        [[ -n "$UPSTREAM_PATH" ]] || route_ask_required "XHTTP path (например /abc123)" "/" UPSTREAM_PATH
        [[ -n "$UPSTREAM_XHTTP_MODE" ]] || route_ask "XHTTP mode (auto/packet-up/stream-up)" "auto" UPSTREAM_XHTTP_MODE
        ;;
      ws)
        [[ -n "$UPSTREAM_PATH" ]] || route_ask_required "WebSocket path (например /abc123)" "/" UPSTREAM_PATH
        ;;
      grpc)
        [[ -n "$UPSTREAM_SERVICE_NAME" ]] || route_ask_required "gRPC serviceName" "" UPSTREAM_SERVICE_NAME
        ;;
    esac
  fi

  select_route_protocols
  if [[ "$EXTERNAL_TLS" == "1" ]]; then
    local has_xhttp_path=0 has_ws_path=0
    for tp in "${ROUTE_SELECTED[@]}"; do
      case "$tp" in
        xhttp) has_xhttp_path=1 ;;
        ws) has_ws_path=1 ;;
      esac
    done
    if [[ -z "$XHTTP_PATH" ]]; then XHTTP_PATH="$VLESS_PATH"; fi
    if [[ -z "$WS_PATH" ]]; then
      if [[ "$has_xhttp_path" == "1" && "$has_ws_path" == "1" ]]; then
        WS_PATH="${VLESS_PATH%/}/ws"
      else
        WS_PATH="$VLESS_PATH"
      fi
    fi
    if [[ "$has_xhttp_path" == "1" && "$has_ws_path" == "1" && "$WS_PATH" == "$XHTTP_PATH" ]]; then
      WS_PATH="${XHTTP_PATH%/}/ws"
    fi
  else
    XHTTP_PATH="$VLESS_PATH"
    WS_PATH="$VLESS_PATH"
  fi
  resolve_route_domain 1
  route_normalize_validate_ports

  local need_tls_check=0 tp ssl_choice
  for tp in "${ROUTE_SELECTED[@]}"; do
    if [[ " ${ROUTE_TLS_PROTOCOLS[*]} " == *" ${tp} "* ]]; then need_tls_check=1; fi
  done
  if [[ "$PUBLISH_SUBSCRIPTION" == "1" || -f "$SUB_STATE" ]]; then need_tls_check=1; fi
  if [[ "$EXTERNAL_TLS" != "1" && "$interactive" == "1" && "$SSL_EXPLICIT" != "1" && "$need_tls_check" == "1" ]]; then
    route_ask_yes_no "Устанавливать SSL (nginx/certbot) в этом контейнере? (n — SSL уже на прокси-контейнере)" "y" ssl_choice
    if [[ "$ssl_choice" == "n" ]]; then
      NO_SSL=1
      local all_external=1 ext_choice="n"
      for tp in "${ROUTE_SELECTED[@]}"; do
        case "$tp" in
          xhttp|ws|grpc) ;;
          *) all_external=0 ;;
        esac
      done
      if [[ "$all_external" == "1" ]]; then
        route_ask_yes_no "TLS завершается на внешнем proxy-контейнере. Включить внутренние xhttp/ws/grpc без TLS?" "y" ext_choice
        if [[ "$ext_choice" == "y" ]]; then EXTERNAL_TLS=1; fi
      else
        route_ask_yes_no "Внешний TLS без сертификата в Xray поддерживает только xhttp/ws/grpc. Переключить входные протоколы на них?" "y" ext_choice
        if [[ "$ext_choice" == "y" ]]; then
          ROUTE_SELECTED=(xhttp ws grpc)
          EXTERNAL_TLS=1
        else
          warn "Для ${ROUTE_SELECTED[*]} нужен сертификат в route-контейнере."
        fi
      fi
    fi
  fi
  if [[ "$NO_SSL" == "1" && "$EXTERNAL_TLS" != "1" && "$need_tls_check" == "1" && "$interactive" == "1" ]]; then
    if [[ -z "$TLS_CERT_ARG" ]]; then
      route_ask "Путь к fullchain сертификата из proxy-контейнера" "${TLS_DIR}/fullchain.pem" TLS_CERT_ARG
    fi
    if [[ -z "$TLS_KEY_ARG" ]]; then
      route_ask "Путь к privkey сертификата из proxy-контейнера" "${TLS_DIR}/privkey.pem" TLS_KEY_ARG
    fi
  fi
  if [[ "$EXTERNAL_TLS" == "1" ]]; then
    has_xhttp_path=0
    has_ws_path=0
    for tp in "${ROUTE_SELECTED[@]}"; do
      case "$tp" in
        xhttp) has_xhttp_path=1 ;;
        ws) has_ws_path=1 ;;
      esac
    done
    if [[ -z "$XHTTP_PATH" ]]; then XHTTP_PATH="$VLESS_PATH"; fi
    if [[ -z "$WS_PATH" ]]; then WS_PATH="$VLESS_PATH"; fi
    if [[ "$has_xhttp_path" == "1" && "$has_ws_path" == "1" && "$WS_PATH" == "$XHTTP_PATH" ]]; then
      WS_PATH="${XHTTP_PATH%/}/ws"
    fi
  fi
  route_normalize_validate_ports

  local need_tls=0
  if [[ -n "$DOMAIN" ]]; then
    for p in "${ROUTE_SELECTED[@]}"; do
      if [[ " ${ROUTE_TLS_PROTOCOLS[*]} " == *" ${p} "* ]]; then need_tls=1; fi
    done
    if [[ "$PUBLISH_SUBSCRIPTION" == "1" || -f "$SUB_STATE" ]]; then need_tls=1; fi
  elif [[ "$PUBLISH_SUBSCRIPTION" == "1" || -f "$SUB_STATE" ]]; then
    die "Для HTTPS-подписки нужен домен (--domain)"
  fi
  if [[ "$need_tls" == "1" && -z "$DOMAIN" ]]; then
    die "Для выбранных TLS-протоколов (${ROUTE_TLS_PROTOCOLS[*]}) нужен домен (--domain)"
  fi

  if [[ -z "$UPSTREAM_HOST" ]]; then
    die "Укажите --upstream-host или --upstream-state основного сервера"
  fi
  [[ -n "$UPSTREAM_PORT" ]] || UPSTREAM_PORT="$(upstream_default_port "$UPSTREAM_PROTOCOL")"
  [[ "$UPSTREAM_PORT" =~ ^[0-9]{1,5}$ ]] || die "Некорректный --upstream-port: $UPSTREAM_PORT"
  (( 10#$UPSTREAM_PORT >= 1 && 10#$UPSTREAM_PORT <= 65535 )) || die "Порт --upstream-port вне диапазона 1..65535"
  UPSTREAM_PORT=$((10#$UPSTREAM_PORT))
  if [[ -z "$UPSTREAM_SNI" ]]; then
    if [[ "$UPSTREAM_PROTOCOL" == "reality" ]]; then UPSTREAM_SNI="www.microsoft.com"; else UPSTREAM_SNI="$UPSTREAM_HOST"; fi
  fi
  if [[ "$UPSTREAM_SNI" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    :
  else
    validate_domain_name "$UPSTREAM_SNI" || die "Некорректный --upstream-sni: ${UPSTREAM_SNI}"
  fi
  [[ -n "$UPSTREAM_FP" ]] || UPSTREAM_FP="firefox"
  [[ -n "$UPSTREAM_UUID" ]] || die "Нужен --upstream-uuid (VLESS_UUID основного сервера) или --upstream-state <state.env>. Найти UUID на основном (зарубежном) сервере: sudo find /etc -maxdepth 3 -name state.env -exec grep -H '^VLESS_UUID=' {} +"
  [[ "$UPSTREAM_UUID" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] \
    || die "VLESS_UUID основного сервера выглядит некорректно: $UPSTREAM_UUID"

  if [[ "$reset_flow" == "1" && "$flow_explicit" == "0" ]]; then
    UPSTREAM_FLOW="$(upstream_default_flow "$UPSTREAM_PROTOCOL")"
  fi
  case "$UPSTREAM_PROTOCOL" in
    vision)
      ;;
    reality)
      [[ -n "$UPSTREAM_FLOW" ]] || UPSTREAM_FLOW="xtls-rprx-vision"
      [[ -n "$UPSTREAM_PUBLIC_KEY" ]] || die "Для upstream reality нужен --upstream-public-key (pbk) или --upstream-state"
      [[ -n "$UPSTREAM_SHORT_ID" ]] || die "Для upstream reality нужен --upstream-short-id (sid) или --upstream-state"
      ;;
    xhttp)
      UPSTREAM_FLOW=""
      [[ -n "$UPSTREAM_PATH" ]] || die "Для upstream xhttp нужен --upstream-path (path из конфига основного сервера) или --upstream-state"
      [[ -n "$UPSTREAM_XHTTP_MODE" ]] || UPSTREAM_XHTTP_MODE="auto"
      ;;
    ws)
      UPSTREAM_FLOW=""
      [[ -n "$UPSTREAM_PATH" ]] || die "Для upstream ws нужен --upstream-path (path из конфига основного сервера) или --upstream-state"
      ;;
    grpc)
      UPSTREAM_FLOW=""
      [[ -n "$UPSTREAM_SERVICE_NAME" ]] || die "Для upstream grpc нужен --upstream-service-name (serviceName из конфига основного сервера) или --upstream-state"
      ;;
  esac
  [[ -n "$UPSTREAM_SPIDER_X" ]] || UPSTREAM_SPIDER_X="/"
  [[ -n "$UPSTREAM_HOST_HEADER" ]] || UPSTREAM_HOST_HEADER="$UPSTREAM_SNI"

  if [[ " ${ROUTE_SELECTED[*]} " == *" reality "* ]]; then
    [[ -n "$REALITY_SNI" ]] || REALITY_SNI="www.microsoft.com"
    validate_domain_name "$REALITY_SNI" || die "REALITY: некорректный --reality-sni '${REALITY_SNI}'"
  fi
  INSTALLED_NOW="${ROUTE_SELECTED[*]}"
}

route_normalize_validate_ports() {
  local pv val p port
  local -A seen=()
  for pv in "${PORT_VARS[@]}"; do
    val="${!pv}"
    [[ "$val" =~ ^[0-9]{1,5}$ ]] || die "Некорректный порт ${pv}=${val}"
    (( 10#$val >= 1 && 10#$val <= 65535 )) || die "Порт ${pv}=${val} вне диапазона 1..65535"
    printf -v "$pv" '%d' "$((10#$val))"
  done
  for p in "${ROUTE_SELECTED[@]}"; do
    port=$(route_proto_port "$p")
    if [[ -n "${seen[$port]:-}" ]]; then
      die "Конфликт TCP-порта ${port}: ${seen[$port]} и ${p}"
    fi
    seen["$port"]="$p"
  done
  if [[ -n "${seen[$NGINX_HTTP_PORT]:-}" ]]; then
    die "Порт ${NGINX_HTTP_PORT} занят одновременно nginx HTTP и протоколом ${seen[$NGINX_HTTP_PORT]}"
  fi
}

# ------------------------------ Xray inbound --------------------------------
build_xray_inbounds_json() {
  local -a items=()
  local p no_tls=0
  if [[ "$EXTERNAL_TLS" == "1" ]]; then no_tls=1; fi
  for p in "$@"; do
    case "$p" in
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
          --arg path "$XHTTP_PATH" --arg mode "$XHTTP_MODE" --arg listen "$BIND_ADDR" \
          --arg cert "${TLS_DIR}/fullchain.pem" --arg key "${TLS_DIR}/privkey.pem" \
          --argjson no_tls "$no_tls" '
          {
            "tag": "vless-tls-xhttp",
            "listen": $listen,
            "port": $port,
            "protocol": "vless",
            "settings": {"clients": [{"id": $uuid, "email": "proxy-xhttp"}], "decryption": "none"},
            "streamSettings": (
              if $no_tls == 1 then
                {"network": "xhttp", "security": "none", "xhttpSettings": {"path": $path, "mode": $mode}}
              else
                {"network": "xhttp", "security": "tls",
                 "tlsSettings": {"rejectUnknownSni": true, "alpn": ["h2", "http/1.1"],
                                 "certificates": [{"certificateFile": $cert, "keyFile": $key}]},
                 "xhttpSettings": {"path": $path, "mode": $mode}}
              end
            ),
            "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"]}
          }')")
        ;;
      ws)
        items+=("$(jq -n --arg uuid "$VLESS_UUID" --argjson port "$WS_PORT" --arg listen "$BIND_ADDR" \
          --arg path "$WS_PATH" \
          --arg cert "${TLS_DIR}/fullchain.pem" --arg key "${TLS_DIR}/privkey.pem" \
          --argjson no_tls "$no_tls" '
          {
            "tag": "vless-tls-ws",
            "listen": $listen,
            "port": $port,
            "protocol": "vless",
            "settings": {"clients": [{"id": $uuid, "email": "proxy-ws"}], "decryption": "none"},
            "streamSettings": (
              if $no_tls == 1 then
                {"network": "ws", "security": "none", "wsSettings": {"path": $path}}
              else
                {"network": "ws", "security": "tls",
                 "tlsSettings": {"rejectUnknownSni": true, "alpn": ["http/1.1"],
                                 "certificates": [{"certificateFile": $cert, "keyFile": $key}]},
                 "wsSettings": {"path": $path}}
              end
            ),
            "sniffing": {"enabled": true, "destOverride": ["http", "tls", "quic"]}
          }')")
        ;;
      grpc)
        items+=("$(jq -n --arg uuid "$VLESS_UUID" --argjson port "$GRPC_PORT" \
          --arg svc "$GRPC_SERVICE" --arg listen "$BIND_ADDR" \
          --arg cert "${TLS_DIR}/fullchain.pem" --arg key "${TLS_DIR}/privkey.pem" \
          --argjson no_tls "$no_tls" '
          {
            "tag": "vless-tls-grpc",
            "listen": $listen,
            "port": $port,
            "protocol": "vless",
            "settings": {"clients": [{"id": $uuid, "email": "proxy-grpc"}], "decryption": "none"},
            "streamSettings": (
              if $no_tls == 1 then
                {"network": "grpc", "security": "none", "grpcSettings": {"serviceName": $svc}}
              else
                {"network": "grpc", "security": "tls",
                 "tlsSettings": {"rejectUnknownSni": true, "alpn": ["h2"],
                                 "certificates": [{"certificateFile": $cert, "keyFile": $key}]},
                 "grpcSettings": {"serviceName": $svc}}
              end
            ),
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

route_write_xray_config_json() {
  # $1 = flat|legacy; $2 = JSON inbounds; $3 = файл назначения
  local fmt="$1" inbounds="$2" out="$3" flat=0
  [[ "$fmt" == "flat" ]] && flat=1
  jq -n --argjson flat "$flat" --argjson inbounds "$inbounds" \
      --arg proto "$UPSTREAM_PROTOCOL" \
      --arg host "$UPSTREAM_HOST" --argjson port "$UPSTREAM_PORT" \
      --arg uuid "$UPSTREAM_UUID" --arg flow "$UPSTREAM_FLOW" \
      --arg sni "$UPSTREAM_SNI" --arg fp "$UPSTREAM_FP" \
      --arg pbk "$UPSTREAM_PUBLIC_KEY" --arg sid "$UPSTREAM_SHORT_ID" \
      --arg spx "$UPSTREAM_SPIDER_X" --arg path "$UPSTREAM_PATH" \
      --arg mode "$UPSTREAM_XHTTP_MODE" --arg service "$UPSTREAM_SERVICE_NAME" \
      --arg hh "$UPSTREAM_HOST_HEADER" '
    {
      log: {loglevel: "warning"},
      inbounds: $inbounds,
      outbounds: [
        {tag: "direct", protocol: "freedom", settings: {domainStrategy: "UseIPv4"}},
        {
          tag: "to-upstream",
          protocol: "vless",
          settings: (
            if $flat == 1 then
              ({address: $host, port: $port, id: $uuid, encryption: "none"} + (if $flow != "" then {flow: $flow} else {} end))
            else
              {vnext: [{address: $host, port: $port, users: [({id: $uuid, encryption: "none"} + (if $flow != "" then {flow: $flow} else {} end))]}]}
            end
          ),
          streamSettings: (
            if $proto == "reality" then
              {
                network: "tcp",
                security: "reality",
                realitySettings: {
                  serverName: $sni,
                  fingerprint: $fp,
                  publicKey: $pbk,
                  shortId: $sid,
                  spiderX: $spx
                }
              }
            elif $proto == "xhttp" then
              {
                network: "xhttp",
                security: "tls",
                tlsSettings: {serverName: $sni, fingerprint: $fp},
                xhttpSettings: {
                  host: $hh,
                  path: $path,
                  mode: $mode,
                  extra: {
                    xPaddingBytes: "100-1000",
                    xmux: {
                      maxConnections: "2-3",
                      cMaxReuseTimes: 0,
                      hMaxRequestTimes: "600-900",
                      hMaxReusableSecs: "1800-3000",
                      hKeepAlivePeriod: 0
                    }
                  }
                }
              }
            elif $proto == "ws" then
              {
                network: "ws",
                security: "tls",
                tlsSettings: {serverName: $sni, fingerprint: $fp},
                wsSettings: {path: $path, host: $hh}
              }
            elif $proto == "grpc" then
              {
                network: "grpc",
                security: "tls",
                tlsSettings: {serverName: $sni, fingerprint: $fp},
                grpcSettings: {serviceName: $service}
              }
            else
              {
                network: "tcp",
                security: "tls",
                tlsSettings: {serverName: $sni, fingerprint: $fp}
              }
            end
          )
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
    }' > "$out"
}

route_apply_xray_config() {
  command -v jq >/dev/null 2>&1 || die "jq не установлен"
  local inbounds tmp log backup
  inbounds=$(build_xray_inbounds_json "${ROUTE_SELECTED[@]}") || die "Не удалось собрать inbound Xray"
  [[ -n "$inbounds" && "$inbounds" != "[]" ]] || die "Не удалось собрать inbound Xray (пустой конфиг)"

  tmp=$(mktemp /tmp/ma-proxy-route-xray.XXXXXX.json) || die "Не удалось создать временный конфиг Xray"
  log=$(mktemp /tmp/ma-proxy-route-xray-test.XXXXXX.log) || { rm -f "$tmp"; die "Не удалось создать лог проверки Xray"; }

  if ! route_write_xray_config_json flat "$inbounds" "$tmp"; then
    rm -f "$tmp" "$log"
    die "jq: не удалось собрать конфиг Xray"
  fi

  # Xray 26.12+ требует VLESS outbound в "плоском" формате settings (id/flow
  # на верхнем уровне), старые версии — settings.vnext. Пробуем современный
  # формат, при ошибке проверки откатываемся на legacy vnext.
  if command -v xray >/dev/null 2>&1; then
    if ! xray run -test -format=json -config "$tmp" >"$log" 2>&1; then
      if route_write_xray_config_json legacy "$inbounds" "$tmp" \
         && xray run -test -format=json -config "$tmp" >"$log" 2>&1; then
        warn "Xray: используется legacy VLESS outbound (settings.vnext) — установленная версия Xray его требует"
      else
        cat "$log" >&2 || true
        rm -f "$tmp" "$log"
        die "Xray: новый конфиг не прошёл проверку — ${XRAY_CONFIG} не изменён. Если в логе жалоба на geosite/geoip — обновите geodata: bash <(curl -sL https://github.com/XTLS/Xray-install/raw/main/install-release.sh) update-geodata"
      fi
    fi
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    if ! command -v xray >/dev/null 2>&1; then
      warn "Xray dry-run: бинарник xray не установлен, проверка конфигурации пропущена"
    fi
    mkdir -p "$(dirname "$XRAY_CONFIG")"
    cp "$tmp" "$XRAY_CONFIG"
    rm -f "$tmp" "$log"
    ok "Xray dry-run: конфиг ${XRAY_CONFIG} (вход ${ROUTE_SELECTED[*]}, upstream ${UPSTREAM_PROTOCOL} ${UPSTREAM_HOST}:${UPSTREAM_PORT})"
    return 0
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
  ok "Xray: вход ${ROUTE_SELECTED[*]} -> upstream ${UPSTREAM_PROTOCOL} ${UPSTREAM_HOST}:${UPSTREAM_PORT}"
}

# ------------------------------ клиентские файлы ------------------------------
write_route_client_files() {
  info "Генерация клиентских файлов..."
  mkdir -p "$CLIENT_DIR" || die "Не удалось создать ${CLIENT_DIR}"
  chmod 700 "$CLIENT_DIR"
  local keys="${CLIENT_DIR}/proxy-keys.txt"
  local readme="${CLIENT_DIR}/README.txt"
  local stem enc_xhttp_path enc_ws_path link link_host="${DOMAIN:-$PUBLIC_IP}"
  stem=$(subscription_file_stem)
  enc_xhttp_path="${XHTTP_PATH//\//%2F}"
  enc_ws_path="${WS_PATH//\//%2F}"
  local xhttp_client_port="$XHTTP_TLS_PORT" ws_client_port="$WS_PORT" grpc_client_port="$GRPC_PORT"
  if [[ "$EXTERNAL_TLS" == "1" ]]; then
    xhttp_client_port="$PUBLIC_PORT"
    ws_client_port="$PUBLIC_PORT"
    grpc_client_port="$PUBLIC_PORT"
  fi

  {
    printf 'route proxy connection keys (keep secret)\n'
    printf 'Generated: %s\n' "$(date '+%Y-%m-%d %H:%M %Z' 2>/dev/null || date)"
    printf 'Server: %s\n' "$PUBLIC_IP"
    printf 'Domain: %s\n' "${DOMAIN:-none}"
    printf 'IPv6:   %s\n' "${PUBLIC_IPV6:-не обнаружен}"
  } > "$keys"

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

  if is_installed xhttp; then
    if [[ -n "$VLESS_UUID" && -n "$DOMAIN" && -n "$XHTTP_PATH" ]]; then
      link="vless://${VLESS_UUID}@${link_host}:${xhttp_client_port}?encryption=none&security=tls&sni=${DOMAIN}&fp=${FINGERPRINT}&type=xhttp&mode=${XHTTP_MODE}&path=${enc_xhttp_path}&host=${DOMAIN}#$(proto_node_uri xhttp)"
      printf '%s\n' "$link" > "${CLIENT_DIR}/vless-xhttp-tls.txt"
      make_qr "$link" "${CLIENT_DIR}/vless-xhttp-tls-qr.png"
      cat > "${CLIENT_DIR}/xray-client-xhttp-tls.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [{"tag": "socks-in", "listen": "127.0.0.1", "port": 10813, "protocol": "socks", "settings": {"auth": "noauth", "udp": true}}],
  "outbounds": [{
    "tag": "proxy",
    "protocol": "vless",
    "settings": {"vnext": [{"address": "${link_host}", "port": ${xhttp_client_port}, "users": [{"id": "${VLESS_UUID}", "encryption": "none"}]}]},
    "streamSettings": {
      "network": "xhttp",
      "security": "tls",
      "tlsSettings": {"serverName": "${DOMAIN}", "fingerprint": "${FINGERPRINT}"},
      "xhttpSettings": {
        "host": "${DOMAIN}",
        "path": "${XHTTP_PATH}",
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
      append_key_section "VLESS + TLS + XHTTP (TCP ${xhttp_client_port})" "$link" "$keys"
    else
      warn "XHTTP установлен, но не хватает секретов/домена — пропускаю ссылку"
    fi
  fi

  if is_installed ws; then
    if [[ -n "$VLESS_UUID" && -n "$DOMAIN" && -n "$WS_PATH" ]]; then
      link="vless://${VLESS_UUID}@${link_host}:${ws_client_port}?encryption=none&security=tls&sni=${DOMAIN}&fp=${FINGERPRINT}&type=ws&path=${enc_ws_path}&host=${DOMAIN}#$(proto_node_uri ws)"
      printf '%s\n' "$link" > "${CLIENT_DIR}/vless-ws-tls.txt"
      make_qr "$link" "${CLIENT_DIR}/vless-ws-tls-qr.png"
      cat > "${CLIENT_DIR}/xray-client-ws.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [{"tag": "socks-in", "listen": "127.0.0.1", "port": 10819, "protocol": "socks", "settings": {"auth": "noauth", "udp": true}}],
  "outbounds": [{
    "tag": "proxy",
    "protocol": "vless",
    "settings": {"vnext": [{"address": "${link_host}", "port": ${ws_client_port}, "users": [{"id": "${VLESS_UUID}", "encryption": "none"}]}]},
    "streamSettings": {
      "network": "ws",
      "security": "tls",
      "tlsSettings": {"serverName": "${DOMAIN}", "fingerprint": "${FINGERPRINT}"},
      "wsSettings": {"path": "${WS_PATH}"}
    }
  }]
}
EOF
      append_key_section "VLESS + TLS + WebSocket (TCP ${ws_client_port})" "$link" "$keys"
    else
      warn "WebSocket установлен, но не хватает секретов/домена — пропускаю ссылку"
    fi
  fi

  if is_installed grpc; then
    if [[ -n "$VLESS_UUID" && -n "$DOMAIN" && -n "$GRPC_SERVICE" ]]; then
      link="vless://${VLESS_UUID}@${link_host}:${grpc_client_port}?encryption=none&security=tls&sni=${DOMAIN}&fp=${FINGERPRINT}&type=grpc&serviceName=${GRPC_SERVICE}#$(proto_node_uri grpc)"
      printf '%s\n' "$link" > "${CLIENT_DIR}/vless-grpc-tls.txt"
      make_qr "$link" "${CLIENT_DIR}/vless-grpc-tls-qr.png"
      cat > "${CLIENT_DIR}/xray-client-grpc.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [{"tag": "socks-in", "listen": "127.0.0.1", "port": 10820, "protocol": "socks", "settings": {"auth": "noauth", "udp": true}}],
  "outbounds": [{
    "tag": "proxy",
    "protocol": "vless",
    "settings": {"vnext": [{"address": "${link_host}", "port": ${grpc_client_port}, "users": [{"id": "${VLESS_UUID}", "encryption": "none"}]}]},
    "streamSettings": {
      "network": "grpc",
      "security": "tls",
      "tlsSettings": {"serverName": "${DOMAIN}", "fingerprint": "${FINGERPRINT}"},
      "grpcSettings": {"serviceName": "${GRPC_SERVICE}"}
    }
  }]
}
EOF
      append_key_section "VLESS + TLS + gRPC (TCP ${grpc_client_port})" "$link" "$keys"
    else
      warn "gRPC установлен, но не хватает секретов/домена — пропускаю ссылку"
    fi
  fi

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

  {
    printf '\n== Import ==\n'
    printf '%s\n' '- VLESS + TLS (Vision/XHTTP/WebSocket/gRPC): Karing, Happ, v2rayN, Hiddify, Clash Verge Rev.'
    printf '%s\n' '- VLESS + REALITY + Vision: Karing, Happ, v2rayN, Hiddify, Clash Verge Rev (клиент с поддержкой REALITY).'
    printf '\n== Status ==\n'
    printf 'Works: %s\n' "${INSTALLED_NOW:-none}"
    printf 'Route upstream: %s %s:%s\n' "$(upstream_proto_label "$UPSTREAM_PROTOCOL")" "$UPSTREAM_HOST" "$UPSTREAM_PORT"
  } >> "$keys"

  {
    printf 'Route proxy: клиентские данные (храните в секрете)\n\n'
    printf 'Сервер: %s\n' "$PUBLIC_IP"
    printf 'Домен: %s\n' "${DOMAIN:-не используется}"
    printf 'Установленные входные протоколы: %s\n\n' "${INSTALLED_NOW:-нет}"
    printf 'Файлы:\n'
    if is_installed vision; then printf '  vless-vision.txt — VLESS+TLS+Vision\n  xray-client-vision.json — конфиг Xray CLI (SOCKS5 127.0.0.1:10812)\n'; fi
    if is_installed reality; then printf '  vless-reality.txt — VLESS+REALITY+Vision\n  xray-client-reality.json — конфиг Xray CLI (SOCKS5 127.0.0.1:10821)\n'; fi
    if is_installed xhttp; then printf '  vless-xhttp-tls.txt — VLESS+TLS+XHTTP\n  xray-client-xhttp-tls.json — конфиг Xray CLI (SOCKS5 127.0.0.1:10813)\n'; fi
    if is_installed ws; then printf '  vless-ws-tls.txt — VLESS+TLS+WebSocket\n  xray-client-ws.json — конфиг Xray CLI (SOCKS5 127.0.0.1:10819)\n'; fi
    if is_installed grpc; then printf '  vless-grpc-tls.txt — VLESS+TLS+gRPC\n  xray-client-grpc.json — конфиг Xray CLI (SOCKS5 127.0.0.1:10820)\n'; fi
    printf '  *-qr.png — QR-коды для телефона\n'
    printf '  proxy-keys.txt — все ссылки и заметки по импорту\n'
    printf '  %s.txt — все ссылки без SSH для импорта списком (по домену)\n' "$stem"
    printf '  %s.b64 — base64-список для подписки по URL\n\n' "$stem"
    printf 'Маршрутизация: RU-домены/IP -> direct через IP этого узла; остальное -> %s:%s (upstream).\n' "$UPSTREAM_HOST" "$UPSTREAM_PORT"
  } > "$readme"

  local sub_txt="${CLIENT_DIR}/${stem}.txt"
  local sub_b64="${CLIENT_DIR}/${stem}.b64"
  grep -E '^vless://' "$keys" > "$sub_txt" 2>/dev/null || true
  if [[ -s "$sub_txt" ]]; then
    base64 -w0 "$sub_txt" > "$sub_b64"
  else
    : > "$sub_b64"
  fi
  chmod 600 "$sub_txt" "$sub_b64" 2>/dev/null || true
  cp -f "$sub_txt" "${CLIENT_DIR}/subscription.txt"
  cp -f "$sub_b64" "${CLIENT_DIR}/subscription.b64"
  chmod 600 "${CLIENT_DIR}/subscription.txt" "${CLIENT_DIR}/subscription.b64" 2>/dev/null || true
  update_published_subscription_files
  chmod 600 "${CLIENT_DIR}"/* 2>/dev/null || true
  ok "Клиентские файлы: ${CLIENT_DIR}"
}

write_route_external_tls_env() {
  [[ "$EXTERNAL_TLS" == "1" ]] || return 0
  local state_env="${STATE_DIR}/nginx-external-tls.env"
  local client_env="${CLIENT_DIR}/nginx-external-tls.env"
  {
    printf '# Generated by ma-proxy-route-installer.sh for external nginx front\n'
    printf 'EXTERNAL_TLS=%q\n' "$EXTERNAL_TLS"
    printf 'DOMAIN=%q\n' "$DOMAIN"
    printf 'PUBLIC_PORT=%q\n' "$PUBLIC_PORT"
    printf 'INSTALLED=%q\n' "${INSTALLED_NOW:-${ROUTE_SELECTED[*]}}"
    printf 'WS_PATH=%q\n' "$WS_PATH"
    printf 'WS_PORT=%q\n' "$WS_PORT"
    printf 'GRPC_SERVICE=%q\n' "$GRPC_SERVICE"
    printf 'GRPC_PORT=%q\n' "$GRPC_PORT"
    printf 'XHTTP_PATH=%q\n' "$XHTTP_PATH"
    printf 'XHTTP_TLS_PORT=%q\n' "$XHTTP_TLS_PORT"
    printf 'XHTTP_MODE=%q\n' "$XHTTP_MODE"
  } > "$state_env" || die "Не удалось записать ${state_env}"
  chmod 600 "$state_env" 2>/dev/null || true
  mkdir -p "$CLIENT_DIR" || die "Не удалось создать ${CLIENT_DIR}"
  cp -f "$state_env" "$client_env" || die "Не удалось записать ${client_env}"
  chmod 600 "$client_env" 2>/dev/null || true
  ok "Автоконфигурация внешнего nginx: ${client_env}"
}

route_print_summary() {
  local p port parts=""
  for p in "${ROUTE_SELECTED[@]}"; do
    port=$(route_proto_port "$p")
    parts+="${p}:${port} "
  done
  ok "route-узел готов"
  if [[ "$EXTERNAL_TLS" == "1" ]]; then
    printf '  Входные протоколы: %s (TLS завершается на внешнем proxy-контейнере: %s:%s)\n' "${ROUTE_SELECTED[*]}" "$DOMAIN" "$PUBLIC_PORT"
    printf '  Внутренние Xray-порты: %s\n' "${parts% }"
    printf '  Для nginx-фронта: '
    if is_installed ws; then printf -- '--ws-path %s --ws-port %s ' "$WS_PATH" "$WS_PORT"; fi
    if is_installed xhttp; then printf -- '--xhttp-path %s --xhttp-port %s --xhttp-mode %s ' "$XHTTP_PATH" "$XHTTP_TLS_PORT" "$XHTTP_MODE"; fi
    if is_installed grpc; then printf -- '--grpc-service %s --grpc-port %s ' "$GRPC_SERVICE" "$GRPC_PORT"; fi
    printf '\n'
    printf '  Автоконфигурация для nginx-фронта: %s/nginx-external-tls.env\n' "$CLIENT_DIR"
    printf '  На proxy-контейнере: ma-proxy-nginx-front.sh --route-state %s/nginx-external-tls.env\n' "$CLIENT_DIR"
  else
    printf '  Входные протоколы: %s\n' "${parts% }"
  fi
  printf '  Домен: %s\n' "${DOMAIN:-не используется}"
  printf '  Выход в интернет: %s -> %s:%s (flow: %s, SNI: %s)\n' \
    "$(upstream_proto_label "$UPSTREAM_PROTOCOL")" "$UPSTREAM_HOST" "$UPSTREAM_PORT" "${UPSTREAM_FLOW:-none}" "$UPSTREAM_SNI"
  printf '  Российские домены/IP -> direct (IP этого узла)\n'
  printf '  Клиентские файлы: %s\n' "$CLIENT_DIR"
  printf '  Ключи: %s/proxy-keys.txt\n' "$CLIENT_DIR"
  if [[ -f "${CLIENT_DIR}/subscription-url.txt" ]]; then
    printf '  URL подписки: %s/subscription-url.txt\n' "$CLIENT_DIR"
  fi
  printf '  Проверка: выберите клиент из %s и проверьте внешний IP; ya.ru должен идти через IP этого узла.\n' "$CLIENT_DIR"
}

route_publish_if_needed() {
  local p port
  if [[ "$NO_SSL" == "1" ]]; then
    if [[ "$PUBLISH_SUBSCRIPTION" == "1" || -f "$SUB_STATE" ]]; then
      warn "SSL/nginx в этом контейнере отключены (--no-ssl): HTTPS-подписка не публикуется. Обновите её на внешнем proxy-контейнере или уберите --subscription."
    fi
    return 0
  fi
  if [[ -z "${SUB_PORT_ARG:-}" && ! -f "$SUB_STATE" ]]; then
    for p in "${ROUTE_SELECTED[@]}"; do
      port=$(route_proto_port "$p")
      if [[ "$port" == "443" ]]; then
        SUB_PORT_ARG="8443"
        info "Подписка route-узла: HTTPS-порт 8443/tcp (вход занял 443/tcp; переопределяется --subscription-port)"
        break
      fi
    done
  fi
  if [[ "$PUBLISH_SUBSCRIPTION" == "1" || ( -f "$SUB_STATE" && -n "$DOMAIN" && "$NO_REPUBLISH_SUB" != "1" ) ]]; then
    publish_subscription
  fi
}

route_subscription_only() {
  [[ "$NO_SSL" != "1" ]] || die "Публикация HTTPS-подписки отключена (--no-ssl): SSL/nginx находятся на внешнем proxy-контейнере."
  if [[ "$DRY_RUN" == "1" ]]; then
    apply_route_dry_run_paths
  fi
  load_state
  if [[ -n "$DOMAIN_ARG" ]]; then DOMAIN="$DOMAIN_ARG"; fi
  [[ -n "$DOMAIN" ]] || die "Домен не задан: укажите --domain или установите route-узел с доменом."
  validate_domain_name "$DOMAIN" || die "Некорректный домен: ${DOMAIN}"
  if [[ -z "$INSTALLED" ]]; then INSTALLED="vision"; fi
  # shellcheck disable=SC2206
  ROUTE_SELECTED=($INSTALLED)
  validate_subscription_port_for_route_preflight
  publish_subscription
}

validate_subscription_port_for_route_preflight() {
  local port="${SUB_PORT_ARG:-}"
  load_subscription_state
  if [[ -n "$port" ]]; then SUB_PORT="$port"; fi
  validate_subscription_port "$SUB_PORT"
}

validate_subscription_port() {
  local port="$1" label pv port_val p
  local -A reserved=()
  if [[ ! "$port" =~ ^[0-9]{1,5}$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then
    die "Некорректный порт подписки: ${port}"
  fi
  SUB_PORT=$((10#$port))
  reserved["$NGINX_HTTP_PORT"]="nginx HTTP"
  for p in "${ROUTE_SELECTED[@]}"; do
    case "$p" in
      vision) pv="VISION_PORT" ;;
      reality) pv="REALITY_PORT" ;;
      xhttp) pv="XHTTP_TLS_PORT" ;;
      ws) pv="WS_PORT" ;;
      grpc) pv="GRPC_PORT" ;;
      *) continue ;;
    esac
    port_val="${!pv}"
    reserved["$port_val"]="${p} (${pv})"
  done
  for label in "${!reserved[@]}"; do
    if [[ "$SUB_PORT" == "$label" ]]; then
      die "Порт подписки ${SUB_PORT}/tcp уже используется: ${reserved[$label]}. Укажите --subscription-port."
    fi
  done
}

apply_route_dry_run_paths() {
  [[ "$DRY_RUN" == "1" ]] || return 0
  local root
  root=$(mktemp -d /tmp/ma-proxy-route-dryrun.XXXXXX) || die "Не удалось создать каталог для dry-run"
  DRY_RUN_DIR="$root"
  STATE_DIR="${root}/state"
  STATE_FILE="${STATE_DIR}/state.env"
  ROUTE_STATE="${STATE_DIR}/route.env"
  SUB_STATE="${STATE_DIR}/subscription.env"
  TLS_DIR="${STATE_DIR}/tls"
  CERT_HOOK="${STATE_DIR}/cert-deploy.sh"
  CLIENT_DIR="${root}/client"
  BACKUP_DIR="${root}/backups"
  DECOY_ROOT="${root}/decoy"
  ACME_ROOT="${root}/acme"
  NGINX_SITE="${root}/nginx-ma-proxy-route-decoy"
  NGINX_LINK="${root}/nginx-ma-proxy-route-decoy-enabled"
  SUB_WEBROOT="${root}/subscription"
  NGINX_SUB_SITE="${root}/nginx-ma-proxy-route-subscription"
  NGINX_SUB_LINK="${root}/nginx-ma-proxy-route-subscription-enabled"
  XRAY_CONFIG="${root}/xray/config.json"
}

route_main() {
  parse_route_args "$@"
  validate_route_args
  check_root
  check_os

  if [[ "$DRY_RUN" == "1" ]]; then
    apply_route_dry_run_paths
  fi

  if [[ "$SUBSCRIPTION_ONLY" == "1" ]]; then
    route_subscription_only
    return 0
  fi

  route_load_config
  route_derive_client_paths

  if [[ "$APPLY_ONLY" == "1" ]]; then
    [[ -f "$STATE_FILE" ]] || die "Нет ${STATE_FILE}: сначала выполните установку без --apply-only"
    local old_ip="$PUBLIC_IP" new_ip
    new_ip="$(get_public_ip || true)"
    if [[ -n "$new_ip" ]]; then PUBLIC_IP="$new_ip"; fi
    [[ -n "$PUBLIC_IP" ]] || die "Не удалось определить/загрузить внешний IPv4. Укажите --public-ip."
    detect_ipv6
    [[ -f "$XRAY_CONFIG" ]] || die "Нет ${XRAY_CONFIG}; сначала выполните установку без --apply-only"
    if [[ "$EXTERNAL_TLS" != "1" && ( " ${ROUTE_SELECTED[*]} " == *" vision "* || " ${ROUTE_SELECTED[*]} " == *" xhttp "* || " ${ROUTE_SELECTED[*]} " == *" ws "* || " ${ROUTE_SELECTED[*]} " == *" grpc "* ) ]]; then
      [[ -s "${TLS_DIR}/fullchain.pem" && -s "${TLS_DIR}/privkey.pem" ]] || die "Нет сертификата в ${TLS_DIR}; сначала выполните установку без --apply-only"
    fi
    info "Режим --apply-only: только маршрутизация Xray и клиентские файлы"
    route_apply_xray_config
    INSTALLED="${ROUTE_SELECTED[*]}"
    INSTALLED_NOW="${ROUTE_SELECTED[*]}"
    write_route_client_files
    write_route_external_tls_env
    save_state
    save_route_state
    route_publish_if_needed
    route_print_summary
    return 0
  fi

  # Новая установка / переустановка выбранных входов.
  local need_tls=0 p
  for p in "${ROUTE_SELECTED[@]}"; do
    if [[ " ${ROUTE_TLS_PROTOCOLS[*]} " == *" ${p} "* ]]; then need_tls=1; fi
  done
  if [[ "$PUBLISH_SUBSCRIPTION" == "1" || -f "$SUB_STATE" ]]; then need_tls=1; fi
  if [[ "$need_tls" == "1" && -z "$DOMAIN" ]]; then
    die "Для выбранных протоколов/подписки нужен домен (--domain)"
  fi
  install_base_packages
  local new_ip
  new_ip="$(get_public_ip || true)"
  [[ -n "$new_ip" ]] || die "Не удалось определить внешний IPv4. Укажите --public-ip."
  PUBLIC_IP="$new_ip"
  info "Внешний IP: ${PUBLIC_IP}"
  detect_ipv6
  resolve_route_domain
  if [[ "$need_tls" == "1" && -z "$DOMAIN" ]]; then
    die "Для выбранных протоколов/подписки нужен домен (--domain)"
  fi
  ensure_tls_group
  ensure_route_secrets
  route_derive_client_paths
  if [[ "$need_tls" == "1" ]]; then
    if [[ "$EXTERNAL_TLS" == "1" ]]; then
      info "TLS завершается на внешнем proxy-контейнере: ${DOMAIN}:${PUBLIC_PORT}; внутренние xhttp/ws/grpc работают без TLS"
    elif [[ "$NO_SSL" == "1" ]]; then
      info "SSL/nginx не устанавливаются (--no-ssl): используются сертификаты из proxy-контейнера"
      route_prepare_external_tls
    else
      apply_decoy_site_source
      info "Настройка TLS/nginx для ${DOMAIN}"
      setup_tls
    fi
  else
    info "TLS/nginx не требуются (выбран только REALITY)"
  fi
  install_xray_core
  # Ключи REALITY генерируем после установки Xray (xray x25519), если ещё нет.
  if [[ " ${ROUTE_SELECTED[*]} " == *" reality "* ]]; then
    ensure_reality_secrets
  fi
  route_apply_xray_config

  INSTALLED="${ROUTE_SELECTED[*]}"
  INSTALLED_NOW="${ROUTE_SELECTED[*]}"
  save_state
  write_route_client_files
  write_route_external_tls_env
  save_state
  save_route_state
  route_publish_if_needed
  route_print_summary
}

route_main "$@"
