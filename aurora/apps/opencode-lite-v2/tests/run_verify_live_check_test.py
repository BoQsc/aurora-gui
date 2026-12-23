#!/usr/bin/env python3
"""Verify `python verify.py --live` works against an isolated live host."""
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
    port = free_port()
    state = Path(tempfile.mkdtemp(prefix="lite-verify-live-"))
    host = subprocess.Popen(
        [sys.executable, "-B", "tools/run_live.py",
         "--scene", str(SCENE), "--state-dir", str(state),
         "--control-port", str(port), "--",
         "--no-single-instance", "--instance-group", "verify-live-check",
         "--no-activate", "--start-minimized"],
        cwd=APP, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        wait_ready(port)
        env = dict(os.environ)
        env["AURORA_LITE_CONTROL_PORT"] = str(port)
        completed = subprocess.run(
            [sys.executable, "-B", "verify.py", "--live"],
            cwd=APP, env=env, capture_output=True, text=True, timeout=600)
        output = completed.stdout + completed.stderr
        if completed.returncode != 0:
            raise RuntimeError("verify --live failed:\n" + output[-2000:])
        if "Lite live check passed" not in output:
            raise RuntimeError("verify --live did not report success")
        if not request(port, {"id": 1, "command": "ping"}).get("ok"):
            raise RuntimeError("verify --live disturbed the live host")
        if host.poll() is not None:
            raise RuntimeError("live host exited during verify --live")
        request(port, {"id": 99, "command": "close"})
        if host.wait(timeout=15) != 0:
            raise RuntimeError("host did not close cleanly")
        print("verify live check passed against an isolated host on a custom "
              "control port")
        return 0
    finally:
        try:
            request(port, {"id": 98, "command": "close"}, timeout=5)
        except Exception:
            pass
        try:
            host.wait(timeout=5)
        except subprocess.TimeoutExpired:
            host.terminate()
            try:
                host.wait(timeout=3)
            except subprocess.TimeoutExpired:
                host.kill()


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"verify live check failed: {error}", file=sys.stderr)
        raise SystemExit(1)
