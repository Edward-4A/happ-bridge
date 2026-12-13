#!/bin/bash
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL=C
umask 022

resources="$(cd "$(dirname "$0")" && pwd -P)"
state=/private/var/run/happ-bridge
anchor=com.apple/000.happ-bridge
pf=/sbin/pfctl

fail() { printf '%s\n' "$*" >&2; exit 1; }
[[ $EUID == 0 ]] || fail 'Подтверди запрос macOS на права администратора.'
[[ "$(uname -m)" == arm64 ]] || fail 'Нужен Mac с Apple Silicon.'

stop_bridge() {
    if [[ -f "$state/pid" ]]; then
        local pid
        read -r pid < "$state/pid"
        if [[ "$pid" =~ ^[0-9]+$ ]] && ps -p "$pid" -o command= | grep -Fq "$state/sing-box run"; then
            kill -TERM "$pid"
            for ((attempt=0; attempt<30; attempt++)); do
                kill -0 "$pid" 2>/dev/null || break
                sleep 0.2
            done
            if kill -0 "$pid" 2>/dev/null; then
                fail 'Туннель ещё останавливается. Повтори «Вернуть интернет».'
            fi
        fi
    fi
    if [[ -f "$state/rules" ]]; then
        "$pf" -a "$anchor" -F rules >/dev/null || return 1
    fi
    if [[ -s "$state/token" ]]; then
        "$pf" -X "$(cat "$state/token")" >/dev/null || return 1
    fi
    rm -f "$state/"{active,config.json,log,pid,rules,sing-box,token}
    rmdir "$state"
}

lock="$state.lock"
mkdir -m 700 "$lock" || fail 'Другая операция Happ Bridge ещё выполняется.'
rollback=0
finish() {
    local status=$?
    if ((status != 0 && rollback)); then stop_bridge || true; fi
    rmdir "$lock"
}
trap finish EXIT

case "${1:-}" in
    stop)
        if [[ -d "$state" ]]; then stop_bridge; fi
        printf '%s\n' 'Туннель выключен. Блокировка Happ Bridge снята.'
        exit
        ;;
    start) ;;
    *) fail 'Неизвестная команда.' ;;
esac

port="${2:-}"
[[ "$port" =~ ^[1-9][0-9]{3,4}$ ]] && (( port >= 1024 && port <= 65535 )) ||
    fail 'Укажи порт SOCKS5 от 1024 до 65535.'

wifi="$(networksetup -listallhardwareports | awk '/^Hardware Port: Wi-Fi$/{getline; print $2; exit}')"
[[ "$wifi" =~ ^en[0-9]+$ ]] || fail 'Сетевой интерфейс Wi-Fi не найден.'
gateway="$(ipconfig getoption "$wifi" router)"
printf '%s\n' "$gateway" | awk -F. '
    NF == 4 && $0 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ &&
    $1 <= 255 && $2 <= 255 && $3 <= 255 && $4 <= 255 &&
    ($1 == 10 || ($1 == 172 && $2 >= 16 && $2 <= 31) || ($1 == 192 && $2 == 168)) { ok=1 }
    END { exit !ok }' || fail 'Подключись по Wi-Fi к точке доступа телефона.'

root_rules="$("$pf" -sr 2>/dev/null)"
# macOS can list its packet-normalization anchor alongside the filter anchor.
if ! awk '
    NF == 0 { next }
    { $1 = $1 }
    $0 == "anchor \"com.apple/*\" all" { filter_count++; next }
    $0 == "scrub-anchor \"com.apple/*\"" ||
    $0 == "scrub-anchor \"com.apple/*\" all" ||
    $0 == "scrub-anchor \"com.apple/*\" all fragment reassemble" { scrub_count++; next }
    { unexpected = 1 }
    END { exit !(filter_count == 1 && scrub_count <= 1 && !unexpected) }
' <<< "$root_rules"; then
    fail 'В macOS обнаружена нестандартная конфигурация PF. Подключение остановлено.'
fi
child_rules="$("$pf" -a '*' -sr 2>/dev/null)"
if grep -Eq '^([[:space:]]*)(pass|block|match) ' <<< "$child_rules"; then
    fail 'В PF уже действуют другие правила фильтрации. Подключение остановлено.'
fi
interfaces="$("$pf" -s Interfaces -v 2>/dev/null)"
if grep -Eq '\(skip\)' <<< "$interfaces"; then
    fail 'PF пропускает один из интерфейсов целиком. Подключение остановлено.'
fi
mkdir -m 755 "$state" || fail 'Сначала нажми «Вернуть интернет», чтобы завершить предыдущее подключение.'
rollback=1

tunnel=''
for ((index=10; index<80; index++)); do
    if ! ifconfig "utun$index" >/dev/null 2>&1; then tunnel="utun$index"; break; fi
done
[[ -n "$tunnel" ]] || fail 'Не удалось выбрать свободный интерфейс туннеля.'
install -m 755 "$resources/sing-box" "$state/sing-box"
sed -e "s/@TUN@/$tunnel/g" -e "s/@GATEWAY@/$gateway/g" -e "s/@PORT@/$port/g" \
    -e "s/@WIFI@/$wifi/g" "$resources/tunnel.json" > "$state/config.json"
"$state/sing-box" check -c "$state/config.json" >/dev/null

cat > "$state/rules" <<RULES
pass out quick on lo0 all no state
pass out quick on $tunnel all keep state (if-bound)
pass out quick on $wifi inet proto tcp to $gateway port $port keep state (if-bound)
pass out quick on $wifi inet proto udp to $gateway port 1024:65535 user root keep state (if-bound)
pass out quick on $wifi inet proto udp from any port 68 to { 255.255.255.255, $gateway } port 67 keep state (if-bound)
block drop out quick all
RULES
"$pf" -n -a "$anchor" -f "$state/rules" >/dev/null
"$pf" -a "$anchor" -f "$state/rules" >/dev/null
pf_status="$("$pf" -E 2>&1)"
printf '%s\n' "$pf_status" | awk '/Token[[:space:]]*:/ {print $NF}' > "$state/token"
[[ -s "$state/token" ]] || fail 'macOS не вернула токен управления PF.'
"$pf" -F states >/dev/null
: > "$state/active"
# AppleScript's privileged shell has pipes but no controlling terminal.
(
    trap '' HUP
    exec "$state/sing-box" run --disable-color -c "$state/config.json"
) </dev/null >"$state/log" 2>&1 &
pid=$!
printf '%s\n' "$pid" > "$state/pid"
for ((attempt=0; attempt<12; attempt++)); do
    if ! kill -0 "$pid" 2>/dev/null; then
        details="$(tail -n 5 "$state/log")"
        fail "${details:-sing-box завершился до запуска туннеля.}"
    fi
    if curl -q --noproxy '*' --max-time 3 -fs -o /dev/null https://example.com/; then
        printf '%s\n' 'HTTPS через туннель работает. Прямой выход заблокирован.'
        exit
    fi
    sleep 1
done
fail 'HTTPS через туннель не ответил. Проверь Happ и порт SOCKS5. Прежнее подключение восстановлено.'
