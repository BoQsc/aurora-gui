#!/usr/bin/env python3
"""Check settled maximize/restore images; desktop transition coverage is separate."""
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


def assert_present(path: Path) -> None:
    width, height, pixels = read_ppm(path)
    colored = sum(1 for i in range(0, len(pixels), 3)
                  if pixels[i] + pixels[i + 1] + pixels[i + 2] > 12)
    if colored < width * height * 0.8:
        raise RuntimeError(f"blank/black frame: {path}")


def main() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        port = int(sock.getsockname()[1])
    state = Path(tempfile.mkdtemp(prefix="lite-maximize-"))
    (state / "settings.json").write_text("{}", encoding="utf-8")
    (state / "sessions.json").write_text(json.dumps({
        "activeId": "s1",
        "sessions": [{"id": "s1", "name": "Maximize", "updatedAt":
                      "2026-12-10 12:00:00", "messages": []}],
    }), encoding="utf-8")
    env = dict(__import__("os").environ)
    env["AURORA_LITE_STATE_DIR"] = str(state)
    host = subprocess.Popen(
        [str(HOST), "--scene", str(SCENE), "--state-dir", str(state),
         "--no-single-instance", "--instance-group", "maximize-test",
         "--no-activate", "--start-minimized", "--embedded-controller", "--no-plugin",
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
        from run_frame_trace_test import wait_for_renderer
        request(port, {"command": "restoreWindow"})
        before = wait_for_renderer(port)["window"]
        titlebar = request(port, {"id": 2, "command": "getBounds",
                                  "node": "app-titlebar"})["rect"]
        x = titlebar["x"] + titlebar["width"] - 64
        y = titlebar["y"] + titlebar["height"] // 2
        request(port, {"id": 3, "command": "uiClick", "x": x, "y": y})
        time.sleep(0.4)
        maximized = request(port, {"id": 4, "command": "status"})["window"]
        shot = state / "maximized.ppm"
        request(port, {"id": 5, "command": "screenshot", "path": str(shot)})
        assert_present(shot)
        if int(maximized["width"]) <= int(before["width"]):
            raise RuntimeError(f"window did not maximize: {before} -> {maximized}")
        maximized_titlebar = request(port, {"id": 50, "command": "getBounds",
                                           "node": "app-titlebar"})["rect"]
        x = maximized_titlebar["x"] + maximized_titlebar["width"] - 64
        y = maximized_titlebar["y"] + maximized_titlebar["height"] // 2
        request(port, {"id": 6, "command": "uiClick", "x": x, "y": y})
        time.sleep(0.4)
        restored = request(port, {"id": 7, "command": "status"})["window"]
        shot = state / "restored.ppm"
        request(port, {"id": 8, "command": "screenshot", "path": str(shot)})
        assert_present(shot)
        if int(restored["width"]) != int(before["width"]) or \
                int(restored["height"]) != int(before["height"]):
            raise RuntimeError(f"window did not restore: {restored}")
        for key in ("x", "y", "outerWidth", "outerHeight"):
            if restored.get(key) != before.get(key):
                raise RuntimeError(f"restore changed {key}: {before} -> {restored}")
        if host.poll() is not None:
            raise RuntimeError("host exited during maximize/restore")
        print("maximize/restore settled images and bounds passed; "
              "desktop transition recording is a separate check")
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
        print(f"maximize/restore test failed: {error}",
              file=__import__("sys").stderr)
        raise SystemExit(1)
