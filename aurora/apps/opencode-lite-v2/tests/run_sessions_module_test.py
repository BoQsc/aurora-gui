#!/usr/bin/env python3
"""Exercise the module-rendered session rail against the real controller."""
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
    state = Path(tempfile.mkdtemp(prefix="lite-session-module-"))
    sessions = {
        "activeId": "s2",
        "sessions": [
            {"id": "s1", "name": "Pinned design review", "pinned": True,
             "updatedAt": "2026-12-09 12:00:00",
             "messages": [{"id": "m1", "role": "user",
                           "content": "Review the design system",
                           "status": "done"}]},
            {"id": "s2", "name": "Live module migration",
             "updatedAt": "2026-12-09 12:10:00",
             "messages": [{"id": "m2", "role": "assistant",
                           "content": "The conversation module is live.",
                           "status": "done"}]},
            {"id": "s3", "name": "Old notes", "archived": True,
             "updatedAt": "2026-12-08 09:00:00",
             "messages": [{"id": "m3", "role": "user", "content": "archived",
                           "status": "done"}]},
            {"id": "s4", "name": "Search target",
             "updatedAt": "2026-12-09 11:00:00",
             "messages": [{"id": "m4", "role": "user",
                           "content": "Find the design token",
                           "status": "done"}]},
        ],
    }
    (state / "sessions.json").write_text(json.dumps(sessions, indent=2),
                                         encoding="utf-8")
    (state / "settings.json").write_text(json.dumps({"planOn": False}),
                                         encoding="utf-8")
    env = dict(__import__("os").environ)
    env["AURORA_LITE_STATE_DIR"] = str(state)
    host = subprocess.Popen(
        [str(HOST), "--scene", str(SCENE), "--state-dir", str(state),
         "--no-single-instance", "--instance-group", "session-module",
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
        wait_text(port, "session-title", "Live module migration")
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            module = request(port, {"id": 2, "command": "moduleState",
                                    "node": "session-list"})
            if module.get("generation", 0) >= 1:
                break
            time.sleep(0.05)
        else:
            raise RuntimeError("session module did not load")
        time.sleep(0.2)
        bounds = request(port, {"id": 2, "command": "getBounds",
                                "node": "session-list"}).get("rect", {})
        # Pinned header + pinned row.
        x = bounds.get("x", 0) + 60
        y = bounds.get("y", 0) + 24 + 29
        response = request(port, {"id": 3, "command": "uiClick", "x": x,
                                  "y": y})
        if not response.get("ok"):
            raise RuntimeError(f"session click failed: {response}")
        wait_text(port, "session-title", "Pinned design review")
        module = request(port, {"id": 4, "command": "moduleState",
                                "node": "session-list"})
        if module.get("generation", 0) < 1:
            raise RuntimeError(f"session module did not load: {module}")
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            conversation = request(port, {"id": 5, "command": "moduleState",
                                          "node": "conversation-widget"})
            if json.loads(conversation.get("state") or "{}").get("active") == "s1":
                break
            time.sleep(.05)
        else:
            raise RuntimeError(f"conversation did not follow selection: {conversation}")
        if host.poll() is not None:
            raise RuntimeError("host exited during session selection")
        print("session module test passed: click selected pinned session, "
              "title updated, window alive")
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
        print(f"session module test failed: {error}", file=__import__("sys").stderr)
        raise SystemExit(1)
