#!/usr/bin/env bash
# =============================================================================
#  ma-proxy-nginx-front.sh — интерактивная настройка внешнего nginx-фронта
#  для домена MA Proxy, стоящего перед Incus-контейнером с Xray.
#
#  Что настраивает:
#    - L4 stream-проброс TCP-портов Xray (VLESS+TLS+Vision / REALITY /
#      XHTTP / WebSocket / gRPC / Trojan / AnyTLS / NaiveProxy / Mieru)
#      и, при желании, UDP-порта Hysteria2;
#    - HTTP/HTTPS-сайт домена: заглушку и/или HTTPS-подписку через
#      reverse proxy к nginx внутри Incus-контейнера.
#
#  Если nginx отсутствует, скрипт может установить nginx и
#  libnginx-mod-stream через apt-get (интерактивно или с --yes). Если
#  сертификата для домена ещё нет, скрипт может выпустить его через
#  Let's Encrypt (certbot) и при необходимости установить пакет certbot.
# =============================================================================

set -Eeuo pipefail
umask 022

VERSION="1.4.1"

if [[ -t 1 ]]; then
  C_RED=$'\e[31m'; C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'
  C_BLUE=$'\e[34m'; C_RESET=$'\e[0m'
else
  C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_RESET=""
fi
info() { printf '%s[*]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok()   { printf '%s[+]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
die()  { printf '%s[x]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

NGINX_CONF="${NGINX_CONF:-/etc/nginx/nginx.conf}"
STREAM_DIR="${STREAM_DIR:-/etc/nginx/stream.d}"
SITES_AVAIL="${SITES_AVAIL:-/etc/nginx/sites-available}"
SITES_ENABLED="${SITES_ENABLED:-/etc/nginx/sites-enabled}"

DOMAIN_ARG=""
MODE_ARG=""
INNER_ARG=""
PORTS_ARG=""
UDP_PORT_ARG=""
INNER_HTTP_PORT_ARG=""
INNER_SUB_PORT_ARG=""
CERT_ARG=""
KEY_ARG=""
EMAIL_ARG=""
WS_PATH_ARG=""
WS_PORT_ARG=""
GRPC_SERVICE_ARG=""
GRPC_PORT_ARG=""
XHTTP_PATH_ARG=""
XHTTP_PORT_ARG=""
XHTTP_MODE_ARG=""
ROUTE_STATE_ARG=""
NO_HTTP=0
NO_SUB=0
NO_UDP=0
INSECURE_INNER_SSL=0
DRY_RUN=0
ASSUME_YES=0

DEFAULT_TCP_PORTS="8444,8445,8446,8447,8448,8449,8450,8451,8452"
DEFAULT_UDP_PORT="9443"

usage() {
  cat <<'EOF'
ma-proxy-nginx-front.sh — интерактивная настройка внешнего nginx перед
Incus-контейнером с Xray/MA Proxy.

Опции (все необязательны; без них значения запрашиваются интерактивно):
  --mode <site|vpn>         Тип домена:
                            site — обычный HTTP/HTTPS-сайт в контейнере
                                   (внутренний backend http://IP:80);
                            vpn  — домен для VPN-протоколов (stream L4 -> Xray,
                                   опционально заглушка/подписка)
  --domain <d>              Публичный домен (например route-01.example.com)
  --inner-ip <ip>           IP или hostname внутреннего Incus-контейнера
  --ports <csv>             TCP-порты для stream-проброса
                            (по умолчанию 8444–8452; "none" — не настраивать)
  --udp-port <n|none>       UDP-порт Hysteria2 (по умолчанию 9443; none — выкл.)
  --http-port <n>           Внутренний HTTP-порт заглушки (по умолчанию 80)
  --subscription-port <n>   Внутренний HTTPS-порт подписки (по умолчанию 443)
  --no-http                 Не проксировать HTTP-заглушку
  --no-subscription         Не проксировать HTTPS-подписку
  --no-udp                  Не пробрасывать Hysteria2 UDP
  --insecure-inner-ssl      Не проверять сертификат внутреннего nginx для /s/
  --ws-path <path>          WebSocket path для внутреннего Xray (TLS завершает nginx)
  --ws-port <n>             Внутренний порт WebSocket Xray (по умолчанию 8451)
  --grpc-service <name>     gRPC serviceName для внутреннего Xray
  --grpc-port <n>           Внутренний порт gRPC Xray (по умолчанию 8452)
  --xhttp-path <path>       XHTTP path для внутреннего Xray
  --xhttp-port <n>          Внутренний порт XHTTP Xray (по умолчанию 8448)
  --xhttp-mode <mode>       XHTTP mode (auto/packet-up/stream-up; по умолчанию auto)
  --route-state <file>      Готовый env-файл от route-установщика
                            (nginx-external-tls.env или state.env): автоматически
                            взять домен, WebSocket/gRPC/XHTTP paths, сервисы и порты
  --cert <file>             fullchain сертификата (по умолчанию LE-путь)
  --key <file>              privkey сертификата
  --email <e>               Email для Let's Encrypt (если будет выпускаться сертификат)
  --dry-run                 Только показать конфиги, ничего не менять
  --yes                     Не задавать подтверждающие вопросы
  -h, --help                Эта справка
  --version                 Версия

Перед запуском:
  - если nginx отсутствует, скрипт предложит установить nginx и libnginx-mod-stream (нужен apt-get/root);
  - внешний nginx должен быть активен (скрипт запустит/перезагрузит его);
  - сертификат для домена должен существовать (для HTTP/HTTPS-части);
  - внутренний контейнер должен быть доступен по IP/hostname из внешнего;
  - порты должны быть открыты в firewall хоста/провайдера.
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --mode)              [[ $# -ge 2 ]] || die "--mode требует значение (site|vpn)"; MODE_ARG="$2"; shift 2 ;;
      --mode=*)            MODE_ARG="${1#*=}"; shift ;;
      --domain)            [[ $# -ge 2 ]] || die "--domain требует значение"; DOMAIN_ARG="$2"; shift 2 ;;
      --domain=*)          DOMAIN_ARG="${1#*=}"; shift ;;
      --inner-ip)          [[ $# -ge 2 ]] || die "--inner-ip требует значение"; INNER_ARG="$2"; shift 2 ;;
      --inner-ip=*)        INNER_ARG="${1#*=}"; shift ;;
      --ports)             [[ $# -ge 2 ]] || die "--ports требует значение"; PORTS_ARG="$2"; shift 2 ;;
      --ports=*)           PORTS_ARG="${1#*=}"; shift ;;
      --udp-port)          [[ $# -ge 2 ]] || die "--udp-port требует значение"; UDP_PORT_ARG="$2"; shift 2 ;;
      --udp-port=*)        UDP_PORT_ARG="${1#*=}"; shift ;;
      --http-port)         [[ $# -ge 2 ]] || die "--http-port требует значение"; INNER_HTTP_PORT_ARG="$2"; shift 2 ;;
      --http-port=*)       INNER_HTTP_PORT_ARG="${1#*=}"; shift ;;
      --subscription-port) [[ $# -ge 2 ]] || die "--subscription-port требует значение"; INNER_SUB_PORT_ARG="$2"; shift 2 ;;
      --subscription-port=*) INNER_SUB_PORT_ARG="${1#*=}"; shift ;;
      --cert)              [[ $# -ge 2 ]] || die "--cert требует значение"; CERT_ARG="$2"; shift 2 ;;
      --cert=*)            CERT_ARG="${1#*=}"; shift ;;
      --key)               [[ $# -ge 2 ]] || die "--key требует значение"; KEY_ARG="$2"; shift 2 ;;
      --key=*)             KEY_ARG="${1#*=}"; shift ;;
      --email)             [[ $# -ge 2 ]] || die "--email требует значение"; EMAIL_ARG="$2"; shift 2 ;;
      --email=*)           EMAIL_ARG="${1#*=}"; shift ;;
      --no-http)           NO_HTTP=1; shift ;;
      --no-subscription)   NO_SUB=1; shift ;;
      --no-udp)            NO_UDP=1; shift ;;
      --insecure-inner-ssl) INSECURE_INNER_SSL=1; shift ;;
      --ws-path)           [[ $# -ge 2 ]] || die "--ws-path требует значение"; WS_PATH_ARG="$2"; shift 2 ;;
      --ws-path=*)         WS_PATH_ARG="${1#*=}"; shift ;;
      --ws-port)           [[ $# -ge 2 ]] || die "--ws-port требует значение"; WS_PORT_ARG="$2"; shift 2 ;;
      --ws-port=*)         WS_PORT_ARG="${1#*=}"; shift ;;
      --grpc-service)      [[ $# -ge 2 ]] || die "--grpc-service требует значение"; GRPC_SERVICE_ARG="$2"; shift 2 ;;
      --grpc-service=*)    GRPC_SERVICE_ARG="${1#*=}"; shift ;;
      --grpc-port)         [[ $# -ge 2 ]] || die "--grpc-port требует значение"; GRPC_PORT_ARG="$2"; shift 2 ;;
      --grpc-port=*)       GRPC_PORT_ARG="${1#*=}"; shift ;;
      --xhttp-path)        [[ $# -ge 2 ]] || die "--xhttp-path требует значение"; XHTTP_PATH_ARG="$2"; shift 2 ;;
      --xhttp-path=*)      XHTTP_PATH_ARG="${1#*=}"; shift ;;
      --xhttp-port)        [[ $# -ge 2 ]] || die "--xhttp-port требует значение"; XHTTP_PORT_ARG="$2"; shift 2 ;;
      --xhttp-port=*)      XHTTP_PORT_ARG="${1#*=}"; shift ;;
      --xhttp-mode)        [[ $# -ge 2 ]] || die "--xhttp-mode требует значение"; XHTTP_MODE_ARG="$2"; shift 2 ;;
      --xhttp-mode=*)      XHTTP_MODE_ARG="${1#*=}"; shift ;;
      --route-state)       [[ $# -ge 2 ]] || die "--route-state требует значение"; ROUTE_STATE_ARG="$2"; shift 2 ;;
      --route-state=*)     ROUTE_STATE_ARG="${1#*=}"; shift ;;
      --dry-run)           DRY_RUN=1; shift ;;
      --yes|-y)            ASSUME_YES=1; shift ;;
      -h|--help)           usage; exit 0 ;;
      --version)           echo "ma-proxy-nginx-front $VERSION"; exit 0 ;;
      *)                   die "Неизвестный аргумент: $1 (см. --help)" ;;
    esac
  done
}

ask() {
  local prompt="$1" default="$2" var="$3" val=""
  if [[ "$ASSUME_YES" == "1" ]]; then
    val="$default"
  else
    read -r -p "${prompt}${default:+ [$default]}: " val || true
    val="${val:-$default}"
  fi
  printf -v "$var" '%s' "$val"
}

ask_yes_no() {
  local prompt="$1" default="$2" var="$3" reply=""
  if [[ "$ASSUME_YES" == "1" ]]; then
    printf -v "$var" '%s' "$default"
    return 0
  fi
  while :; do
    read -r -p "${prompt} [$([[ "$default" == "y" ]] && echo "Y/n" || echo "y/N")]: " reply || true
    reply="${reply:-$default}"
    case "${reply,,}" in
      y|yes|д|да) printf -v "$var" 'y'; return 0 ;;
      n|no|н|нет) printf -v "$var" 'n'; return 0 ;;
      *) warn "Ответьте y или n" ;;
    esac
  done
}

prompt_cert_paths() {
  local default_cert="$1" default_key="$2" cert_var="$3" key_var="$4"
  local c="${!cert_var:-}" k="${!key_var:-}"
  if [[ "$ASSUME_YES" == "1" ]]; then
    [[ -s "$c" && -s "$k" ]] || die "Не найден сертификат или ключ: ${c:-<пусто>} / ${k:-<пусто>}"
    printf -v "$cert_var" '%s' "$c"
    printf -v "$key_var" '%s' "$k"
    return 0
  fi
  while :; do
    ask "Путь к fullchain сертификата" "${c:-$default_cert}" c
    ask "Путь к privkey сертификата" "${k:-$default_key}" k
    if [[ -s "$c" && -s "$k" ]]; then break; fi
    warn "Не найден сертификат или ключ: ${c} / ${k}"
    c=""; k=""
  done
  printf -v "$cert_var" '%s' "$c"
  printf -v "$key_var" '%s' "$k"
}

valid_domain() {
  local d="$1"
  [[ "$d" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]
}

valid_port() {
  local p="$1"
  [[ "$p" =~ ^[0-9]{1,5}$ ]] && (( 10#$p >= 1 && 10#$p <= 65535 ))
}

valid_http_path() {
  [[ "$1" =~ ^/[A-Za-z0-9._~/-]*$ ]]
}

valid_grpc_service() {
  [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]
}

ensure_nginx_installed() {
  if command -v nginx >/dev/null 2>&1; then return 0; fi
  if [[ "$DRY_RUN" == "1" ]]; then
    warn "nginx не установлен (dry-run: установка не выполняется)"
    return 0
  fi
  command -v apt-get >/dev/null 2>&1 \
    || die "nginx не установлен, apt-get не найден; установите nginx и libnginx-mod-stream вручную."
  local ans="n"
  if [[ "$ASSUME_YES" == "1" ]]; then
    ans="y"
  else
    ask_yes_no "nginx не установлен. Установить nginx и libnginx-mod-stream через apt-get?" "y" ans
  fi
  [[ "$ans" == "y" ]] || die "nginx не установлен. Установите: apt-get install -y nginx libnginx-mod-stream"
  info "Установка nginx и libnginx-mod-stream..."
  DEBIAN_FRONTEND=noninteractive apt-get update -y || die "apt-get update не удался"
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends nginx libnginx-mod-stream \
    || die "Не удалось установить nginx/libnginx-mod-stream"
  command -v nginx >/dev/null 2>&1 || die "nginx не найден после установки"
  ok "nginx и libnginx-mod-stream установлены"
}

nginx_has_static_stream() {
  grep -qE -- '--with-stream([[:space:]]|$)' <<< "$(nginx -V 2>&1)"
}

nginx_stream_module_file() {
  local f
  for f in \
    /usr/lib/nginx/modules/ngx_stream_module.so \
    /usr/lib64/nginx/modules/ngx_stream_module.so \
    /usr/share/nginx/modules/ngx_stream_module.so; do
    if [[ -f "$f" ]]; then
      printf '%s\n' "$f"
      return 0
    fi
  done
  return 1
}

nginx_stream_module_loaded() {
  if nginx_has_static_stream; then return 0; fi
  grep -RqsE 'load_module[[:space:]]+.*ngx_stream_module\.so' \
    "$NGINX_CONF" /etc/nginx/modules-enabled /etc/nginx/conf.d 2>/dev/null
}

check_nginx_stream() {
  if ! command -v nginx >/dev/null 2>&1; then
    if [[ "$DRY_RUN" == "1" ]]; then
      warn "nginx не установлен (dry-run: проверка stream пропущена)"
      return 0
    fi
    die "nginx не установлен"
  fi
  if ! grep -q -- '--with-stream' <<< "$(nginx -V 2>&1)"; then
    die "nginx собран без stream. Используйте Incus proxy/nftables для портов или установите nginx с модулем stream."
  fi
  if nginx_stream_module_loaded; then
    return 0
  fi
  if [[ "$DRY_RUN" == "1" ]]; then
    warn "stream-модуль nginx сейчас не подключён; при реальном запуске скрипт предложит установить libnginx-mod-stream."
    return 0
  fi

  local ans="n"
  if [[ "$ASSUME_YES" == "1" ]]; then ans="y"; else
    ask_yes_no "nginx поддерживает stream только как динамический модуль, но он не подключён. Установить пакет libnginx-mod-stream?" "y" ans
  fi
  [[ "$ans" == "y" ]] || die "Установите libnginx-mod-stream и повторите запуск: apt-get install -y libnginx-mod-stream"
  command -v apt-get >/dev/null 2>&1 || die "apt-get не найден; установите libnginx-mod-stream вручную."
  info "Установка libnginx-mod-stream..."
  apt-get update -y || die "apt-get update не удался"
  apt-get install -y --no-install-recommends libnginx-mod-stream || die "Не удалось установить libnginx-mod-stream"

  if ! nginx_stream_module_loaded; then
    local modfile
    modfile=$(nginx_stream_module_file 2>/dev/null || true)
    if [[ -n "$modfile" ]] && grep -q 'modules-enabled' "$NGINX_CONF" 2>/dev/null; then
      mkdir -p /etc/nginx/modules-enabled
      printf 'load_module %s;\n' "$modfile" > /etc/nginx/modules-enabled/60-ma-proxy-stream.conf
      chmod 644 /etc/nginx/modules-enabled/60-ma-proxy-stream.conf
    fi
  fi
  if ! nginx_stream_module_loaded; then
    local modfile_hint
    modfile_hint=$(nginx_stream_module_file 2>/dev/null || true)
    die "stream-модуль всё ещё не подключён. Проверьте в /etc/nginx/nginx.conf наличие 'include /etc/nginx/modules-enabled/*.conf;' и добавьте 'load_module ${modfile_hint:-modules/ngx_stream_module.so};' перед блоками events/http."
  fi
  ok "stream-модуль nginx подключён"
}

reload_or_start_nginx() {
  if command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active --quiet nginx 2>/dev/null; then
      systemctl reload nginx
    else
      systemctl start nginx
    fi
  else
    nginx -s reload 2>/dev/null || nginx
  fi
}

ensure_certbot() {
  if command -v certbot >/dev/null 2>&1; then
    return 0
  fi
  local ans="n"
  if [[ "$ASSUME_YES" == "1" ]]; then
    ans="y"
  else
    ask_yes_no "certbot не установлен. Установить пакет certbot через apt-get?" "y" ans
  fi
  [[ "$ans" == "y" ]] || die "Установите certbot (например: apt-get install -y certbot) и повторите запуск скрипта."
  command -v apt-get >/dev/null 2>&1 || die "apt-get не найден; установите certbot вручную."
  info "Установка certbot..."
  apt-get update -y || die "apt-get update не удался"
  apt-get install -y --no-install-recommends certbot || die "Не удалось установить certbot"
  command -v certbot >/dev/null 2>&1 || die "certbot не найден после установки"
}

issue_letsencrypt_cert() {
  # Временный HTTP-сайт для webroot-проверки Let's Encrypt, затем certbot.
  local domain="$1" email="$2" webroot="/var/www/letsencrypt"
  local bsite="${SITES_AVAIL}/ma-proxy-acme-${domain}.conf"
  local blink="${SITES_ENABLED}/ma-proxy-acme-${domain}.conf"
  local -a certbot_args=(certonly --webroot -w "$webroot" -d "$domain" --non-interactive --agree-tos)
  info "Временный HTTP-сайт для ACME: ${domain}"
  mkdir -p "${webroot}/.well-known/acme-challenge" || die "Не удалось создать ${webroot}/.well-known/acme-challenge"
  mkdir -p "$SITES_AVAIL" "$SITES_ENABLED" || die "Не удалось создать каталоги nginx"
  chmod 755 "$webroot" "${webroot}/.well-known" "${webroot}/.well-known/acme-challenge" 2>/dev/null || true
  cat > "$bsite" <<EOF
# Temporary ACME bootstrap by ma-proxy-nginx-front.sh
server {
    listen 80;
    listen [::]:80;
    server_name ${domain};

    location ^~ /.well-known/acme-challenge/ {
        root ${webroot};
        default_type text/plain;
    }

    location / {
        return 404;
    }
}
EOF
  chmod 644 "$bsite"
  ln -sfn "$bsite" "$blink" || { rm -f "$bsite"; die "Не удалось создать ${blink}"; }
  if ! nginx -t 2>&1; then
    rm -f "$bsite" "$blink"
    die "Временный ACME-конфиг nginx не прошёл проверку"
  fi
  if ! reload_or_start_nginx 2>&1; then
    rm -f "$bsite" "$blink"
    reload_or_start_nginx >/dev/null 2>&1 || true
    die "Не удалось запустить/перезагрузить nginx для ACME"
  fi
  if [[ -n "$email" ]]; then
    certbot_args+=(--email "$email")
  else
    certbot_args+=(--register-unsafely-without-email)
  fi
  if ! certbot "${certbot_args[@]}"; then
    rm -f "$bsite" "$blink"
    reload_or_start_nginx >/dev/null 2>&1 || true
    die "Не удалось выпустить сертификат Let's Encrypt. Проверьте DNS, доступность 80/tcp снаружи и лог certbot."
  fi
  rm -f "$bsite" "$blink"
  ok "Сертификат Let's Encrypt получен для ${domain}"
}

parse_ports_csv() {
  local csv="$1" var_name="$2" p
  local -a result=()
  local -A seen=()
  local -a items=()
  [[ -n "$csv" && "$csv" != *, && "$csv" != *$'\n'* && "$csv" != *$'\r'* ]] || die "Некорректный список TCP-портов."
  IFS=',' read -r -a items <<< "$csv"
  for p in "${items[@]}"; do
    [[ ! "$p" =~ [0-9][[:space:]]+[0-9] ]] || die "Разделяйте TCP-порты запятыми."
    p="${p//[[:space:]]/}"
    valid_port "$p" || die "Некорректный TCP-порт: ${p}"
    p=$((10#$p))
    if [[ "$p" == "80" || "$p" == "443" ]]; then
      die "Порт ${p} зарезервирован под HTTP/HTTPS внешнего nginx; не включайте его в stream-порты."
    fi
    if [[ -z "${seen[$p]:-}" ]]; then
      seen["$p"]=1
      result+=("$p")
    fi
  done
  printf -v "$var_name" '%s' "${result[*]}"
}

main() {
  parse_args "$@"

  local domain="$DOMAIN_ARG" inner_ip="$INNER_ARG"
  local ports_csv="$PORTS_ARG" udp_port="$UDP_PORT_ARG"
  local inner_http_port="$INNER_HTTP_PORT_ARG" inner_sub_port="$INNER_SUB_PORT_ARG"
  local ws_path="$WS_PATH_ARG" ws_port="$WS_PORT_ARG"
  local grpc_service="$GRPC_SERVICE_ARG" grpc_port="$GRPC_PORT_ARG"
  local xhttp_path="$XHTTP_PATH_ARG" xhttp_port="$XHTTP_PORT_ARG" xhttp_mode="$XHTTP_MODE_ARG"
  local route_state_file="${ROUTE_STATE_ARG:-}" route_state_loaded=0 route_external=0
  local route_domain="" route_installed="" route_ws_path="" route_ws_port=""
  local route_grpc_service="" route_grpc_port="" route_xhttp_path="" route_xhttp_port="" route_xhttp_mode=""
  local cert="$CERT_ARG" key="$KEY_ARG"
  local ans enable_http enable_sub tcp_ports="" mode="$MODE_ARG"

  if [[ "$DRY_RUN" != "1" && "$EUID" -ne 0 ]]; then
    die "Запустите от root: sudo bash $0"
  fi
  ensure_nginx_installed

  if [[ -z "$mode" ]]; then
    if [[ "$ASSUME_YES" == "1" ]]; then
      mode="vpn"
    else
      printf '\nЧто настраиваем?\n'
      printf '  1) Обычный домен — HTTP/HTTPS-сайт в Incus-контейнере (backend http://IP:80)\n'
      printf '  2) Домен для VPN-протоколов — stream L4 → Xray + опционально сайт/подписка\n\n'
      local mode_choice=""
      while :; do
        read -r -p "Выбор [1/2] (Enter = 2 — VPN): " mode_choice || true
        mode_choice="${mode_choice:-2}"
        case "$mode_choice" in
          1|site|normal|обычный) mode="site"; break ;;
          2|vpn) mode="vpn"; break ;;
          *) warn "Введите 1 или 2" ;;
        esac
      done
    fi
  fi
  case "$mode" in
    site|normal) mode="site" ;;
    vpn) mode="vpn" ;;
    *) die "Неизвестный --mode: ${mode} (используйте site или vpn)" ;;
  esac
  if [[ "$mode" == "site" && "$NO_HTTP" == "1" ]]; then
    die "Для --mode site HTTP-проксирование обязательно; уберите --no-http."
  fi

  if [[ -z "$route_state_file" ]]; then
    local candidate
    for candidate in "/etc/ma-proxy-route-installer/state.env" "/root/ma-proxy-route-client/nginx-external-tls.env"; do
      if [[ -f "$candidate" ]]; then route_state_file="$candidate"; break; fi
    done
  fi
  if [[ -n "$route_state_file" ]]; then
    [[ -f "$route_state_file" ]] || die "Файл --route-state не найден: ${route_state_file}"
    # shellcheck disable=SC1090
    source "$route_state_file" || die "Не удалось прочитать ${route_state_file}"
    route_external="${EXTERNAL_TLS:-0}"
    route_domain="${DOMAIN:-}"
    route_installed="${INSTALLED:-}"
    route_ws_path="${WS_PATH:-}"
    route_ws_port="${WS_PORT:-}"
    route_grpc_service="${GRPC_SERVICE:-}"
    route_grpc_port="${GRPC_PORT:-}"
    route_xhttp_path="${XHTTP_PATH:-}"
    route_xhttp_port="${XHTTP_TLS_PORT:-}"
    route_xhttp_mode="${XHTTP_MODE:-}"
    if [[ "$route_external" == "1" && "$mode" == "vpn" ]]; then
      route_state_loaded=1
      if [[ -z "$domain" && -n "$route_domain" ]]; then domain="$route_domain"; fi
      if [[ -z "$ws_path" && "$route_installed" == *"ws"* ]]; then
        if [[ -n "$route_ws_path" ]]; then ws_path="$route_ws_path"; elif [[ -n "${VLESS_PATH:-}" ]]; then
          if [[ "$route_installed" == *"xhttp"* ]]; then ws_path="${VLESS_PATH%/}/ws"; else ws_path="$VLESS_PATH"; fi
        fi
      fi
      if [[ -z "$ws_port" && -n "$ws_path" && -n "$route_ws_port" ]]; then ws_port="$route_ws_port"; fi
      if [[ -z "$grpc_service" && "$route_installed" == *"grpc"* ]]; then grpc_service="$route_grpc_service"; fi
      if [[ -z "$grpc_port" && -n "$grpc_service" && -n "$route_grpc_port" ]]; then grpc_port="$route_grpc_port"; fi
      if [[ -z "$xhttp_path" && "$route_installed" == *"xhttp"* ]]; then
        xhttp_path="${route_xhttp_path:-${VLESS_PATH:-}}"
      fi
      if [[ -z "$xhttp_port" && -n "$xhttp_path" && -n "$route_xhttp_port" ]]; then xhttp_port="$route_xhttp_port"; fi
      if [[ -z "$xhttp_mode" && -n "$xhttp_path" && -n "$route_xhttp_mode" ]]; then xhttp_mode="$route_xhttp_mode"; fi
      info "Автоконфигурация протоколов из ${route_state_file}: ${route_installed:-нет}"
    elif [[ "$route_external" != "1" ]]; then
      warn "Файл ${route_state_file} не в режиме --external-tls; автонастройка WebSocket/gRPC/XHTTP пропущена."
    fi
  fi

  ask "Домен (публичный, например route-01.example.com)" "${domain:-route-01.example.com}" domain
  valid_domain "$domain" || die "Некорректный домен: ${domain}"
  domain="${domain,,}"

  ask "IP или hostname внутреннего Incus-контейнера" "${inner_ip:-10.10.10.20}" inner_ip
  inner_ip="${inner_ip//[[:space:]]/}"
  [[ -n "$inner_ip" ]] || die "Нужен IP/hostname внутреннего контейнера"
  if ! [[ "$inner_ip" =~ ^[0-9.]+$ ]] && ! getent hosts "$inner_ip" >/dev/null 2>&1; then
    warn "Не удалось разрешить ${inner_ip}; проверьте имя/IP внутреннего контейнера."
  fi

  if [[ "$mode" == "site" ]]; then
    tcp_ports=""
    udp_port=""
    enable_http="y"
    enable_sub="n"
    inner_sub_port=""
    ask "Внутренний HTTP-порт сайта/приложения" "${inner_http_port:-80}" inner_http_port
    valid_port "$inner_http_port" || die "Некорректный внутренний HTTP-порт: ${inner_http_port}"
    inner_http_port=$((10#$inner_http_port))
  else
    ask "TCP-порты stream-проброса (запятая; none — без stream)" "${ports_csv:-$DEFAULT_TCP_PORTS}" ports_csv
    if [[ "$ports_csv" == "none" ]]; then ports_csv=""; fi
    if [[ -n "$ports_csv" ]]; then
      parse_ports_csv "$ports_csv" tcp_ports
    fi

    if [[ "$NO_UDP" == "1" ]]; then
      udp_port="none"
    else
      ask "UDP-порт Hysteria2 (none — не пробрасывать)" "${udp_port:-$DEFAULT_UDP_PORT}" udp_port
    fi
    if [[ "$udp_port" == "none" || -z "$udp_port" ]]; then udp_port=""; fi
    if [[ -n "$udp_port" ]]; then
      valid_port "$udp_port" || die "Некорректный UDP-порт: ${udp_port}"
      udp_port=$((10#$udp_port))
    fi

    if [[ "$NO_HTTP" == "1" ]]; then enable_http="n"; else
      ask_yes_no "Проксировать HTTP-заглушку/сайт во внутренний контейнер (http://IP:80)?" "y" enable_http
    fi
    if [[ "$enable_http" == "y" ]]; then
      ask "Внутренний HTTP-порт заглушки" "${inner_http_port:-80}" inner_http_port
      valid_port "$inner_http_port" || die "Некорректный внутренний HTTP-порт: ${inner_http_port}"
      inner_http_port=$((10#$inner_http_port))
    else
      inner_http_port=""
    fi

    if [[ "$NO_SUB" == "1" ]]; then enable_sub="n"; else
      ask_yes_no "Проксировать HTTPS-подписку (/s/) во внутренний контейнер?" "y" enable_sub
    fi
    if [[ "$enable_sub" == "y" ]]; then
      ask "Внутренний HTTPS-порт подписки" "${inner_sub_port:-443}" inner_sub_port
      valid_port "$inner_sub_port" || die "Некорректный внутренний HTTPS-порт: ${inner_sub_port}"
      inner_sub_port=$((10#$inner_sub_port))
    else
      inner_sub_port=""
    fi

    if [[ "$route_state_loaded" != "1" ]]; then
      ask "WebSocket path для внутреннего Xray (Enter — не проксировать)" "$ws_path" ws_path
      if [[ -n "$ws_path" ]]; then
        valid_http_path "$ws_path" || die "Некорректный --ws-path: ${ws_path} (должен начинаться с /)"
        ask "Внутренний порт WebSocket Xray" "${ws_port:-8451}" ws_port
      fi
      ask "gRPC serviceName для внутреннего Xray (Enter — не проксировать)" "$grpc_service" grpc_service
      if [[ -n "$grpc_service" ]]; then
        valid_grpc_service "$grpc_service" || die "Некорректный --grpc-service: ${grpc_service}"
        ask "Внутренний порт gRPC Xray" "${grpc_port:-8452}" grpc_port
      fi
      ask "XHTTP path для внутреннего Xray (Enter — не проксировать)" "$xhttp_path" xhttp_path
      if [[ -n "$xhttp_path" ]]; then
        valid_http_path "$xhttp_path" || die "Некорректный --xhttp-path: ${xhttp_path} (должен начинаться с /)"
        ask "Внутренний порт XHTTP Xray" "${xhttp_port:-8448}" xhttp_port
        ask "XHTTP mode (auto/packet-up/stream-up)" "${xhttp_mode:-auto}" xhttp_mode
      fi
    fi
    if [[ -n "$ws_path" ]]; then
      valid_http_path "$ws_path" || die "Некорректный --ws-path: ${ws_path} (должен начинаться с /)"
      [[ -n "$ws_port" ]] || ws_port=8451
      valid_port "$ws_port" || die "Некорректный --ws-port: ${ws_port}"
      ws_port=$((10#$ws_port))
    fi
    if [[ -n "$grpc_service" ]]; then
      valid_grpc_service "$grpc_service" || die "Некорректный --grpc-service: ${grpc_service}"
      [[ -n "$grpc_port" ]] || grpc_port=8452
      valid_port "$grpc_port" || die "Некорректный --grpc-port: ${grpc_port}"
      grpc_port=$((10#$grpc_port))
    fi
    if [[ -n "$xhttp_path" ]]; then
      valid_http_path "$xhttp_path" || die "Некорректный --xhttp-path: ${xhttp_path} (должен начинаться с /)"
      [[ -n "$xhttp_port" ]] || xhttp_port=8448
      valid_port "$xhttp_port" || die "Некорректный --xhttp-port: ${xhttp_port}"
      xhttp_port=$((10#$xhttp_port))
      [[ -n "$xhttp_mode" ]] || xhttp_mode=auto
      case "$xhttp_mode" in
        auto|packet-up|stream-up) ;;
        *) die "Некорректный --xhttp-mode: ${xhttp_mode} (доступны auto, packet-up, stream-up)" ;;
      esac
    fi
  fi

  local need_web=0
  if [[ "$enable_http" == "y" || "$enable_sub" == "y" ]]; then need_web=1; fi
  if [[ -n "$ws_path" || -n "$grpc_service" || -n "$xhttp_path" ]]; then
    [[ "$need_web" == "1" ]] || die "Для WebSocket/gRPC/XHTTP reverse proxy нужен HTTPS-сайт (не отключайте одновременно HTTP и подписку)."
  fi
  if [[ "$ws_path" == "/" || "$xhttp_path" == "/" ]]; then
    die "Путь WebSocket/XHTTP не может быть '/': он перекроет location / сайта."
  fi
  if [[ -n "$ws_path" && -n "$xhttp_path" && "$ws_path" == "$xhttp_path" ]]; then
    die "WebSocket и XHTTP не могут использовать один и тот же path: ${ws_path}. Укажите разные --ws-path и --xhttp-path."
  fi

  if [[ "$need_web" == "1" ]]; then
    local le_cert="/etc/letsencrypt/live/${domain}/fullchain.pem"
    local le_key="/etc/letsencrypt/live/${domain}/privkey.pem"
    local issue_cert="n" le_email="${EMAIL_ARG:-}"
    local explicit_cert=0
    if [[ -n "$cert" || -n "$key" ]]; then explicit_cert=1; fi
    if [[ "$explicit_cert" == "0" ]]; then
      if [[ "$DRY_RUN" == "1" ]]; then
        cert="${cert:-$le_cert}"
        key="${key:-$le_key}"
      elif [[ -s "$le_cert" && -s "$le_key" ]]; then
        cert="$le_cert"; key="$le_key"
        info "Использую существующий сертификат: ${cert}"
      else
        ask_yes_no "Сертификат для ${domain} не найден. Выпустить через Let's Encrypt (certbot) сейчас?" "y" issue_cert
        if [[ "$issue_cert" == "y" ]]; then
          ensure_certbot
          ask "Email для Let's Encrypt (можно пусто)" "${le_email}" le_email
          issue_letsencrypt_cert "$domain" "$le_email"
          cert="$le_cert"; key="$le_key"
        fi
        if [[ ! -s "${cert:-}" || ! -s "${key:-}" ]]; then
          prompt_cert_paths "$le_cert" "$le_key" cert key
        fi
      fi
    elif [[ "$DRY_RUN" != "1" ]]; then
      if [[ ! -s "$cert" || ! -s "$key" ]]; then
        warn "Указанные пути к сертификату/ключу не найдены: ${cert:-<пусто>} / ${key:-<пусто>}"
        if [[ "$ASSUME_YES" == "1" ]]; then
          die "Не найден сертификат или ключ: ${cert:-<пусто>} / ${key:-<пусто>}"
        fi
        cert=""; key=""
        prompt_cert_paths "$le_cert" "$le_key" cert key
      fi
    fi
  else
    cert=""; key=""
  fi

  local stream_file="${STREAM_DIR}/${domain}.conf"
  local site_file="${SITES_AVAIL}/${domain}.conf"
  local site_link="${SITES_ENABLED}/${domain}.conf"
  local work
  work=$(mktemp -d /tmp/ma-proxy-nginx-front.XXXXXX) || die "Не удалось создать временный каталог"
  # shellcheck disable=SC2064
  trap "rm -rf '$work'" EXIT
  local stream_tmp="${work}/stream.conf" site_tmp="${work}/site.conf"

  if [[ -n "$tcp_ports" || -n "$udp_port" ]]; then
    check_nginx_stream
    local stream_ipv6=0
    if [[ -r /proc/net/if_inet6 && -s /proc/net/if_inet6 ]]; then stream_ipv6=1; fi
    {
      printf '# Managed by ma-proxy-nginx-front.sh for %s\n' "$domain"
      local p v6_line
      for p in ${tcp_ports}; do
        v6_line=""
        if [[ "$stream_ipv6" == "1" ]]; then v6_line="    listen [::]:${p};"; fi
        cat <<EOF
server {
    listen ${p};
${v6_line}
    proxy_connect_timeout 5s;
    proxy_timeout 1h;
    proxy_pass ${inner_ip}:${p};
}
EOF
      done
      if [[ -n "$udp_port" ]]; then
        v6_line=""
        if [[ "$stream_ipv6" == "1" ]]; then v6_line="    listen [::]:${udp_port} udp;"; fi
        cat <<EOF
server {
    listen ${udp_port} udp;
${v6_line}
    proxy_timeout 1h;
    proxy_pass ${inner_ip}:${udp_port};
}
EOF
      fi
    } > "$stream_tmp"
  fi

  if [[ "$need_web" == "1" ]]; then
    local conn_var
    conn_var="ma_proxy_conn_$(printf '%s' "$domain" | tr '.-' '__')"
    local inner_ssl_verify
    if [[ "$INSECURE_INNER_SSL" == "1" ]]; then
      inner_ssl_verify="        proxy_ssl_verify off;"
    else
      inner_ssl_verify="        proxy_ssl_verify on;
        proxy_ssl_trusted_certificate ${cert};
        proxy_ssl_verify_depth 3;"
    fi
    {
      printf '# Managed by ma-proxy-nginx-front.sh for %s\n' "$domain"
      cat <<EOF
map \$http_upgrade \$${conn_var} {
    default upgrade;
    ''      close;
}

server {
    listen 80;
    listen [::]:80;
    server_name ${domain};

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/letsencrypt;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    http2 on;
    server_name ${domain};

    ssl_certificate     ${cert};
    ssl_certificate_key ${key};
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    add_header Strict-Transport-Security "max-age=31536000" always;

    server_tokens off;
    access_log /var/log/nginx/${domain}.access.log;
    error_log  /var/log/nginx/${domain}.error.log;
EOF
      if [[ "$enable_sub" == "y" ]]; then
        cat <<EOF

    location /s/ {
        proxy_pass https://${inner_ip}:${inner_sub_port};
        proxy_http_version 1.1;
        proxy_ssl_server_name on;
        proxy_ssl_name ${domain};
${inner_ssl_verify}
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 60s;
        proxy_send_timeout 60s;
}
EOF
      fi
      if [[ -n "$ws_path" ]]; then
        cat <<EOF

    location ^~ ${ws_path} {
        proxy_pass http://${inner_ip}:${ws_port};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$${conn_var};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
    }
EOF
      fi
      if [[ -n "$grpc_service" ]]; then
        cat <<EOF

    location ^~ /${grpc_service} {
        grpc_pass grpc://${inner_ip}:${grpc_port};
        grpc_set_header Host \$host;
        grpc_set_header X-Real-IP \$remote_addr;
        grpc_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        grpc_set_header X-Forwarded-Proto https;
        grpc_read_timeout 3600s;
        grpc_send_timeout 3600s;
    }
EOF
      fi
      if [[ -n "$xhttp_path" ]]; then
        cat <<EOF

    location ^~ ${xhttp_path} {
        # XHTTP работает через HTTP/2; grpc_pass передаёт поток без HTTP/1.1-буферизации.
        grpc_pass grpc://${inner_ip}:${xhttp_port};
        grpc_set_header Host \$host;
        grpc_set_header X-Real-IP \$remote_addr;
        grpc_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        grpc_set_header X-Forwarded-Proto https;
        grpc_read_timeout 3600s;
        grpc_send_timeout 3600s;
    }
EOF
      fi
      if [[ "$enable_http" == "y" ]]; then
        cat <<EOF

    location / {
        proxy_pass http://${inner_ip}:${inner_http_port};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header X-Forwarded-Port 443;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$${conn_var};
        proxy_connect_timeout 5s;
        proxy_read_timeout 60s;
        proxy_send_timeout 60s;
        client_max_body_size 50m;
    }
EOF
      else
        cat <<'EOF'

    location / {
        return 404;
    }
EOF
      fi
      cat <<'EOF'
}
EOF
    } > "$site_tmp"
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    info "DRY-RUN: файлы не изменяются"
    printf '\n===== %s =====\n' "$stream_file"
    if [[ -f "$stream_tmp" ]]; then cat "$stream_tmp"; else echo "(stream не настраивается)"; fi
    printf '\n===== %s =====\n' "$site_file"
    if [[ -f "$site_tmp" ]]; then cat "$site_tmp"; else echo "(HTTP/HTTPS-сайт не настраивается)"; fi
    return 0
  fi

  if [[ -e "$stream_file" || -e "$site_file" || -L "$site_link" ]]; then
    if [[ "$ASSUME_YES" == "1" ]]; then
      ans="y"
    else
      ask_yes_no "Файлы nginx для ${domain} уже существуют. Перезаписать?" "n" ans
    fi
    [[ "$ans" == "y" ]] || die "Отменено пользователем"
  fi

  mkdir -p "$STREAM_DIR" "$SITES_AVAIL" "$SITES_ENABLED" "$work/backup" || die "Не удалось создать каталоги nginx"
  local had_stream=0 had_site=0 had_link=0 had_conf=0
  if [[ -f "$stream_file" ]]; then cp -a "$stream_file" "$work/backup/stream.conf"; had_stream=1; fi
  if [[ -f "$site_file" ]]; then cp -a "$site_file" "$work/backup/site.conf"; had_site=1; fi
  if [[ -L "$site_link" || -e "$site_link" ]]; then cp -a "$site_link" "$work/backup/site.link"; had_link=1; fi
  if [[ -n "$tcp_ports" || -n "$udp_port" ]]; then
    if [[ -f "$NGINX_CONF" ]]; then cp -a "$NGINX_CONF" "$work/backup/nginx.conf"; had_conf=1; fi
  fi

  rollback() {
    warn "Откат изменений nginx..."
    if [[ "$had_stream" == "1" ]]; then cp -a "$work/backup/stream.conf" "$stream_file"; else rm -f "$stream_file"; fi
    if [[ "$had_site" == "1" ]]; then cp -a "$work/backup/site.conf" "$site_file"; else rm -f "$site_file"; fi
    if [[ "$had_link" == "1" ]]; then cp -a "$work/backup/site.link" "$site_link"; else rm -f "$site_link"; fi
    if [[ "$had_conf" == "1" ]]; then cp -a "$work/backup/nginx.conf" "$NGINX_CONF"; fi
  }

  if [[ -n "$tcp_ports" || -n "$udp_port" ]]; then
    install -m 644 "$stream_tmp" "$stream_file" || { rollback; die "Не удалось записать ${stream_file}"; }
    if ! grep -Fq "include ${STREAM_DIR}/*.conf;" "$NGINX_CONF" 2>/dev/null; then
      if grep -qE '^[[:space:]]*stream[[:space:]]*\{' "$NGINX_CONF" 2>/dev/null; then
        rollback
        die "В ${NGINX_CONF} уже есть блок stream{}; добавьте в него вручную: include ${STREAM_DIR}/*.conf;"
      fi
      {
        printf '\n# ma-proxy-nginx-front: stream include\n'
        printf 'stream {\n'
        printf '    include %s/*.conf;\n' "$STREAM_DIR"
        printf '}\n'
      } >> "$NGINX_CONF" || { rollback; die "Не удалось обновить ${NGINX_CONF}"; }
    fi
  fi

  if [[ "$need_web" == "1" ]]; then
    install -m 644 "$site_tmp" "$site_file" || { rollback; die "Не удалось записать ${site_file}"; }
    ln -sfn "$site_file" "$site_link" || { rollback; die "Не удалось создать symlink ${site_link}"; }
  fi

  nginx -t 2>&1 || { rollback; die "nginx -t не прошёл; изменения откатаны"; }
  if ! reload_or_start_nginx 2>&1; then
    rollback
    nginx -t >/dev/null 2>&1 && reload_or_start_nginx >/dev/null 2>&1 || true
    die "Не удалось перезагрузить nginx; изменения откатаны"
  fi
  rm -rf "$work"
  trap - EXIT

  ok "Готово: ${domain} -> ${inner_ip}"
  if [[ -n "$tcp_ports" || -n "$udp_port" ]]; then
    printf '  Stream TCP: %s\n' "${tcp_ports:-нет}"
    printf '  Stream UDP: %s\n' "${udp_port:-нет}"
    printf '  Файл: %s\n' "$stream_file"
  fi
  if [[ "$need_web" == "1" ]]; then
    printf '  HTTP-сайт: %s -> %s:%s\n' "$domain" "$inner_ip" "${inner_http_port:-—}"
    if [[ "$enable_sub" == "y" ]]; then
      printf '  Подписка: https://%s/s/... -> https://%s:%s/s/...\n' "$domain" "$inner_ip" "$inner_sub_port"
    fi
    if [[ -n "$ws_path" ]]; then
      printf '  WebSocket: https://%s%s -> http://%s:%s (TLS завершается на этом nginx)\n' "$domain" "$ws_path" "$inner_ip" "$ws_port"
    fi
    if [[ -n "$grpc_service" ]]; then
      printf '  gRPC: %s -> grpc://%s:%s (TLS завершается на этом nginx)\n' "$grpc_service" "$inner_ip" "$grpc_port"
    fi
    if [[ -n "$xhttp_path" ]]; then
      printf '  XHTTP: https://%s%s -> grpc://%s:%s (TLS завершается на этом nginx)\n' "$domain" "$xhttp_path" "$inner_ip" "$xhttp_port"
    fi
    printf '  Файл: %s\n' "$site_file"
  fi
  printf '  Проверьте: curl -I https://%s/\n' "$domain"
}

main "$@"
