#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source <(sed -n '/^valid_port() {/,/^}/p; /^parse_ports_csv() {/,/^}/p' ma-proxy-nginx-front.sh)
die() { exit 1; }
parse_ports_csv '081, 81,65535' ports
[[ "$ports" == '81 65535' ]]
for bad in 0 65536 18446744073709551617 80 443 '81,' '8 1' '81,,82'; do
  if (parse_ports_csv "$bad" ports); then exit 1; fi
done
ss() { awk 'BEGIN {for(i=0;i<20000;i++) print "LISTEN 0 128 *:1234 *:*"}'; }
for script in ma-proxy-installer.sh ma-proxy-route-installer.sh; do
  source <(sed -n '/^tcp_port_listening() {/,/^}/p' "$script")
  tcp_port_listening 1234
  if tcp_port_listening 234; then exit 1; fi
done
echo OK
