#!/usr/bin/env python3
"""
Web gateway for the LTM TCP bidding platform.
Bridges browsers (HTTP + SSE) to the C TCP server. Each browser gets its own
session cookie and its own TCP connection, so one browser is one logged-in user.
"""
import json
import os
import queue
import re
import secrets
import socket
import sys
import threading
import time
from collections import deque
from http.cookies import CookieError, SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

ROOT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STATIC_INDEX = os.path.join(os.path.dirname(os.path.abspath(__file__)), "index.html")
TCP_HOST = os.environ.get("TCP_HOST", "127.0.0.1")
TCP_PORT = int(os.environ.get("TCP_PORT", "5500"))
WEB_PORT = int(os.environ.get("WEB_PORT", "8080"))
ADMIN_USER = os.environ.get("ADMIN_USER", "admin")
ADMIN_PASSWORD = os.environ.get("ADMIN_PASSWORD", "")

SESSION_COOKIE = "bp_session"
SESSION_IDLE_SEC = 300  # log the user out this long after their last tab closes
HISTORY_MAX = 250
MAX_BODY = 64 * 1024

USERNAME_RE = re.compile(r"[A-Za-z0-9_]{3,32}")
PASSWORD_RE = re.compile(r"[!#-~]{4,64}")
LOGIN_RE = re.compile(r" *LOGIN +([A-Za-z0-9_]{3,32}) +[!#-~]+ *")
CREDENTIAL_RE = re.compile(r"^(\s*\"?(?:LOGIN|REGISTER)\"?\s+\S+\s+).+$", re.IGNORECASE)
CONTROL_RE = re.compile(r"[\x00-\x1f\x7f]")
ROOM_ENTER_RE = re.compile(r"(?:201 Room created|200 Joined room) (\d+)")

# name -> (chunks, number of replies the server will send)
STREAM_TESTS = {
    "fragmented": (["LIST_", "ROOMS\r\n"], 1),
    "sticky": (["LIST_ROOMS\r\nLIST_ITEMS\r\n"], 2),
    "oversize": (["A" * 4200 + "\r\n"], 1),
}


class ServerUnavailable(Exception):
    pass


def mask_password(line: str) -> str:
    return CREDENTIAL_RE.sub(r"\1******", line)


def close_socket(s):
    # shutdown() is needed: close() alone does not send FIN while the reader
    # thread is blocked in recv(), so the server would keep the user logged in.
    try:
        s.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass
    s.close()


def tcp_request(line: str) -> str:
    """Send one command on a short-lived connection and return the reply line."""
    try:
        with socket.create_connection((TCP_HOST, TCP_PORT), timeout=3) as s:
            s.sendall((line + "\r\n").encode("ascii"))
            with s.makefile("r", encoding="utf-8", newline="\n") as f:
                reply = f.readline().rstrip("\r\n")
    except OSError as e:
        raise ServerUnavailable(str(e)) from e
    if not reply or reply.startswith("5"):
        raise ServerUnavailable(reply or "no reply")
    return reply


ADMIN_LOCK = threading.Lock()
ADMIN_READY = False


def ensure_admin_account():
    """Reserve ADMIN_USER so nobody can claim it through public REGISTER."""
    global ADMIN_READY
    with ADMIN_LOCK:
        if ADMIN_READY:
            return
        password = ADMIN_PASSWORD or secrets.token_hex(8)
        reply = tcp_request(f"REGISTER {ADMIN_USER} {password}")
        if reply.startswith("201 "):
            shown = "from ADMIN_PASSWORD" if ADMIN_PASSWORD else password
            print(f"Created admin account '{ADMIN_USER}', password: {shown}", flush=True)
        elif reply.startswith("409 "):
            print(f"Admin account '{ADMIN_USER}' already exists; use its existing password", flush=True)
        else:
            raise ServerUnavailable(reply)
        ADMIN_READY = True


class BrowserSession:
    def __init__(self):
        self.lock = threading.RLock()
        self.sock = None
        self.user = None
        self.room_id = None
        # One entry per request still waiting for its reply: the username for a
        # LOGIN, else None. The server answers in order, so a reply always belongs
        # to the oldest entry. Admin rights depend on this pairing.
        self.pending = deque()
        self.subscribers = []
        self.history = []
        self.last_seen = time.time()

    def state(self) -> dict:
        return {
            "kind": "STATE",
            "connected": self.sock is not None,
            "user": self.user,
            "admin": self.is_admin(),
            "room_id": self.room_id,
            "tcp_target": f"{TCP_HOST}:{TCP_PORT}",
        }

    def is_admin(self) -> bool:
        return ADMIN_READY and self.user == ADMIN_USER

    def _broadcast(self, ev: dict):
        for q in self.subscribers:
            q.put(ev)

    def _emit(self, kind: str, text: str):
        ev = {"ts": time.strftime("%H:%M:%S"), "kind": kind, "text": text}
        self.history = (self.history + [ev])[-HISTORY_MAX:]
        self._broadcast(ev)

    def subscribe(self) -> queue.Queue:
        q = queue.Queue()
        with self.lock:
            q.put({"kind": "HISTORY", "events": self.history})
            q.put(self.state())
            self.subscribers.append(q)
        return q

    def unsubscribe(self, q):
        with self.lock:
            self.subscribers.remove(q)
            self.last_seen = time.time()

    def _connect(self):
        try:
            s = socket.create_connection((TCP_HOST, TCP_PORT), timeout=3)
        except OSError as e:
            raise ServerUnavailable(str(e)) from e
        s.settimeout(None)
        self.sock = s
        self.pending.clear()
        self._emit("SYS", f"Connected to TCP server {TCP_HOST}:{TCP_PORT}")
        threading.Thread(target=self._reader_loop, args=(s,), daemon=True).start()

    def _drop(self, reason: str):
        if self.sock is None:
            return
        close_socket(self.sock)
        self.sock = None
        self.user = None
        self.room_id = None
        self.pending.clear()
        self._emit("SYS", reason)
        self._broadcast(self.state())

    def disconnect(self):
        with self.lock:
            self._drop("Disconnected from TCP server")

    def _send(self, data: bytes):
        try:
            self.sock.sendall(data)
        except OSError as e:
            self._drop(f"Send error: {e}")
            raise ServerUnavailable(str(e)) from e

    def send_line(self, line: str):
        """line must be non-blank and free of control characters: exactly one reply."""
        ensure_admin_account()
        with self.lock:
            if self.sock is None:
                self._connect()
            m = LOGIN_RE.fullmatch(line)
            self.pending.append(m.group(1) if m else None)
            self._send((line + "\r\n").encode("utf-8"))
            self._emit("TX", mask_password(line))

    def run_stream_test(self, name: str):
        chunks, replies = STREAM_TESTS[name]
        with self.lock:  # held throughout so no other command lands between chunks
            if self.sock is None:
                self._connect()
            self.pending.extend([None] * replies)
            for i, chunk in enumerate(chunks):
                if i:
                    time.sleep(0.25)
                self._send(chunk.encode("ascii"))
                shown = chunk.replace("\r", "\\r").replace("\n", "\\n")
                if len(shown) > 80:
                    shown = shown[:80] + "..."
                self._emit("TX", f"[{i + 1}/{len(chunks)}, {len(chunk)}B] {shown}")

    def _on_line(self, text: str):
        if text.startswith("NOTIFY "):
            self._emit("NOTIFY", text)
            return
        login_user = self.pending.popleft() if self.pending else None
        before = (self.user, self.room_id)
        if text == "200 Login successful":
            self.user = login_user or "?"
        elif text == "200 Logged out":
            self.user = None
            self.room_id = None
        elif text.startswith("200 Left room "):
            self.room_id = None
        else:
            m = ROOM_ENTER_RE.match(text)
            if m:
                self.room_id = m.group(1)
        self._emit("RX", text)
        if self.user is None and before[0] is not None:
            self.history = []  # the next user of this browser must not see it
        if (self.user, self.room_id) != before:
            self._broadcast(self.state())

    def _reader_loop(self, s: socket.socket):
        buf = b""
        while True:
            try:
                chunk = s.recv(4096)
            except OSError:
                chunk = b""
            with self.lock:
                if self.sock is not s:
                    return
                if not chunk:
                    self._drop("TCP connection closed by server")
                    return
                buf += chunk
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    self._on_line(line.rstrip(b"\r").decode("utf-8", errors="replace"))


SESSIONS = {}
SESSIONS_LOCK = threading.Lock()


def reap_sessions():
    while True:
        time.sleep(30)
        limit = time.time() - SESSION_IDLE_SEC
        with SESSIONS_LOCK:
            idle = [k for k, s in SESSIONS.items() if not s.subscribers and s.last_seen < limit]
            dead = [SESSIONS.pop(k) for k in idle]
        for s in dead:
            s.disconnect()


def read_text_file(rel_path: str, tail_lines: int) -> str:
    try:
        with open(os.path.join(ROOT_DIR, rel_path), encoding="utf-8", errors="replace") as f:
            return "".join(deque(f, maxlen=tail_lines))
    except FileNotFoundError:
        return ""
    except OSError as e:
        return f"Error reading {rel_path}: {e}"


class GatewayHandler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return

    def _session(self):
        try:
            morsel = SimpleCookie(self.headers.get("Cookie", "")).get(SESSION_COOKIE)
        except CookieError:
            return None
        with SESSIONS_LOCK:
            sess = SESSIONS.get(morsel.value) if morsel else None
            if sess:
                sess.last_seen = time.time()
            return sess

    def _send_json(self, code: int, payload: dict):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _send_index(self):
        with open(STATIC_INDEX, "rb") as f:
            data = f.read()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        if self._session() is None:
            sid = secrets.token_urlsafe(32)
            with SESSIONS_LOCK:
                SESSIONS[sid] = BrowserSession()
            self.send_header("Set-Cookie", f"{SESSION_COOKIE}={sid}; Path=/; HttpOnly; SameSite=Strict")
        self.end_headers()
        self.wfile.write(data)

    def _stream_events(self, sess: BrowserSession):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        q = sess.subscribe()
        try:
            while True:
                try:
                    msg = f"data: {json.dumps(q.get(timeout=10), ensure_ascii=False)}\n\n"
                except queue.Empty:
                    msg = ": keepalive\n\n"
                self.wfile.write(msg.encode("utf-8"))
                self.wfile.flush()
        except OSError:
            pass
        finally:
            sess.unsubscribe(q)

    def do_GET(self):
        path = urlparse(self.path).path
        if path in ("/", "/index.html"):
            self._send_index()
            return
        sess = self._session()
        if sess is None:
            self._send_json(401, {"error": "No session"})
        elif path == "/api/events":
            self._stream_events(sess)
        elif path == "/api/files":
            if not sess.is_admin():
                self._send_json(403, {"error": "Admin only"})
                return
            self._send_json(200, {
                "accounts": read_text_file("data/accounts.txt", 100),
                "rooms": read_text_file("data/rooms.txt", 100),
                "items": read_text_file("data/items.txt", 100),
                "log": read_text_file("logs/server.log", 120),
            })
        else:
            self._send_json(404, {"error": "Not found"})

    def do_POST(self):
        path = urlparse(self.path).path
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 <= length <= MAX_BODY:
                raise ValueError
            body = json.loads(self.rfile.read(length) or b"{}")
            if not isinstance(body, dict):
                raise ValueError
        except ValueError:
            self._send_json(400, {"error": "Invalid request body"})
            return
        sess = self._session()
        if sess is None:
            self._send_json(401, {"error": "No session"})
            return

        try:
            if path == "/api/send":
                line = body.get("command")
                if not isinstance(line, str) or not line.strip() or CONTROL_RE.search(line):
                    self._send_json(400, {"error": "Command must be one non-empty line"})
                    return
                sess.send_line(line)
            elif path == "/api/stream_test":
                name = body.get("name")
                if not isinstance(name, str) or name not in STREAM_TESTS:
                    self._send_json(400, {"error": "Unknown test"})
                    return
                sess.run_stream_test(name)
            elif path == "/api/disconnect":
                sess.disconnect()
            else:
                self._send_json(404, {"error": "Not found"})
                return
        except ServerUnavailable as e:
            self._send_json(502, {"error": f"TCP server unavailable: {e}"})
            return
        self._send_json(200, {"ok": True})


def main():
    if not USERNAME_RE.fullmatch(ADMIN_USER):
        sys.exit("ADMIN_USER must be 3-32 characters from [A-Za-z0-9_]")
    if ADMIN_PASSWORD and not PASSWORD_RE.fullmatch(ADMIN_PASSWORD):
        sys.exit('ADMIN_PASSWORD must be 4-64 printable characters, no spaces or "')
    try:
        ensure_admin_account()
    except ServerUnavailable as e:
        print(f"Warning: TCP server not reachable yet: {e}", flush=True)
    threading.Thread(target=reap_sessions, daemon=True).start()
    httpd = ThreadingHTTPServer(("0.0.0.0", WEB_PORT), GatewayHandler)
    print(f"Web gateway running at http://localhost:{WEB_PORT} -> TCP {TCP_HOST}:{TCP_PORT}", flush=True)
    httpd.serve_forever()


if __name__ == "__main__":
    main()
