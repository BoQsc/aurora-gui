#!/usr/bin/env python3
"""Run verify.py against a disposable isolated live host.

Launches one minimized, no-activate Lite host with its own instance group,
state directory, and a free control port, runs verify.py with
AURORA_LITE_CONTROL_PORT pointing at it, and always closes the host through
the control `close` command. Arguments are forwarded to verify.py:

    python -B tools/verify_isolated.py -- --dev
    python -B tools/verify_isolated.py -- --live
"""
from __future__ import annotations

import json
import os
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

APP = Path(__file__).resolve().parents[1]
SCENE = APP / "assets" / "lite.scene.json"


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def request(port: int, payload: dict, timeout: float = 10.0) -> dict:
    with socket.create_connection(("127.0.0.1", port), timeout=timeout) as conn:
        conn.sendall((json.dumps(payload) + "\n").encode())
        buffer = b""
        for line in conn.makefile("rb"):
            buffer += line
            while b"\n" in buffer:
                raw, buffer = buffer.split(b"\n", 1)
                text = raw.decode(errors="replace")
                if text.startswith("EVENT "):
                    continue
                if text.startswith("RESPONSE "):
                    return json.loads(text[9:])
                if text:
                    return json.loads(text)
    raise RuntimeError("host closed the control connection")


def wait_ready(port: int, timeout: float = 20.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            if request(port, {"id": 0, "command": "ping"}).get("ok"):
                return
        except OSError:
            pass
        time.sleep(0.05)
    raise RuntimeError("host control port did not open")


def main() -> int:
    extra = sys.argv[1:]
    if extra and extra[0] == "--":
        extra = extra[1:]
    if extra in (["-h"], ["--help"]):
        print(__doc__)
        return 0
    port = free_port()
    state = Path(tempfile.mkdtemp(prefix="lite-verify-isolated-"))
    host = subprocess.Popen(
        [sys.executable, "-B", "tools/run_live.py",
         "--scene", str(SCENE), "--state-dir", str(state),
         "--control-port", str(port), "--",
         "--no-single-instance", "--instance-group", "verify-isolated",
         "--no-activate", "--start-minimized"],
        cwd=APP, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        wait_ready(port)
        env = dict(os.environ)
        env["AURORA_LITE_CONTROL_PORT"] = str(port)
        print(f"[verify-isolated] host on control port {port}; running "
              f"verify.py {' '.join(extra) or '(default)'}", flush=True)
        completed = subprocess.run(
            [sys.executable, "-B", "verify.py", *extra], cwd=APP, env=env)
        if host.poll() is not None:
            print("[verify-isolated] host exited before verification ended",
                  file=sys.stderr, flush=True)
            return completed.returncode or 1
        return completed.returncode
    finally:
        try:
            request(port, {"id": 99, "command": "close"}, timeout=5)
        except Exception:
            pass
        try:
            host.wait(timeout=10)
        except subprocess.TimeoutExpired:
            host.terminate()
            try:
                host.wait(timeout=5)
            except subprocess.TimeoutExpired:
                host.kill()


if __name__ == "__main__":
    raise SystemExit(main())
