#!/usr/bin/env python3
"""CLI for the BLE proxy queue (ble_proxy.py).

Usage:
  t_embed_queue.py enqueue "<cmd>"   # print the new job id
  t_embed_queue.py wait <id>         # poll until done/error, print output
  t_embed_queue.py status <id>       # print job JSON
"""
import json
import os
import sys
import time
import urllib.error
import urllib.request

BASE = os.environ.get("BLE_PROXY_URL", "http://127.0.0.1:9191")
TOKEN = open(os.path.expanduser("~/.hermes/ble_proxy_token")).read().strip()


def call(method, path, body=None):
    req = urllib.request.Request(BASE + path, method=method)
    req.add_header("X-Proxy-Token", TOKEN)
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, data=data) as resp:
            return json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as e:
        raise SystemExit(f"HTTP {e.code}: {e.read().decode(errors='replace')}")


def main():
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    cmd = sys.argv[1]
    if cmd == "enqueue" and len(sys.argv) == 3:
        print(call("POST", "/cmd", {"cmd": sys.argv[2]})["id"])
    elif cmd == "status" and len(sys.argv) == 3:
        print(json.dumps(call("GET", f"/status/{sys.argv[2]}"), indent=2))
    elif cmd == "wait" and len(sys.argv) == 3:
        jid = sys.argv[2]
        while True:
            job = call("GET", f"/status/{jid}")
            if job["state"] in ("done", "error"):
                print(job["output"], end="")
                if not job["output"].endswith("\n"):
                    print()
                print(f"[{job['state']}]", file=sys.stderr)
                return 0 if job["state"] == "done" else 1
            time.sleep(2)
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    raise SystemExit(main())
