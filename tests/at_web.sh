#!/usr/bin/env bash
# Kiểm thử web gateway: mỗi trình duyệt một phiên, chỉ admin xem được log.
set -u
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$DIR/lib.sh"

start_server || exit 1
cp -r "$ROOT_DIR/web" "$TEST_TMP/web"
WEB_PORT=$((30000 + RANDOM % 2000))
URL="http://127.0.0.1:$WEB_PORT"
TCP_PORT="$PORT" WEB_PORT="$WEB_PORT" ADMIN_USER=admin ADMIN_PASSWORD=adm1n-pass \
    python3 "$TEST_TMP/web/gateway.py" >"$TEST_TMP/gateway.out" 2>&1 &
GATEWAY_PID=$!
trap 'kill "$GATEWAY_PID" 2>/dev/null' EXIT
for _ in $(seq 1 60); do
    curl -s -o /dev/null "$URL/" && break
    sleep 0.1
done

browser() { curl -s -m 5 -o /dev/null -c "$TEST_TMP/$1.jar" "$URL/"; }
send() {
    curl -s -m 5 -o /dev/null -w '%{http_code}' -b "$TEST_TMP/$1.jar" \
        --data-raw "{\"command\":\"$2\"}" "$URL/api/send"
}
files() { curl -s -m 5 -o /dev/null -w '%{http_code}' -b "$TEST_TMP/$1.jar" "$URL/api/files"; }
events() { curl -sN -m 1 -b "$TEST_TMP/$1.jar" "$URL/api/events"; }
check() { if [[ "$2" == 1 ]]; then pass_at "$1"; else fail_at "$1" "$3"; fi; }

browser A; browser B; browser R
send A "REGISTER alice pass123" >/dev/null
send A "LOGIN alice pass123" >/dev/null
sleep 0.3

ok=1
events A | grep -q '"user": "alice"' || ok=0
events B | grep -q '"user": null' || ok=0
check "WEB-1" "$ok" "browsers do not have separate logins"

ok=1
[[ "$(curl -s -o /dev/null -w '%{http_code}' "$URL/api/files")" == 401 ]] || ok=0
[[ "$(files A)" == 403 && "$(files B)" == 403 ]] || ok=0
send B "LOGIN admin adm1n-pass" >/dev/null; sleep 0.3
[[ "$(files B)" == 200 ]] || ok=0
send B "LOGOUT" >/dev/null; sleep 0.3
[[ "$(files B)" == 403 ]] || ok=0
check "WEB-2" "$ok" "log is not restricted to the admin login"

# Gửi dồn LOGIN đúng của user thường và LOGIN admin sai: không được thành admin.
send R "REGISTER mallory pass123" >/dev/null
ok=1
for _ in $(seq 1 15); do
    curl -s -m 5 -o /dev/null -b "$TEST_TMP/R.jar" \
        --data-raw '{"command":"LOGIN mallory pass123"}' "$URL/api/send" \
        --next -s -o /dev/null -b "$TEST_TMP/R.jar" \
        --data-raw '{"command":"LOGIN admin wrongpw"}' "$URL/api/send"
    [[ "$(files R)" == 403 ]] || ok=0
    send R "LOGOUT" >/dev/null
done
[[ "$(send R 'LIST_ROOMS\r\nLOGIN mallory pass123')" == 400 ]] || ok=0
check "WEB-3" "$ok" "a non-admin gained admin access"

ok=1
events A | grep -q 'pass123' && ok=0
grep -qE 'pass123|adm1n-pass' "$TEST_TMP/logs/server.log" && ok=0
check "WEB-4" "$ok" "password visible in console history or server log"

kill "$GATEWAY_PID" 2>/dev/null
wait "$GATEWAY_PID" 2>/dev/null
finish_suite
