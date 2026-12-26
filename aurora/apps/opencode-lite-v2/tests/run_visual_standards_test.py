#!/usr/bin/env python3
"""Exercise visual composition and clipping standards on the real frame."""
from __future__ import annotations

import json
import os
import socket
import subprocess
import tempfile
import time
from pathlib import Path

APP = Path(__file__).resolve().parents[1]
HOST = Path(os.environ.get("AURORA_LITE_TEST_HOST",
                          str(APP / "build" / "aurora-opencode-lite-v2-host.exe")))
SCENE = APP / "assets" / "lite.scene.json"


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def request(port: int, payload: dict) -> dict:
    with socket.create_connection(("127.0.0.1", port), timeout=10) as conn:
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


def audit(port: int, width: int, height: int) -> list:
    response = request(port, {"id": 1, "command": "layoutAudit",
                              "width": width, "height": height})
    if not response.get("ok"):
        raise RuntimeError(f"layout audit failed: {response}")
    return response.get("issues", [])


def main() -> int:
    port = free_port()
    state = Path(tempfile.mkdtemp(prefix="lite-visual-standards-"))
    (state / "settings.json").write_text(json.dumps({
        "baseUrl": "https://opencode.ai/zen/go/v1",
        "model": "deepseek-v4.1-flash",
        "apiKey": "test-key",
    }), encoding="utf-8")
    (state / "sessions.json").write_text(json.dumps({
        "activeId": "s1",
        "sessions": [{
            "id": "s1", "name": "Visual check",
            "updatedAt": "2026-12-10 10:41:33.780701",
            "messages": [],
        }],
    }), encoding="utf-8")
    env = dict(__import__("os").environ)
    env["AURORA_LITE_STATE_DIR"] = str(state)
    host = subprocess.Popen(
        [str(HOST), "--scene", str(SCENE), "--state-dir", str(state),
         "--no-single-instance", "--instance-group", "visual-standards",
         "--start-minimized", "--no-activate", "--embedded-controller", "--no-plugin",
         "--control-port", str(port), "--allow-termination"],
        cwd=str(APP), env=env, stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE, text=True)
    try:
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            try:
                if request(port, {"id": 0, "command": "ping"}).get("ok"):
                    break
            except OSError:
                time.sleep(0.05)
        else:
            raise RuntimeError("control port did not open")
        request(port, {"id": 9, "command": "restoreWindow"})
        time.sleep(0.4)
        for width, height in ((1180, 780), (980, 720)):
            issues = audit(port, width, height)
            if issues:
                raise RuntimeError(
                    f"layout clipping at {width}x{height}: {issues}")
        if host.poll() is not None:
            raise RuntimeError("host exited during visual audit")
        print("visual standards passed: no layout/clipping issues at "
              "1180x780 or 980x720")
        return 0
    finally:
        try:
            request(port, {"id": 99, "command": "close"})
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
        stderr = host.stderr.read()
        if stderr:
            print(stderr[-3000:], file=__import__("sys").stderr)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"visual standards test failed: {error}",
              file=__import__("sys").stderr)
        raise SystemExit(1)
