#!/usr/bin/env python3
"""Check DPI-aware window-state restore and save for Lite.

Saved window sizes are logical units. A maximized/full-work-area size must
never come back as a normal frameless window that covers the desktop, and
closing while maximized must not persist that full-work-area size.
"""
from __future__ import annotations

import ctypes
from ctypes import wintypes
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
DESIGNED = (1180, 780)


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


def logical_work_area() -> tuple[int, int]:
    user32 = ctypes.WinDLL("user32", use_last_error=True)
    gdi32 = ctypes.WinDLL("gdi32", use_last_error=True)
    rect = wintypes.RECT()
    if not user32.SystemParametersInfoW(48, 0, ctypes.byref(rect), 0):
        raise RuntimeError("could not read the desktop work area")
    dpi = 0
    try:
        dpi = int(user32.GetDpiForSystem())
    except Exception:
        dpi = 0
    if dpi <= 0:
        hdc = user32.GetDC(None)
        if hdc:
            dpi = int(gdi32.GetDeviceCaps(hdc, 88))
            user32.ReleaseDC(None, hdc)
    if dpi <= 0:
        dpi = 96
    scale = dpi / 96.0
    return (
        max(1, int((rect.right - rect.left) / scale)),
        max(1, int((rect.bottom - rect.top) / scale)),
    )


def run_case(name: str, saved: tuple[int, int], maximize: bool = False):
    state = Path(tempfile.mkdtemp(prefix="lite-window-state-"))
    (state / "settings.json").write_text("{}", encoding="utf-8")
    (state / "sessions.json").write_text(json.dumps({
        "activeId": "s1",
        "sessions": [{"id": "s1", "name": "Window state",
                      "updatedAt": "2026-12-17 12:00:00", "messages": []}],
    }), encoding="utf-8")
    (state / "window.json").write_text(
        json.dumps({"width": saved[0], "height": saved[1]}), encoding="utf-8")
    port = free_port()
    proc = subprocess.Popen(
        [str(HOST), "--scene", str(SCENE), "--state-dir", str(state),
         "--no-single-instance", "--instance-group", "window-state-" + name,
         "--start-minimized", "--no-activate", "--embedded-controller",
         "--no-plugin", "--control-port", str(port), "--allow-termination"],
        cwd=str(APP), stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
        text=True)
    try:
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            try:
                if request(port, {"id": 0, "command": "ping"}).get("ok"):
                    break
            except OSError:
                time.sleep(0.05)
        else:
            raise RuntimeError(f"{name}: control port did not open")
        request(port, {"id": 1, "command": "restoreWindow"})
        time.sleep(0.4)
        window = request(port, {"id": 2, "command": "status"})["window"]
        restored = (int(window["width"]), int(window["height"]))
        if restored != DESIGNED and name == "workarea":
            raise RuntimeError(
                f"full-work-area saved size restored as {restored}, expected "
                f"{DESIGNED}")
        if name == "workarea" and (
                int(window["framebufferWidth"]) >= 1920 and
                int(window["framebufferHeight"]) >= 1030):
            raise RuntimeError(f"restored window still covers the work area: {window}")
        if name == "safe" and restored != saved:
            raise RuntimeError(f"safe saved size changed: {saved} -> {restored}")
        if maximize:
            titlebar = request(port, {
                "id": 3, "command": "getBounds", "node": "app-titlebar"})["rect"]
            x = titlebar["x"] + titlebar["width"] - 64
            y = titlebar["y"] + titlebar["height"] // 2
            request(port, {"id": 4, "command": "uiClick", "x": x, "y": y})
            time.sleep(0.5)
            if proc.poll() is not None:
                raise RuntimeError(f"{name}: host exited during maximize")
            maximized = request(port, {"id": 5, "command": "status"})["window"]
            if int(maximized["width"]) <= restored[0]:
                raise RuntimeError(
                    f"{name}: window did not maximize: {restored} -> {maximized}")
        request(port, {"id": 6, "command": "close"})
        proc.wait(timeout=8)
        after = json.loads((state / "window.json").read_text(encoding="utf-8"))
        return restored, (int(after["width"]), int(after["height"]))
    finally:
        if proc.poll() is None:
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


def main() -> int:
    if not HOST.is_file():
        raise RuntimeError(f"missing host executable: {HOST}")
    work = logical_work_area()
    restored, saved_after = run_case("workarea", work)
    print(f"work-area saved {work} -> restored {restored} -> saved {saved_after}")
    restored_safe, saved_safe = run_case("safe", DESIGNED)
    if saved_safe != DESIGNED:
        raise RuntimeError(f"safe close changed saved size: {saved_safe}")
    print(f"safe saved {DESIGNED} -> restored {restored_safe} -> saved {saved_safe}")
    restored_max, saved_max = run_case("maximize", DESIGNED, maximize=True)
    if saved_max != DESIGNED:
        raise RuntimeError(
            f"closing a maximized window saved full-size state: {saved_max}")
    print(f"maximized {restored_max} -> close saved normal size {saved_max}")
    print("window state DPI restore/save passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
