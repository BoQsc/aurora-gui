#!/usr/bin/env python3
"""Move the real host window repeatedly and reject a black/erased frame."""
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
sys.path.insert(0, str(APP.parents[1] / "aurora-host" / "tools"))
from image_io import read_ppm

HOST = Path(os.environ.get("AURORA_LITE_TEST_HOST",
                          str(APP / "build" / "aurora-opencode-lite-v2-host.exe")))
SCENE = Path(os.environ.get("AURORA_LITE_TEST_SCENE", APP / "assets" / "lite.scene.json"))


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
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        port = int(sock.getsockname()[1])
    state = Path(tempfile.mkdtemp(prefix="lite-drag-move-"))
    (state / "settings.json").write_text("{}", encoding="utf-8")
    (state / "window.json").write_text(
        json.dumps({"width": 1920, "height": 1030}), encoding="utf-8")
    (state / "sessions.json").write_text(json.dumps({
        "activeId": "s1",
        "sessions": [{"id": "s1", "name": "Drag check",
                      "updatedAt": "2026-12-10 12:00:00", "messages": []}],
    }), encoding="utf-8")
    env = dict(__import__("os").environ)
    env["AURORA_LITE_STATE_DIR"] = str(state)
    host = subprocess.Popen(
        [str(HOST), "--scene", str(SCENE), "--state-dir", str(state),
         "--no-single-instance", "--instance-group", "drag-move",
         "--no-activate", "--start-minimized", "--embedded-controller", "--no-plugin",
         "--control-port", str(port), "--allow-termination"],
        cwd=str(APP), env=env, stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE, text=True)
    shot = state / "after.ppm"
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
        from run_frame_trace_test import wait_for_renderer
        request(port, {"command": "restoreWindow"})
        status = wait_for_renderer(port)
        window = status.get("window", {})
        if int(window.get("width", 0)) > 1840 or \
                int(window.get("height", 0)) > 910:
            raise RuntimeError(
                "restored window exceeds the desktop and hides resize edges: "
                f"{window.get('width')}x{window.get('height')}")
        for _ in range(24):
            response = request(port, {"id": 1, "command": "moveWindow",
                                      "dx": 2, "dy": 1})
            if not response.get("ok"):
                raise RuntimeError(f"moveWindow failed: {response}")
            time.sleep(0.015)
        time.sleep(0.2)
        response = request(port, {"id": 2, "command": "screenshot",
                                  "path": str(shot)})
        if not response.get("ok"):
            raise RuntimeError(f"screenshot failed: {response}")
        width, height, pixels = read_ppm(shot)
        colored = 0
        total = width * height
        for index in range(0, len(pixels), 3):
            if pixels[index] + pixels[index + 1] + pixels[index + 2] > 12:
                colored += 1
        if colored < total * 0.8:
            raise RuntimeError(
                f"moved frame looks black/erased: {colored}/{total} colored")
        if host.poll() is not None:
            raise RuntimeError("host exited during move")
        print(f"drag move test passed: {width}x{height} frame stayed present "
              f"after 24 moves")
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
        print(f"drag move test failed: {error}", file=__import__("sys").stderr)
        raise SystemExit(1)
