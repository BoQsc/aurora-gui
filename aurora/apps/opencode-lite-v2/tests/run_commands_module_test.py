#!/usr/bin/env python3
"""Exercise the module commands button and popup action dispatch."""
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


def node_text(port: int, node_id: str) -> str:
    tree = request(port, {"id": 1, "command": "tree"})
    for node in tree.get("nodes", []):
        if node.get("id") == node_id:
            return node.get("text", "")
    return ""


def wait_text(port: int, node_id: str, wanted: str, timeout: float = 8.0) -> None:
    deadline = time.monotonic() + timeout
    last = ""
    while time.monotonic() < deadline:
        last = node_text(port, node_id)
        if last == wanted:
            return
        time.sleep(0.05)
    raise RuntimeError(f"{node_id} did not reach {wanted!r}: {last!r}")


def main() -> int:
    port = free_port()
    state = Path(tempfile.mkdtemp(prefix="lite-commands-module-"))
    sessions = {
        "activeId": "s1",
        "sessions": [{
            "id": "s1", "name": "Commands test",
            "updatedAt": "2026-12-09 12:00:00",
            "messages": [{"id": "m1", "role": "user",
                          "content": "Open commands", "status": "done"}],
        }],
    }
    (state / "sessions.json").write_text(json.dumps(sessions, indent=2),
                                         encoding="utf-8")
    (state / "settings.json").write_text(json.dumps({"planOn": False}),
                                         encoding="utf-8")
    env = dict(__import__("os").environ)
    env["AURORA_LITE_STATE_DIR"] = str(state)
    host = subprocess.Popen(
        [str(HOST), "--scene", str(SCENE), "--state-dir", str(state),
         "--no-single-instance", "--instance-group", "commands-module",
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

        wait_text(port, "session-title", "Commands test")
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            module = request(port, {"id": 2, "command": "moduleState",
                                    "node": "commands-button"})
            if module.get("generation", 0) >= 1:
                break
            time.sleep(0.05)
        else:
            raise RuntimeError("commands module did not load")
        time.sleep(0.2)
        bounds = request(port, {"id": 3, "command": "getBounds",
                                "node": "commands-button"}).get("rect", {})
        response = request(port, {"id": 4, "command": "uiClick",
                                  "x": bounds.get("x", 0) + 20,
                                  "y": bounds.get("y", 0) + 16})
        if not response.get("ok"):
            raise RuntimeError(f"commands button click failed: {response}")
        time.sleep(0.5)
        # Popup is below the button: search field 34px + row offset.
        popup_x = bounds.get("x", 0) + 20
        popup_y = bounds.get("y", 0) + bounds.get("height", 32) + 52 + 14
        response = request(port, {"id": 5, "command": "uiClick",
                                  "x": popup_x, "y": popup_y})
        if not response.get("ok"):
            raise RuntimeError(f"commands row click failed: {response}")
        wait_text(port, "session-count", "2 conversations")
        if host.poll() is not None:
            raise RuntimeError("host exited during command dispatch")
        print("commands module test passed: popup opened, New chat action "
              "dispatched, window alive")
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
        print(f"commands module test failed: {error}",
              file=__import__("sys").stderr)
        raise SystemExit(1)
