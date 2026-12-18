#!/usr/bin/env python3
"""Check owned presentation windows are native-input transparent.

The DirectComposition display views are full-desktop owned windows. If they
are disabled or only use WS_EX_TRANSPARENT, they intercept real mouse input
instead of letting it fall through to the owner window and other apps.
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
WS_DISABLED = 0x08000000
WS_EX_LAYERED = 0x00080000
WS_EX_TRANSPARENT = 0x20
LWA_ALPHA = 2
WM_NCHITTEST = 0x0084
HTTRANSPARENT = -1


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


def presentation_windows(pid: int) -> list[tuple]:
    user32 = ctypes.WinDLL("user32", use_last_error=True)
    user32.GetWindowThreadProcessId.argtypes = [
        wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
    user32.GetClassNameW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
    user32.IsWindowVisible.argtypes = [wintypes.HWND]
    user32.IsWindowEnabled.argtypes = [wintypes.HWND]
    user32.GetWindowLongW.argtypes = [wintypes.HWND, ctypes.c_int]
    user32.GetWindowLongW.restype = wintypes.LONG
    user32.GetLayeredWindowAttributes.argtypes = [
        wintypes.HWND, ctypes.POINTER(wintypes.COLORREF),
        ctypes.POINTER(ctypes.c_ubyte), ctypes.POINTER(wintypes.DWORD)]
    user32.GetLayeredWindowAttributes.restype = wintypes.BOOL
    user32.SendMessageTimeoutW.argtypes = [
        wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM,
        wintypes.UINT, wintypes.UINT, ctypes.POINTER(ctypes.c_size_t)]
    user32.SendMessageTimeoutW.restype = wintypes.LPARAM
    callback_type = ctypes.WINFUNCTYPE(
        wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
    result: list[tuple] = []

    def visit(hwnd, _):
        window_pid = wintypes.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(window_pid))
        if window_pid.value != pid:
            return True
        name = ctypes.create_unicode_buffer(128)
        user32.GetClassNameW(hwnd, name, 128)
        if name.value == "AuroraDPresentation":
            hit = ctypes.c_size_t(0)
            ok = user32.SendMessageTimeoutW(
                hwnd, WM_NCHITTEST, 0, (300 << 16) | 500, 2, 1000,
                ctypes.byref(hit))
            bits = ctypes.sizeof(ctypes.c_size_t) * 8
            signed_hit = (hit.value - (1 << bits)
                          if hit.value >= (1 << (bits - 1)) else hit.value)
            key = wintypes.COLORREF(0)
            alpha = ctypes.c_ubyte(0)
            flags = wintypes.DWORD(0)
            layered_ok = user32.GetLayeredWindowAttributes(
                hwnd, ctypes.byref(key), ctypes.byref(alpha),
                ctypes.byref(flags))
            result.append((
                hwnd,
                bool(user32.IsWindowVisible(hwnd)),
                bool(user32.IsWindowEnabled(hwnd)),
                user32.GetWindowLongW(hwnd, -16) & 0xFFFFFFFF,
                user32.GetWindowLongW(hwnd, -20) & 0xFFFFFFFF,
                bool(ok),
                signed_hit,
                bool(layered_ok),
                int(alpha.value),
                int(flags.value),
            ))
        return True

    user32.EnumWindows(callback_type(visit), 0)
    return result


def main() -> int:
    if not HOST.is_file():
        raise RuntimeError(f"missing host executable: {HOST}")
    state = Path(tempfile.mkdtemp(prefix="lite-presentation-input-"))
    (state / "settings.json").write_text("{}", encoding="utf-8")
    (state / "sessions.json").write_text(json.dumps({
        "activeId": "s1",
        "sessions": [{"id": "s1", "name": "Presentation input",
                      "updatedAt": "2026-12-17 12:00:00", "messages": []}],
    }), encoding="utf-8")
    port = free_port()
    proc = subprocess.Popen(
        [str(HOST), "--scene", str(SCENE), "--state-dir", str(state),
         "--no-single-instance", "--instance-group", "presentation-input",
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
            raise RuntimeError("control port did not open")
        request(port, {"id": 1, "command": "restoreWindow"})
        time.sleep(0.4)
        status = request(port, {"id": 2, "command": "status"})
        if not status.get("ok") or status.get("nodes", 0) < 80:
            raise RuntimeError(f"host scene did not load: {status}")
        shot = state / "presentation.ppm"
        if not request(port, {"id": 3, "command": "screenshot",
                              "path": str(shot)}).get("ok"):
            raise RuntimeError("screenshot failed")
        header = shot.read_bytes()[:32]
        if header[:2] != b"P6":
            raise RuntimeError("screenshot is not a PPM image")
        windows = presentation_windows(proc.pid)
        if len(windows) < 2:
            raise RuntimeError(
                f"expected composition and presentation windows, got {windows}")
        for (hwnd, visible, enabled, style, exstyle, ok, hit,
             layered_ok, alpha, flags) in windows:
            if not visible:
                raise RuntimeError(f"presentation window {hwnd} is hidden")
            if not enabled:
                raise RuntimeError(f"presentation window {hwnd} is disabled")
            if style & WS_DISABLED:
                raise RuntimeError(f"presentation window {hwnd} has WS_DISABLED")
            if not (exstyle & WS_EX_LAYERED and exstyle & WS_EX_TRANSPARENT):
                raise RuntimeError(
                    f"presentation window {hwnd} lacks layered/transparent input "
                    f"fall-through: exstyle=0x{exstyle:08x}")
            if not layered_ok or alpha != 255 or not (flags & LWA_ALPHA):
                raise RuntimeError(
                    f"presentation window {hwnd} has no configured layered "
                    f"attributes: ok={layered_ok} alpha={alpha} flags={flags}")
            if not ok or hit != HTTRANSPARENT:
                raise RuntimeError(
                    f"presentation window {hwnd} did not return HTTRANSPARENT: "
                    f"ok={ok} hit={hit}")
        if proc.poll() is not None:
            raise RuntimeError("host exited during presentation check")
        print("presentation input transparency passed: "
              f"{len(windows)} owned views enabled, layered/transparent, "
              "HTTRANSPARENT")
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
        print(f"presentation input test failed: {error}",
              file=__import__("sys").stderr)
        raise SystemExit(1)
