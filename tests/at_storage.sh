#!/usr/bin/env bash
# Lưu trữ SQLite (ADR-11): lỗi ghi, crash và file hỏng.
set -u
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$DIR/lib.sh"

# Khóa CSDL từ tiến trình khác để mọi lệnh ghi của server thất bại
lock_db() {
    rm -f "$TEST_TMP/locked"
    python3 - "$TEST_TMP" <<'PY' &
import sqlite3, sys, time
db = sqlite3.connect(sys.argv[1] + "/data/bidding.db", isolation_level=None)
db.execute("BEGIN EXCLUSIVE")
open(sys.argv[1] + "/locked", "w").close()
time.sleep(60)
PY
    LOCK_PID=$!
    for _ in $(seq 1 60); do
        [[ -e "$TEST_TMP/locked" ]] && return 0
        sleep 0.05
    done
    return 1
}
unlock_db() { kill "$LOCK_PID"; wait "$LOCK_PID" 2>/dev/null; }
item1() { db_query "SELECT status, current_price, winner FROM items WHERE id = 1"; }

start_server || exit 1
client_open A
client_open B
login_as A alice pass123
login_as B bob pass123

# STO-1: không ghi được thì báo 500 và hoàn tác, id không bị nhảy
r=0
lock_db || r=1
client_send A 'CREATE_ROOM "Phong"'
expect_line A "^500 Internal error$" || r=1
unlock_db
client_send A 'CREATE_ROOM "Phong"'
expect_line A "^201 Room created 1$" || r=1
if (( r == 0 )); then pass_at "STO-1"; else fail_at "STO-1" "failed write was not rolled back"; fi

# STO-2: BID lúc CSDL bị khóa vẫn hợp lệ, được ghi bù ở lần lưu kế tiếp
r=0
client_send A 'ADD_ITEM "Binh" "" 100000 900000'
expect_line A "^201 Item added 1$" || r=1
client_send B 'JOIN_ROOM 1'
expect_line B "^200 Joined room 1" || r=1
expect_line B "AUCTION_START 1 " || r=1
lock_db || r=1
client_send B 'BID 1 150000'
expect_line B "^200 Bid accepted$" || r=1
unlock_db
[[ "$(item1)" == "ON_AUCTION|100000|" ]] || r=1
client_send A 'ADD_ITEM "Lo" "" 100000 900000'
expect_line B "NEW_BID 1 bob 150000" || r=1
expect_line B "ITEM_ADDED 2 " || r=1
[[ "$(item1)" == "ON_AUCTION|150000|bob" ]] || r=1
if (( r == 0 )); then pass_at "STO-2"; else fail_at "STO-2" "bid was not saved after the lock ended"; fi

# STO-3: kill -9 không mất giá đã chấp nhận
r=0
client_send B 'BID 1 200000'
expect_line B "^200 Bid accepted$" || r=1
kill -9 "$SERVER_PID"
client_close A
client_close B
restart_server || r=1
[[ "$(item1)" == "ON_AUCTION|200000|bob" ]] || r=1
if (( r == 0 )); then pass_at "STO-3"; else fail_at "STO-3" "accepted bid lost after kill -9"; fi

# STO-4: CSDL hỏng thì server từ chối chạy và không đụng vào file
r=0
kill "$SERVER_PID"; wait "$SERVER_PID" 2>/dev/null
rm -f "$TEST_TMP/data/bidding.db-journal"
yes "not a database" | head -n 500 >"$TEST_TMP/data/bidding.db"
before="$(cksum <"$TEST_TMP/data/bidding.db")"
( cd "$TEST_TMP" && timeout 3 "$SERVER_BIN" "$PORT" >"$TEST_TMP/bad.out" 2>&1 )
(( $? == 1 )) || r=1
grep -q "Cannot load data/bidding.db" "$TEST_TMP/bad.out" || r=1
[[ "$(cksum <"$TEST_TMP/data/bidding.db")" == "$before" ]] || r=1
if (( r == 0 )); then pass_at "STO-4"; else fail_at "STO-4" "server started on a corrupt database"; fi

finish_suite
