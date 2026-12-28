#!/usr/bin/env python3
"""BLE proxy queue server (T-Embed via iPhone BLEProxy app).

HTTP API (auth: X-Proxy-Token header, token in ~/.hermes/ble_proxy_token):
  POST /cmd     {"cmd": "..."}          -> enqueue job, {"id": n}
  GET  /next                           -> claim oldest pending job {"id","cmd"} (204 if none)
  POST /result  {"id": n, "output": "", "ok": true} -> mark done/error
  GET  /status/<id>                    -> job state
  GET  /pending                        -> pending + claimed jobs

Jobs live in ~/.hermes/ble_proxy_queue.db. Listens on 127.0.0.1:9191
(Cloudflare tunnel ble.judasset.com.br -> http://localhost:9191).
"""
import json
import os
import sqlite3
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlparse

DB_PATH = os.path.expanduser("~/.hermes/ble_proxy_queue.db")
TOKEN_PATH = os.path.expanduser("~/.hermes/ble_proxy_token")
HOST, PORT = "127.0.0.1", 9191
STALE_CLAIMED_S = 120  # release claimed jobs older than this back to pending

db_lock = threading.Lock()


def load_token():
    try:
        with open(TOKEN_PATH) as f:
            return f.read().strip()
    except OSError:
        return ""


def db():
    conn = sqlite3.connect(DB_PATH, timeout=10)
    conn.row_factory = sqlite3.Row
    return conn


def init_db():
    with db_lock, db() as conn:
        conn.execute(
            """CREATE TABLE IF NOT EXISTS jobs (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                cmd TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'pending',
                output TEXT DEFAULT '', created REAL NOT NULL, updated REAL NOT NULL)"""
        )


def job_row(row):
    return {
        "id": row["id"],
        "cmd": row["cmd"],
        "state": row["state"],
        "output": row["output"] or "",
        "created": row["created"],
        "updated": row["updated"],
    }


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # keep stdout quiet
        pass

    def _send(self, code, payload=None):
        body = b"" if payload is None else json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if body:
            self.wfile.write(body)

    def _authorized(self):
        return self.headers.get("X-Proxy-Token", "") == load_token()

    def _read_json(self):
        try:
            return json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
        except (ValueError, OSError):
            return {}

    def do_GET(self):
        path = urlparse(self.path).path
        if path == "/health":
            return self._send(200, {"ok": True})
        if not self._authorized():
            return self._send(401, {"error": "unauthorized"})
        if path == "/next":
            now = time.time()
            with db_lock, db() as conn:
                conn.execute(
                    "UPDATE jobs SET state='pending', updated=? "
                    "WHERE state='claimed' AND updated < ?",
                    (now, now - STALE_CLAIMED_S),
                )
                row = conn.execute(
                    "SELECT * FROM jobs WHERE state='pending' ORDER BY id ASC LIMIT 1"
                ).fetchone()
                if row is None:
                    return self._send(204)
                conn.execute("UPDATE jobs SET state='claimed', updated=? WHERE id=?", (now, row["id"]))
            return self._send(200, {"id": row["id"], "cmd": row["cmd"]})
        if path == "/pending":
            with db_lock, db() as conn:
                rows = conn.execute(
                    "SELECT * FROM jobs WHERE state IN ('pending', 'claimed') ORDER BY id ASC"
                ).fetchall()
            return self._send(200, {"jobs": [job_row(r) for r in rows]})
        if path.startswith("/status/"):
            try:
                jid = int(unquote(path[len("/status/"):]))
            except ValueError:
                return self._send(400, {"error": "bad id"})
            with db_lock, db() as conn:
                row = conn.execute("SELECT * FROM jobs WHERE id=?", (jid,)).fetchone()
            if row is None:
                return self._send(404, {"error": "not found"})
            return self._send(200, job_row(row))
        return self._send(404, {"error": "not found"})

    def do_POST(self):
        path = urlparse(self.path).path
        if not self._authorized():
            return self._send(401, {"error": "unauthorized"})
        body = self._read_json()
        if path == "/cmd":
            cmd = (body.get("cmd") or "").strip()
            if not cmd:
                return self._send(400, {"error": "cmd required"})
            now = time.time()
            with db_lock, db() as conn:
                cur = conn.execute(
                    "INSERT INTO jobs (cmd, state, output, created, updated) "
                    "VALUES (?, 'pending', '', ?, ?)",
                    (cmd, now, now),
                )
                jid = cur.lastrowid
            return self._send(201, {"id": jid, "cmd": cmd, "state": "pending"})
        if path == "/result":
            try:
                jid = int(body["id"])
            except (KeyError, TypeError, ValueError):
                return self._send(400, {"error": "id required"})
            with db_lock, db() as conn:
                row = conn.execute("SELECT id FROM jobs WHERE id=?", (jid,)).fetchone()
                if row is None:
                    return self._send(404, {"error": "not found"})
                conn.execute(
                    "UPDATE jobs SET state=?, output=?, updated=? WHERE id=?",
                    ("done" if body.get("ok") else "error", body.get("output", ""), time.time(), jid),
                )
            return self._send(200, {"ok": True})
        return self._send(404, {"error": "not found"})


if __name__ == "__main__":
    init_db()
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
