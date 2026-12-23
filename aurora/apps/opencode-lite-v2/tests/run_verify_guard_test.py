#!/usr/bin/env python3
"""Verify the release gate refuses to run while a Lite host window is open."""
from __future__ import annotations

import json
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

APP = Path(__file__).resolve().parents[1]
HOST = APP / "build" / "aurora-opencode-lite-v2-host.exe"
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
    if not HOST.is_file():
        raise RuntimeError(f"host not found: {HOST}")
    port = free_port()
    state = Path(tempfile.mkdtemp(prefix="lite-verify-guard-"))
    host = subprocess.Popen(
        [str(HOST), "--scene", str(SCENE), "--state-dir", str(state),
         "--no-single-instance", "--instance-group", "verify-guard",
         "--no-activate", "--start-minimized", "--embedded-controller",
         "--no-plugin", "--control-port", str(port),
         "--allow-termination"],
        cwd=APP, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        wait_ready(port)
        live_check = subprocess.run(
            [sys.executable, "-B", "tools/live_v2_check.py", "--port",
             str(port)], cwd=APP, capture_output=True, text=True, timeout=30)
        if live_check.returncode != 0:
            raise RuntimeError(
                "port-scoped live check failed: " +
                live_check.stdout + live_check.stderr)
        wrong = subprocess.run(
            [sys.executable, "-B", "tools/live_v2_check.py", "--port",
             str(free_port())], cwd=APP, capture_output=True, text=True,
            timeout=30)
        wrong_output = wrong.stdout + wrong.stderr
        if wrong.returncode == 0 or "control port" not in wrong_output:
            raise RuntimeError(
                f"wrong-port live check was not explicit: {wrong_output}")
        completed = subprocess.run(
            [sys.executable, "-B", "verify.py", "--full"],
            cwd=APP, capture_output=True, text=True, timeout=60)
        output = completed.stdout + completed.stderr
        if completed.returncode == 0:
            raise RuntimeError("verify.py --full did not refuse a running host")
        if "live Lite host is running" not in output:
            raise RuntimeError(f"unexpected --full refusal: {output[-1000:]}")
        if not request(port, {"id": 1, "command": "ping"}).get("ok"):
            raise RuntimeError("verify guard check disturbed the live host")
        print("verify guard passed: --full refuses while a live host is open "
              "and the host stays up")
        return 0
    finally:
        try:
            request(port, {"id": 99, "command": "close"}, timeout=5)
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
        print(f"verify guard failed: {error}", file=sys.stderr)
        raise SystemExit(1)
