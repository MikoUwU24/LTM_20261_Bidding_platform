# 04 — Storage & Log Specification

> **Phụ thuộc:** ADR-06, ADR-10, ADR-11. Chỉ `server/storage.c` gọi SQLite; câu SQL của mỗi bảng nằm trong module tương ứng.

---

## 1. Quy tắc chung

- Thư mục `data/` và `logs/` phải tồn tại (Makefile tạo bằng `mkdir -p`); server kiểm tra bằng `access()` lúc khởi động.
- Dữ liệu nằm trong một file SQLite `data/bidding.db`; server tự tạo file và bảng nếu chưa có.
- Không mở hoặc không nạp được CSDL → log `ERROR`, in lỗi ra `stderr`, thoát với mã 1. Không chạy với dữ liệu rỗng.
- Dòng có giá trị không hợp lệ → bỏ qua, log `WARN` kèm id. Dòng đó **vẫn nằm trong CSDL** và id của nó không được cấp lại.
- Ghi: chỉ dòng thay đổi, trong một transaction. Dữ liệu luôn truyền qua tham số `?`, không ghép vào chuỗi SQL.
- Tiến trình khác (web gateway) chỉ được mở CSDL ở chế độ chỉ đọc (`mode=ro`).

## 2. Các bảng

### 2.1 `accounts` — module `account`

| Cột | Kiểu | Ghi chú |
|---|---|---|
| `username` | TEXT, khóa chính | |
| `salt` | TEXT | 16 ký tự hex |
| `hash` | TEXT | 16 ký tự hex |

Hash: `h = 0xcbf29ce484222325`; lặp `HASH_ROUNDS` lần: với mỗi byte `b` của chuỗi `salt + password`: `h ^= b; h *= 0x100000001b3` (tràn `uint64_t` theo modulo). In `%016llx`. (Vòng sau tiếp tục từ `h` của vòng trước.)

### 2.2 `rooms` — module `room`

| Cột | Kiểu | Ghi chú |
|---|---|---|
| `id` | INTEGER, khóa chính | |
| `owner` | TEXT | username chủ phòng |
| `name` | TEXT | |

Trạng thái bộ đếm (`deadline`, `countdown_stage`, `current_item_id`) **không** lưu; dựng lại từ bảng `items` (ADR-10).

### 2.3 `items` — module `item`

| Cột | Kiểu | Ghi chú |
|---|---|---|
| `id` | INTEGER, khóa chính | |
| `room_id` | INTEGER | tham chiếu `rooms(id)` |
| `status` | TEXT | `PENDING`, `ON_AUCTION`, `SOLD`, `UNSOLD` hoặc `REMOVED` |
| `start_price`, `buy_now_price`, `current_price` | INTEGER | đồng |
| `winner` | TEXT | rỗng = chưa ai đặt |
| `name`, `description` | TEXT | |

- Vật phẩm `REMOVED`/`SOLD`/`UNSOLD` vẫn giữ trong CSDL (lịch sử); `MAX_ITEMS` tính cả chúng.
- Khi nạp: bỏ qua vật phẩm có phòng không nạp được (log `WARN`); nếu một phòng có > 1 `ON_AUCTION` → giữ id nhỏ nhất, các cái khác về `PENDING` (log `WARN`).

## 3. Log hoạt động — `logs/server.log`

### 3.1 Định dạng
```
[YYYY-MM-DD HH:MM:SS] [LEVEL] <subject> <ACTION> [args] [OK|REJECT(<code>)]
```
- `LEVEL` in đủ 5 ký tự: `INFO `, `WARN `, `ERROR`.
- `subject`: `session_subject(s)` (username nếu đã đăng nhập, ngược lại `ip:port`); sự kiện hệ thống dùng `server` hoặc `room=<id>`.
- Lệnh `OK` → `INFO`; `REJECT(4xx)` → `WARN`; `500` → `ERROR`.
- Mở chế độ `"a"`, `fflush` sau mỗi dòng.

### 3.2 Danh mục sự kiện bắt buộc

| ACTION | Level | Ví dụ |
|---|---|---|
| `START` / `STOP` | INFO | `[..] [INFO ] server START port=5500` |
| `CONNECT` | INFO | `[..] [INFO ] 127.0.0.1:52344 CONNECT` |
| `DISCONNECT` | INFO | `[..] [INFO ] alice DISCONNECT peer closed` |
| `BUSY` | WARN | `[..] [WARN ] 127.0.0.1:52399 BUSY REJECT(503)` |
| `LINE_TOO_LONG` | WARN | `[..] [WARN ] 127.0.0.1:52344 LINE_TOO_LONG REJECT(400)` |
| `<COMMAND>` | INFO/WARN | `[..] [INFO ] alice BID 12 600000 OK` · `[..] [WARN ] bob BID 12 605000 REJECT(422)` |
| `REGISTER`/`LOGIN` | INFO/WARN | `[..] [INFO ] 127.0.0.1:52344 LOGIN alice OK` (không bao giờ có mật khẩu) |
| `AUCTION_START` | INFO | `[..] [INFO ] room=1 AUCTION_START item=12` |
| `COUNTDOWN` | INFO | `[..] [INFO ] room=1 COUNTDOWN item=12 stage=2 price=600000` |
| `SOLD` / `UNSOLD` | INFO | `[..] [INFO ] room=1 SOLD item=12 to=carol price=600000` |
| `STORAGE` | ERROR | `[..] [ERROR] server STORAGE write items failed: database or disk is full` |
| `IO` | ERROR | `[..] [ERROR] alice IO recv: Connection reset by peer` |
