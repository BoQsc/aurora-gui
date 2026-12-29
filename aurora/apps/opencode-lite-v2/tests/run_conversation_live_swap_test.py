#!/usr/bin/env python3
"""Prove a real conversation source change swaps live and keeps app state."""
from __future__ import annotations

import json
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

APP = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(APP.parents[1] / "aurora-host" / "tools"))

from image_io import read_ppm

HOST = APP / "build" / "aurora-opencode-lite-v2-host.exe"
SCENE = APP / "assets" / "lite.scene.json"
MODULE = APP / "build" / "conversation.dll"
PORT = 19042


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


def module_state(port: int) -> dict:
    return request(port, {"id": 1, "command": "moduleState",
                          "node": "conversation-widget"})


def node_text(port: int, node_id: str) -> str:
    tree = request(port, {"id": 1, "command": "tree"})
    for node in tree.get("nodes", []):
        if node.get("id") == node_id:
            return node.get("text", "")
    return ""


def wait_generation(port: int, minimum: int, timeout: float = 8.0) -> dict:
    deadline = time.monotonic() + timeout
    last = {}
    while time.monotonic() < deadline:
        last = module_state(port)
        if int(last.get("generation", 0)) >= minimum:
            return last
        time.sleep(0.1)
    raise RuntimeError(f"module did not reach generation {minimum}: {last}")


def build_module(probe: bool) -> None:
    command = [sys.executable, "-B", "tools/build_conversation_module.py",
               "--out", str(MODULE)]
    if probe:
        command.append("--probe")
    completed = subprocess.run(command, cwd=APP, capture_output=True, text=True,
                               timeout=300)
    if completed.returncode != 0:
        raise RuntimeError(
            "module build failed:\n" + completed.stdout + completed.stderr)


def run_live(probe: bool, port: int) -> None:
    command = [sys.executable, "-B", "tools/live_dev.py", "--once",
               "--target", "conversation", "--port", str(port)]
    if probe:
        command.append("--probe")
    completed = subprocess.run(command, cwd=APP, capture_output=True, text=True,
                               timeout=300)
    if completed.returncode != 0:
        raise RuntimeError(
            "live build failed:\n" + completed.stdout + completed.stderr)


def count_color(path: Path, color: bytes) -> int:
    width, height, pixels = read_ppm(path)
    return sum(
        1
        for index in range(0, len(pixels), 3)
        if pixels[index:index + 3] == color
    )


def wait_color(port: int, path: Path, color: bytes, minimum: int,
               timeout: float = 6.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        response = request(port, {"id": 8, "command": "screenshot",
                                  "path": str(path)})
        if response.get("ok") and count_color(path, color) >= minimum:
            return
        time.sleep(0.1)
    raise RuntimeError(f"color did not reach {minimum} pixels: {path}")


def wait_color_gone(port: int, path: Path, color: bytes, maximum: int,
                    timeout: float = 6.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        response = request(port, {"id": 9, "command": "screenshot",
                                  "path": str(path)})
        if response.get("ok") and count_color(path, color) < maximum:
            return
        time.sleep(0.1)
    raise RuntimeError(f"color remained at or above {maximum} pixels: {path}")


def session_document() -> dict:
    body = "\n".join([
        "# Live module",
        "",
        "The conversation source can change while this window stays open.",
        "",
        "- scroll state survives",
        "- generation advances",
    ])
    return {
        "activeId": "live-session",
        "sessions": [{
            "id": "live-session",
            "name": "Live swap",
            "createdAt": "2026-12-09 12:00:00",
            "updatedAt": "2026-12-09 12:00:01",
            "messages": [
                {
                    "id": "m1", "role": "user",
                    "timestamp": "2026-12-09 12:00:00",
                    "content": "Change the UI without closing the window.",
                    "status": "done",
                },
                {
                    "id": "m2", "role": "assistant",
                    "timestamp": "2026-12-09 12:00:01",
                    "content": body,
                    "status": "done",
                },
            ],
        }],
    }


def main() -> int:
    if not HOST.is_file():
        raise RuntimeError(f"host not found: {HOST}")
    build_module(False)
    build_module(True)  # validate the probe build before launching
    build_module(False)

    port = free_port()
    state = Path(tempfile.mkdtemp(prefix="lite-live-swap-"))
    (state / "sessions.json").write_text(
        json.dumps(session_document(), indent=2), encoding="utf-8")
    (state / "settings.json").write_text(
        json.dumps({"planOn": False}), encoding="utf-8")
    before = state / "before.ppm"
    after = state / "after.ppm"
    restored = state / "restored.ppm"

    env = dict(__import__("os").environ)
    env["AURORA_LITE_STATE_DIR"] = str(state)
    host = subprocess.Popen(
        [str(HOST), "--scene", str(SCENE), "--state-dir", str(state),
         "--no-single-instance", "--instance-group", "live-swap",
         "--no-activate", "--start-minimized", "--embedded-controller", "--no-plugin",
         "--control-port", str(port), "--allow-termination"],
        cwd=str(APP), env=env, stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE, text=True)
    try:
        wait_ready(port)
        request(port, {"command": "restoreWindow"})
        first = wait_generation(port, 1)
        first_scroll = json.loads(first.get("state", "{}")).get("scroll")
        request(port, {"id": 2, "command": "screenshot", "path": str(before)})

        run_live(True, port)
        probe = wait_generation(port, 2)
        after_scroll = json.loads(probe.get("state", "{}")).get("scroll")
        wait_color(port, after, b"\xff\x00\xff", 1000)
        label = node_text(port, "live-status")
        if "live" not in label:
            raise RuntimeError(f"live-status label was not updated: {label!r}")
        if after_scroll != first_scroll:
            raise RuntimeError(
                f"scroll state changed across swap: {first_scroll} -> {after_scroll}")
        if host.poll() is not None:
            raise RuntimeError("host exited during the probe swap")

        run_live(False, port)
        final = wait_generation(port, 3)
        final_scroll = json.loads(final.get("state", "{}")).get("scroll")
        wait_color_gone(port, restored, b"\xff\x00\xff", 1000)
        if final_scroll != first_scroll:
            raise RuntimeError(
                f"scroll state changed across restore: {first_scroll} -> {final_scroll}")
        if host.poll() is not None:
            raise RuntimeError("host exited during restore")
        print("conversation live swap passed: generations 1 -> 2 -> 3, "
              "state preserved, pixels changed, window alive")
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
        stderr = host.stderr.read()
        if stderr:
            print(stderr[-3000:], file=sys.stderr)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"conversation live swap failed: {error}", file=sys.stderr)
        raise SystemExit(1)
