#!/usr/bin/env bash
# Kiểm thử web gateway: mỗi trình duyệt một phiên, chỉ admin xem được log.
set -u
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$DIR/lib.sh"

start_server || exit 1
cp -r "$ROOT_DIR/web" "$TEST_TMP/web"
WEB_PORT=$((30000 + RANDOM % 2000))
URL="http://127.0.0.1:$WEB_PORT"
TRUST_PROXY=1 TCP_PORT="$PORT" WEB_PORT="$WEB_PORT" ADMIN_USER=admin ADMIN_PASSWORD=adm1n-pass \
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

# Nhật ký đấu giá: món đã bán và trạng thái phòng, chỉ cho người đã đăng nhập.
results() { curl -s -m 5 -b "$TEST_TMP/$1.jar" "$URL/api/results"; }
browser S
ok=1
results S | grep -q 'Login required' || ok=0
send S 'REGISTER seller pass123' >/dev/null; send S 'LOGIN seller pass123' >/dev/null
send S 'CREATE_ROOM \"Phong 1\"' >/dev/null; sleep 0.2
send S 'ADD_ITEM \"Binh gom\" \"\" 100000 300000' >/dev/null
send S 'ADD_ITEM \"Tranh\" \"\" 200000 900000' >/dev/null
send A 'JOIN_ROOM 1' >/dev/null; send A 'BUY_NOW 1' >/dev/null; send A 'BID 2 210000' >/dev/null
sleep 0.3
R="$(results S)"
grep -qE '"time": "[0-9]{4}-[^"]+", "room": "Phong 1", "name": "Binh gom", "winner": "alice", "price": "300000"' <<<"$R" || ok=0
grep -q '"live": {"name": "Tranh", "price": "210000", "winner": "alice"}, "pending": 0, "sold": 1' <<<"$R" || ok=0
check "WEB-9" "$ok" "auction log is wrong or public"

# Giới hạn đăng nhập theo IP do proxy ghi (mục cuối), IP giả ở đầu bị bỏ qua.
try_login() {
    curl -s -m 5 -o /dev/null -w '%{http_code}' -b "$TEST_TMP/L.jar" -H "X-Forwarded-For: $1" \
        --data-raw "{\"command\":\"$2\"}" "$URL/api/send"
}
browser L
ok=1
for i in $(seq 1 30); do
    [[ "$(try_login "1.1.1.$i, 9.9.9.9" 'LOGIN alice wrongpw')" == 200 ]] || ok=0
done
[[ "$(try_login 9.9.9.9 'LOGIN alice wrongpw')" == 429 ]] || ok=0
[[ "$(try_login 9.9.9.9 '\"LOGIN\" alice wrongpw')" == 429 ]] || ok=0
[[ "$(try_login 9.9.9.9 'LOGIN \"alice\" wrongpw')" == 429 ]] || ok=0
[[ "$(try_login 9.9.9.9 'LOGIN mallory wrongpw')" == 200 ]] || ok=0
[[ "$(try_login 9.9.9.9 'LIST_ROOMS')" == 200 ]] || ok=0
[[ "$(try_login 8.8.8.8 'LOGIN alice wrongpw')" == 200 ]] || ok=0
check "WEB-5" "$ok" "login attempts are not limited per client IP"

ok=1
curl -s -D - -o /dev/null -H 'X-Forwarded-Proto: https' "$URL/" | grep -qi '^set-cookie:.*; Secure' || ok=0
curl -s -D - -o /dev/null "$URL/" | grep -qi '^set-cookie:.*; Secure' && ok=0
check "WEB-6" "$ok" "cookie is not Secure behind HTTPS"

# Tràn phiên: gateway vẫn phục vụ và người đang đăng nhập (A) không bị đẩy ra.
seq 1 320 | xargs -P 8 -I{} curl -s -m 5 -o /dev/null "$URL/"
ok=1
browser F
[[ "$(send F LIST_ROOMS)" == 200 && "$(send A LIST_ROOMS)" == 200 ]] || ok=0
check "WEB-7" "$ok" "session flood locked users out"

# Mặc định không tin X-Forwarded-For: đổi IP giả không né được giới hạn.
UPORT=$((WEB_PORT + 2000))
TCP_PORT="$PORT" WEB_PORT="$UPORT" python3 "$TEST_TMP/web/gateway.py" >"$TEST_TMP/gateway2.out" 2>&1 &
UNTRUSTED_PID=$!
trap 'kill "$GATEWAY_PID" "$UNTRUSTED_PID" 2>/dev/null' EXIT
URL="http://127.0.0.1:$UPORT"
for _ in $(seq 1 60); do
    curl -s -o /dev/null "$URL/" && break
    sleep 0.1
done
browser L
for i in $(seq 1 30); do try_login "7.7.7.$i" 'LOGIN alice wrongpw' >/dev/null; done
ok=1
[[ "$(try_login 6.6.6.6 'LOGIN alice wrongpw')" == 429 ]] || ok=0
[[ "$(try_login 6.6.6.6 'LOGIN mallory wrongpw')" == 200 ]] || ok=0
check "WEB-8" "$ok" "forged X-Forwarded-For bypasses the login limit"
kill "$UNTRUSTED_PID" 2>/dev/null
wait "$UNTRUSTED_PID" 2>/dev/null

kill "$GATEWAY_PID" 2>/dev/null
wait "$GATEWAY_PID" 2>/dev/null
finish_suite
