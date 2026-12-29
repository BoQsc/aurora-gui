#!/usr/bin/env python3
"""Hover real Lite controls and enforce pointer/cursor standards."""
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
ARROW = 0
HAND = 1
TEXT = 2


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


def move(port: int, x: int, y: int) -> int:
    response = request(port, {"id": 1, "command": "uiMove", "x": x, "y": y})
    if not response.get("ok"):
        raise RuntimeError(f"uiMove failed: {response}")
    time.sleep(0.06)
    status = request(port, {"id": 2, "command": "status"})
    return int(status.get("cursor", -1))


def require_cursor(port: int, name: str, x: int, y: int, expected: int) -> None:
    deadline = time.monotonic() + 5.0
    actual = -1
    while time.monotonic() < deadline:
        actual = move(port, x, y)
        if actual == expected:
            return
        time.sleep(0.05)
    raise RuntimeError(
        f"{name}: expected cursor {expected}, got {actual} at ({x},{y})")


def bounds(port: int, node: str) -> dict:
    return request(port, {"id": 3, "command": "getBounds",
                          "node": node}).get("rect", {})


def wait_module(port: int, node: str) -> None:
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        response = request(port, {"id": 4, "command": "moduleState",
                                  "node": node})
        if response.get("generation", 0) >= 1:
            return
        time.sleep(0.05)
    raise RuntimeError(f"{node} module did not load")


def main() -> int:
    port = free_port()
    state = Path(tempfile.mkdtemp(prefix="lite-ui-standards-"))
    (state / "settings.json").write_text(json.dumps({
        "baseUrl": "https://opencode.ai/zen/go/v1",
        "model": "deepseek-v4.1-flash",
        "apiKey": "test-key",
    }), encoding="utf-8")
    (state / "sessions.json").write_text(json.dumps({
        "activeId": "s1",
        "sessions": [{
            "id": "s1", "name": "UI standards", "updatedAt": "2026-12-09 12:00:00",
            "messages": [{"id": "m1", "role": "user",
                          "content": "Check hover cursors", "status": "done"}],
        }],
    }), encoding="utf-8")
    env = dict(__import__("os").environ)
    env["AURORA_LITE_STATE_DIR"] = str(state)
    host = subprocess.Popen(
        [str(HOST), "--scene", str(SCENE), "--state-dir", str(state),
         "--no-single-instance", "--instance-group", "ui-standards",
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

        for node in ("commands-button", "settings-button", "session-list",
                     "conversation-widget"):
            wait_module(port, node)
        time.sleep(0.2)

        commands = bounds(port, "commands-button")
        require_cursor(port, "commands button",
                       commands["x"] + commands["width"] // 2,
                       commands["y"] + commands["height"] // 2, HAND)
        settings = bounds(port, "settings-button")
        require_cursor(port, "settings button",
                       settings["x"] + settings["width"] // 2,
                       settings["y"] + settings["height"] // 2, HAND)
        sessions = bounds(port, "session-list")
        require_cursor(port, "session row", sessions["x"] + 60,
                       sessions["y"] + 29, HAND)
        composer = bounds(port, "lite-input")
        require_cursor(port, "composer", composer["x"] + 60,
                       composer["y"] + composer["height"] // 2, TEXT)
        status = bounds(port, "app-status")
        require_cursor(port, "static status", status["x"] + 40,
                       status["y"] + status["height"] // 2, ARROW)

        request(port, {"id": 5, "command": "uiClick",
                       "x": settings["x"] + 40,
                       "y": settings["y"] + 16})
        time.sleep(0.5)
        window = request(port, {"id": 6, "command": "status"})["window"]
        popup_width = 440
        popup_x = max(8, min(settings["x"], int(window["width"]) -
                            popup_width - 8))
        popup_y = settings["y"] + settings["height"] + 6
        require_cursor(port, "settings field", popup_x + 100,
                       popup_y + 140, TEXT)
        require_cursor(port, "unchanged settings", popup_x + popup_width - 88 + 35,
                       popup_y + 640 - 42 + 15, ARROW)
        request(port, {"id": 7, "command": "uiClick",
                       "x": popup_x + 27, "y": popup_y + 397})
        require_cursor(port, "settings save", popup_x + popup_width - 88 + 35,
                       popup_y + 640 - 42 + 15, HAND)

        if host.poll() is not None:
            raise RuntimeError("host exited during standards check")
        print("UI standards passed: buttons/rows=hand, fields/composer=text, "
              "static=arrow, popup cursors live")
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
        print(f"UI standards test failed: {error}",
              file=__import__("sys").stderr)
        raise SystemExit(1)
