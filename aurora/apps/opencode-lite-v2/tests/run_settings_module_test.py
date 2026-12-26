#!/usr/bin/env python3
"""Exercise the module-rendered settings popup and save path."""
from __future__ import annotations

import json
import socket
import subprocess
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


def main() -> int:
    port = free_port()
    state = Path(tempfile.mkdtemp(prefix="lite-settings-module-"))
    settings = {
        "baseUrl": "https://opencode.ai/zen/go/v1",
        "model": "deepseek-v4.1-flash",
        "apiKey": "test-key",
        "workspace": "C:\\work\\demo",
        "thinkingOn": True,
        "toolsOn": False,
        "allowWrites": False,
        "planOn": False,
    }
    (state / "settings.json").write_text(json.dumps(settings, indent=2),
                                         encoding="utf-8")
    (state / "sessions.json").write_text(json.dumps({
        "activeId": "s1",
        "sessions": [{
            "id": "s1", "name": "Settings", "updatedAt": "2026-12-09 12:00:00",
            "messages": [{"id": "m1", "role": "user", "content": "settings",
                          "status": "done"}],
        }],
    }, indent=2), encoding="utf-8")
    env = dict(__import__("os").environ)
    env["AURORA_LITE_STATE_DIR"] = str(state)
    host = subprocess.Popen(
        [str(HOST), "--scene", str(SCENE), "--state-dir", str(state),
         "--no-single-instance", "--instance-group", "settings-module",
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

        status = request(port, {"id": 1, "command": "status"})
        window = status.get("window", {})
        width = int(window.get("width", 1180))
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            module = request(port, {"id": 2, "command": "moduleState",
                                    "node": "settings-button"})
            if module.get("generation", 0) >= 1:
                break
            time.sleep(0.05)
        else:
            raise RuntimeError("settings module did not load")
        bounds = request(port, {"id": 2, "command": "getBounds",
                                "node": "settings-button"}).get("rect", {})
        time.sleep(0.3)
        request(port, {"id": 3, "command": "uiClick",
                       "x": bounds.get("x", 0) + 40,
                       "y": bounds.get("y", 0) + 16})
        time.sleep(0.5)
        popup_width = 440
        popup_x = max(8, min(bounds.get("x", 0), width - popup_width - 8))
        popup_y = bounds.get("y", 0) + bounds.get("height", 34) + 6
        # Workspace tools toggle row.
        request(port, {"id": 4, "command": "uiClick",
                       "x": popup_x + 30, "y": popup_y + 386 + 11})
        # Save.
        request(port, {"id": 5, "command": "uiClick",
                       "x": popup_x + popup_width - 88 + 35,
                       "y": popup_y + 640 - 42 + 15})
        deadline = time.monotonic() + 8
        updated = {}
        while time.monotonic() < deadline:
            try:
                updated = json.loads((state / "settings.json").read_text(
                    encoding="utf-8"))
            except Exception:
                updated = {}
            if updated.get("toolsOn") is True:
                break
            time.sleep(0.1)
        if updated.get("toolsOn") is not True:
            raise RuntimeError(f"settings save did not persist: {updated}")
        if host.poll() is not None:
            raise RuntimeError("host exited during settings save")
        print("settings module test passed: popup opened, toggle saved, "
              "window alive")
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
        print(f"settings module test failed: {error}",
              file=__import__("sys").stderr)
        raise SystemExit(1)
