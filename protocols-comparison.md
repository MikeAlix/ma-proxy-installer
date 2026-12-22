# Сравнение рабочих протоколов (декабрь 2026)

Сервер: VPS в Хельсинки, 1 vCPU, ~4 ГБ RAM, канал ~1 Гбит/с (оценка).
Все цифры ниже — **теоретические оценки** для одного активного клиента:
реальная скорость зависит от CPU клиента, RTT, потерь, тарифа и ТСПУ;
CPU — доля одного ядра при ~300 Мбит/с; RAM — процесс + несколько соединений.

Устойчивость: **5** — максимальная маскировка (сложнее всего
детектировать), **1** — минимальная.

## Основная таблица

| Протокол | Порт | Транспорт | Домен | Скорость (теор.) | CPU | RAM | Устойчивость | UDP | Клиенты Windows | Роль |
|---|---|---|---|---|---|---|---|---|---|---|
| SSH-туннель | 22 | TCP | Нет | 50–200 Мбит/с (один поток) | 15–30% | 10–25 МБ/сессия | 2/5 | Нет | OpenSSH, Bitvise, Xshell | аварийный доступ |
| Hysteria2 | UDP 443 | QUIC/UDP + Salamander | Да (опц. без домена с `insecure=1`) | 300–900 Мбит/с | 35–70% | 40–80 МБ | 3/5 | Да (нативный) | Hiddify, Karing, v2rayN (sing-box), Clash Verge Rev / FlClash, NekoBox | UDP, стриминг, игры |
| Mieru | TCP 8444 | TCP, XChaCha20 | Нет | 150–500 Мбит/с | 25–45% | 20–40 МБ | 4/5 | Да (UDP over TCP; в конфиге открыт TCP) | Karing, Hiddify, Clash Verge Rev | альтернативный TCP |
| Trojan TLS | TCP 8447 | TLS/TCP | Да | 300–800 Мбит/с | 15–30% | 20–40 МБ | 3/5 | Да (UDP over TCP) | Happ, Karing, Hiddify, v2rayN, Clash Verge Rev | запасной HTTPS |
| VLESS+TLS+Vision | TCP 8445 | TLS/TCP, XTLS Vision | Да | 300–800 Мбит/с | 15–30% | 20–40 МБ | 4/5 | Да (XUDP / Mux.Cool, кроме режима raw) | Happ, Karing, Hiddify, v2rayN, Clash Verge Rev | основной TCP |
| VLESS+TLS+XHTTP | TCP 8448 | TLS/HTTP2 | Да | 200–600 Мбит/с | 20–40% | 25–50 МБ | 4/5 | Да (XUDP) | Happ, Karing, Hiddify, v2rayN, Clash Verge Rev | основной / резерв, CDN |
| AnyTLS | TCP 8449 | TLS/TCP | Да | 200–600 Мбит/с | 20–40% | 30–60 МБ | 4/5 | Да (UDP over TCP v2) | Karing, Hiddify, v2rayN (sing-box), Clash Verge Rev | основной TLS |
| NaiveProxy | TCP 8450 | TLS/HTTP2 (Chromium) | Да | 200–600 Мбит/с | 25–45% | 40–80 МБ | 5/5 | Да в sing-box (`udp_over_tcp`); Нет в `naive` CLI | Karing, Hiddify, v2rayN (sing-box), Netch, naive CLI | основной TLS |
| VLESS+TLS+WebSocket | TCP 8451 | TLS/WebSocket | Да | 150–400 Мбит/с | 20–35% | 20–40 МБ | 3/5 | Да (XUDP) | Happ, Karing, Hiddify, v2rayN, Clash Verge Rev | резерв, CDN |
| VLESS+TLS+gRPC | TCP 8452 | TLS/gRPC (H2) | Да | 150–400 Мбит/с | 25–45% | 25–45 МБ | 3/5 | Да (XUDP) | Happ, Karing, Hiddify, v2rayN, Clash Verge Rev | резерв |

## Пояснения к параметрам

**Домен.** Нужен для всех TLS-вариантов: Trojan, Vision, XHTTP, AnyTLS,
NaiveProxy, WebSocket, gRPC, Hysteria2 — им нужен валидный сертификат и
SNI. В текущей схеме используется домен `proxy.example.com` и
Let's Encrypt. **Не нужен** только SSH и Mieru (Mieru не использует TLS).
Hysteria2 может работать вообще без домена (на самоподписанном
сертификате и `insecure=1`), но это хуже для маскировки.

**Скорость.** Оценка при канале ~1 Гбит/с и одном клиенте. На практике
упор часто в CPU сервера (1 vCPU) и в однопоточную скорость клиента.
Наибольший потолок — у Hysteria2 (Brutal/UDP) и XTLS Vision/Trojan
(минимум двойного шифрования). WebSocket и gRPC медленнее из-за
дополнительных уровней и меньшей эффективности мультиплексирования.
В вашем текущем конфиге Hysteria2 настроена без лимита `bandwidth` (значит,
работает стандартный congestion control, а не агрессивный Brutal) —
это бережёт CPU, но при сильных потерях скорость будет ниже теоретического
максимума.

**CPU и RAM.** Указаны для одного клиента при ~300 Мбит/с. При 10+
клиентах RAM растёт за счёт буферов и соединений, CPU — примерно линейно
по трафику. NaiveProxy (Caddy + Chromium-стек) и Hysteria2 — самые
прожорливые; Vision, Trojan и SSH — самые лёгкие.
Также учтите, что на сервере сейчас запущено **5 отдельных прокси-демонов**
(Xray, Hysteria2, mita, sing-box, Caddy — плюс nginx для заглушки). В простое
они потребляют немного, но каждый держит свою часть RAM; основную нагрузку на
CPU создаёт только тот протокол, через который в данный момент идёт трафик.

**Устойчивость.** Оценка для твоего оператора/ТСПУ на декабрь 2026.
Фактически на твоём подключении **REALITY и Shadowsocks 2022 не прошли**,
а TLS-протоколы с настоящим сертификатом (Trojan, Vision, XHTTP, AnyTLS,
NaiveProxy, WS, gRPC) и Mieru/Hysteria2/SSH работают. Выше всего оценены
NaiveProxy (стек Chromium + HTTP/2 + probe resistance) и AnyTLS/Mieru;
ниже — SSH и «классические» TLS-транспорты, которые легче
классифицировать по поведению.
В `ma-proxy-installer.sh` теперь есть необязательный протокол `reality`
(VLESS + REALITY + Vision, TCP 8446): эта оценка относится к прежнему
REALITY+XHTTP на 443, на другом входе/операторе REALITY может работать.
Также на вашем сервере все 6 TLS-протоколов (кроме Hysteria2 и Nginx-заглушки)
висят на **нестандартных портах (8445–8452)**, а не на 443 — для долгой
маскировки под обычный веб-сервер это небольшой минус (обычные сайты
слушают 443), но сейчас на вашем провайдере это, наоборот, помогает.

**UDP.** Важно для игр, QUIC и части стриминга. Hysteria2 — нативный UDP.
Все остальные прокси-протоколы (VLESS с Vision/XHTTP/WS/gRPC, Trojan,
AnyTLS, Mieru, NaiveProxy в sing-box) также умеют пробрасывать UDP-трафик
внутри своего TCP/TLS-туннеля (через XUDP, Mux.Cool или UoT v2). Разница
лишь в том, что UDP поверх TCP страдает от head-of-line blocking при
потерях пакетов, поэтому для чувствительных игр лучше Hysteria2. Официальный
`naive` CLI и чистый SSH-туннель (SOCKS5) UDP не передают.

**CDN.** XHTTP и WebSocket можно поставить за CDN (например, Cloudflare),
если прямой IP недоступен (белые списки на мобильных). NaiveProxy,
AnyTLS, Trojan и Vision за CDN штатно не заводятся. gRPC за Cloudflare
иногда работает (Cloudflare поддерживает gRPC), но менее надёжно, чем WS/XHTTP.

## Что не работает (для полноты)

| Протокол | Порт | Причина |
|---|---|---|
| VLESS+REALITY+XHTTP | 443 | ТСПУ детектирует REALITY-рукопожатие |
| Shadowsocks 2022 | 8446 | Детектируется сигнатура/поведение |

## Итоговая рекомендация

- **Основной канал:** NaiveProxy (максимальная маскировка) или AnyTLS;
- **Запасной TCP:** VLESS+TLS+Vision и VLESS+TLS+XHTTP;
- **UDP/игры/стриминг:** Hysteria2;
- **Аварийный доступ:** SSH и Mieru.

Без домена остаются только SSH и Mieru (и Hysteria2 с самоподписанным
сертификатом). Всё остальное — TLS-протоколы, которым нужен домен.
