#!/usr/bin/env python3
"""Exercise live plugin callbacks: widget hit-testing, dispatch, and activate."""
from __future__ import annotations

import json
import os
import socket
import subprocess
import tempfile
import time
from pathlib import Path

APP = Path(__file__).resolve().parents[1]
HOST = APP / "build" / "aurora-opencode-lite-v2-host.exe"
PLUGIN = APP / "build" / "opencode-lite-v2-controller.dll"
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


def text_value(port: int, node: str) -> str:
    for item in request(port, {"id": 10, "command": "tree"}).get("nodes", []):
        if item.get("id") == node:
            return item.get("text", "")
    return ""


def wait_text(port: int, node: str, expected: str, timeout: float = 8.0) -> None:
    deadline = time.monotonic() + timeout
    last = ""
    while time.monotonic() < deadline:
        last = text_value(port, node)
        if last == expected:
            return
        time.sleep(0.05)
    raise RuntimeError(f"{node} did not reach {expected!r}: {last!r}")


def main() -> int:
    for path in (HOST, PLUGIN, SCENE):
        if not path.is_file():
            raise RuntimeError(f"missing live artifact: {path}")
    port = free_port()
    state = Path(tempfile.mkdtemp(prefix="lite-plugin-bridge-"))
    (state / "settings.json").write_text(json.dumps({
        "baseUrl": "https://opencode.ai/zen/go/v1",
        "model": "deepseek-v4.1-flash",
        "apiKey": "test-key",
    }), encoding="utf-8")
    (state / "sessions.json").write_text(json.dumps({
        "activeId": "s1",
        "sessions": [{"id": "s1", "name": "Plugin bridge",
                      "updatedAt": "2026-12-17 12:00:00", "messages": []}],
    }), encoding="utf-8")
    env = dict(os.environ)
    env["AURORA_LITE_STATE_DIR"] = str(state)
    proc = subprocess.Popen(
        [str(HOST), "--scene", str(SCENE), "--state-dir", str(state),
         "--no-single-instance", "--instance-group", "plugin-bridge",
         "--start-minimized", "--no-activate", "--plugin", str(PLUGIN),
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
        request(port, {"id": 1, "command": "restoreWindow"})
        time.sleep(0.4)
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            state = request(port, {"id": 11, "command": "moduleState",
                                   "node": "conversation-widget"})
            if state.get("generation", 0) >= 1:
                break
            time.sleep(0.05)
        else:
            raise RuntimeError("conversation module did not load")
        time.sleep(0.1)
        # Empty-state starter lives inside conversation-widget; click its first button.
        conv = request(port, {"id": 2, "command": "getBounds",
                              "node": "conversation-widget"})["rect"]
        width, height = int(conv["width"]), int(conv["height"])
        # Developer and portable builds have different starter widths.
        # Find the first real button using its hover cursor.
        py = int(conv["y"]) + (height - 224) // 2 + 146 + 17
        for offset in range(24, width // 2, 24):
            px = int(conv["x"]) + offset
            request(port, {"id": 3, "command": "uiMove", "x": px, "y": py})
            if request(port, {"id": 4, "command": "status"}).get("cursor") == 1:
                break
        request(port, {"id": 3, "command": "uiMove", "x": px, "y": py})
        time.sleep(0.1)
        cursor = request(port, {"id": 4, "command": "status"}).get("cursor")
        if cursor != 1:
            raise RuntimeError(f"empty-state starter cursor is not hand: {cursor}")
        request(port, {"id": 5, "command": "uiClick", "x": px, "y": py})
        wait_text(port, "lite-input", "Search the web ")
        wait_text(port, "app-status", "Enable Tools for web search · each lookup needs approval")
        # settings-open uses LiteView.activate, which the live plugin must bridge.
        response = request(port, {"id": 6, "command": "trigger",
                                  "node": "workspace-action",
                                  "action": "settings-open"})
        if not response.get("ok"):
            raise RuntimeError(f"settings-open trigger failed: {response}")
        settings = request(port, {"id": 7, "command": "getBounds",
                                  "node": "settings-button"})["rect"]
        window = request(port, {"id": 8, "command": "status"})["window"]
        popup_x = max(8, min(int(settings["x"]),
                             int(window["width"]) - 440 - 8))
        popup_y = int(settings["y"]) + int(settings["height"]) + 6
        request(port, {"id": 9, "command": "uiMove",
                       "x": popup_x + 100, "y": popup_y + 140})
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            cursor = request(port, {"id": 10, "command": "status"}).get(
                "cursor")
            if cursor == 2:
                break
            time.sleep(0.05)
        else:
            raise RuntimeError(
                f"plugin activate did not open Settings: cursor={cursor}")
        if proc.poll() is not None:
            raise RuntimeError("host exited during plugin bridge test")
        print("plugin bridge passed: empty-state starter clicked, plugin activate opened Settings")
        return 0
    finally:
        try:
            request(port, {"id": 99, "command": "close"})
        except Exception:
            pass
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
        stderr = proc.stderr.read()
        if stderr:
            print(stderr[-3000:], file=__import__("sys").stderr)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"plugin bridge test failed: {error}",
              file=__import__("sys").stderr)
        raise SystemExit(1)
