#!/usr/bin/env python3
"""Record actual desktop pixels alongside the host's maximize/restore trace.

This diagnostic captures DXGI desktop updates, never PrintWindow or the
host screenshot command. Run separately from background verification: its owned
fixture must be visible. No desktop input or production-host commands are used.
"""
from __future__ import annotations

import argparse
import ctypes as C
from ctypes import wintypes as W
import json
import hashlib
import os
from pathlib import Path
import socket
import shutil
import subprocess
import sys
import tempfile
import threading
import time

from PIL import Image
from desktop_duplication import DesktopDuplication

APP = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(APP / "tests"))
from run_frame_trace_test import request


U = C.WinDLL("user32", use_last_error=True)
G = C.WinDLL("gdi32", use_last_error=True)
U.GetDC.argtypes, U.GetDC.restype = [W.HWND], W.HDC
U.ReleaseDC.argtypes = [W.HWND, W.HDC]
U.GetWindowRect.argtypes = [W.HWND, C.POINTER(W.RECT)]
U.GetWindowThreadProcessId.argtypes = [W.HWND, C.POINTER(W.DWORD)]
U.GetWindowTextW.argtypes = [W.HWND, W.LPWSTR, C.c_int]
U.IsIconic.argtypes = [W.HWND]
U.WindowFromPoint.argtypes, U.WindowFromPoint.restype = [W.POINT], W.HWND
U.GetAncestor.argtypes, U.GetAncestor.restype = [W.HWND, W.UINT], W.HWND
U.GetWindow.argtypes, U.GetWindow.restype = [W.HWND, W.UINT], W.HWND
U.SendMessageW.argtypes, U.SendMessageW.restype = [W.HWND, W.UINT, W.WPARAM, W.LPARAM], C.c_ssize_t
U.SetWindowPos.argtypes = [W.HWND, W.HWND, C.c_int, C.c_int, C.c_int, C.c_int, W.UINT]
G.GetDeviceCaps.argtypes = [W.HDC, C.c_int]


def window_for_pid(pid: int) -> int:
    handles = []
    callback_type = C.WINFUNCTYPE(W.BOOL, W.HWND, W.LPARAM)

    @callback_type
    def collect(hwnd, _):
        owner = W.DWORD()
        U.GetWindowThreadProcessId(hwnd, C.byref(owner))
        if owner.value == pid:
            title = C.create_unicode_buffer(256)
            U.GetWindowTextW(hwnd, title, len(title))
            if title.value:
                handles.append(hwnd)
        return True

    U.EnumWindows(collect, 0)
    if not handles:
        raise RuntimeError(f"no window for owned PID {pid}")
    return max(handles, key=lambda hwnd: bounds(hwnd)[2] * bounds(hwnd)[3])


def bounds(hwnd: int) -> list[int]:
    rect = W.RECT()
    if not U.GetWindowRect(hwnd, C.byref(rect)):
        raise C.WinError(C.get_last_error())
    return [rect.left, rect.top, rect.right - rect.left, rect.bottom - rect.top]


class WindowGeometryRecording:
    def __init__(self, hwnd: int):
        self.hwnd = hwnd
        self.pid = W.DWORD()
        U.GetWindowThreadProcessId(hwnd, C.byref(self.pid))
        self.width, self.height = U.GetSystemMetrics(0), U.GetSystemMetrics(1)
        self.samples = []
        self.stop = threading.Event()
        self.ready = threading.Event()
        self.error = None
        self.transparent_views = {}
        self.thread = threading.Thread(target=self.capture)

    def capture(self):
        try:
            while not self.stop.is_set():
                begin = time.perf_counter_ns()
                rect_before = bounds(self.hwnd)
                # Desktop Duplication is the authoritative pixel stream. A
                # concurrent BitBlt forces a second GPU readback and can stall
                # high-refresh acquisition. Sample geometry/occlusion here.
                end = time.perf_counter_ns()
                rect_after = bounds(self.hwnd)
                x, y, w, h = rect_after
                probes = [(x + 12, y + 12), (x + w - 12, y + 12),
                          (x + 12, y + h - 12), (x + w - 12, y + h - 12)]
                uncovered = True
                input_owner = True
                for px, py in probes:
                    hit = U.WindowFromPoint(W.POINT(px, py))
                    pid = W.DWORD()
                    U.GetWindowThreadProcessId(hit, C.byref(pid))
                    # The UI presentation HWND is an owned, input-transparent
                    # view of the same process, rather than a foreign occluder.
                    uncovered = uncovered and pid.value == self.pid.value
                    if hit != self.hwnd and hit not in self.transparent_views:
                        # WindowFromPoint reports the visible display HWND;
                        # actual input routing honors WM_NCHITTEST. Query that
                        # native result and ownership rather than inferring
                        # interception from a visual-window handle alone.
                        packed_point = ((py & 0xffff) << 16) | (px & 0xffff)
                        self.transparent_views[hit] = (
                            pid.value == self.pid.value and U.GetWindow(hit, 4) == self.hwnd and
                            U.SendMessageW(hit, 0x84, 0, packed_point) == -1)
                    input_owner = input_owner and (hit == self.hwnd or self.transparent_views.get(hit, False))
                self.samples.append(dict(beginNs=begin, endNs=end,
                    boundsBefore=rect_before, boundsAfter=rect_after,
                    image=None, uncovered=uncovered, inputOwnerMatches=input_owner))
                self.ready.set()
                time.sleep(0.001)
        except BaseException as error:
            self.error = error
            self.ready.set()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--host", type=Path,
        default=APP / "build" / "aurora-opencode-lite-v2-host.exe")
    parser.add_argument("--cycles", type=int, default=1)
    parser.add_argument("--scene", type=Path)
    parser.add_argument("--native-host", action="store_true", help="use the generic Aurora host CLI")
    parser.add_argument("--glyph-anchor", choices=("lite", "workspace"), default="lite")
    parser.add_argument("--plugin", type=Path, help="verify the live controller bundle instead of the embedded controller")
    parser.add_argument("--layout-references", action="store_true")
    parser.add_argument("--capture-prepared", action="store_true",
        help="Diagnostic only: export prepared CPU images inside the click handler")
    args = parser.parse_args()
    if not 1 <= args.cycles <= 10:
        parser.error("--cycles must be between 1 and 10")
    args.out.mkdir(parents=True, exist_ok=True)
    sys.setswitchinterval(0.001)
    U.SetProcessDPIAware()
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    state = Path(tempfile.mkdtemp(prefix="lite-desktop-transition-"))
    scene = json.loads((args.scene or APP / "assets/lite.scene.json").read_text(encoding="utf-8"))
    scene["window"]["alwaysOnTop"] = True
    fixture_scene = state / "recording.scene.json"
    fixture_scene.write_text(json.dumps(scene), encoding="utf-8")
    (state / "settings.json").write_text("{}", encoding="utf-8")
    (state / "sessions.json").write_text(json.dumps({"activeId": "s1",
        "sessions": [{"id": "s1", "name": "Desktop transition",
        "updatedAt": "2026-12-10 12:00:00", "messages": []}]}), encoding="utf-8")
    host_env = dict(os.environ, AURORA_LITE_STATE_DIR=str(state))
    host_env.pop("AURORA_RESIZE_CAPTURE_PREFIX", None)
    if args.capture_prepared:
        host_env["AURORA_RESIZE_CAPTURE_PREFIX"] = str(args.out.resolve() / "prepared")
    controller_args = (["--plugin", str(args.plugin.resolve())] if args.plugin
                       else ["--embedded-controller", "--no-plugin"])
    host_args = ([str(args.host), "--run", str(fixture_scene), "--control", "--listen", str(port),
                  "--no-activate", "--allow-termination"] if args.native_host else
                 [str(args.host), "--scene", str(fixture_scene),
        "--state-dir", str(state), "--instance-group", "desktop-transition",
        "--no-single-instance", "--no-activate",
        "--control-port", str(port), "--allow-termination", *controller_args])
    host = subprocess.Popen(host_args, cwd=APP,
        env=host_env,
        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    recording = video = None
    try:
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            try:
                if request(port, {"command": "ping"}).get("ok"):
                    break
            except OSError:
                time.sleep(0.05)
        else:
            raise RuntimeError("owned fixture did not start")
        hwnd = window_for_pid(host.pid)
        # Reveal only this fixture, without activation. Pin above other windows
        # so the desktop capture cannot silently measure an occluding app.
        U.SetWindowPos(hwnd, -1, 0, 0, 0, 0, 0x0013)  # NOSIZE|NOMOVE|NOACTIVATE
        time.sleep(0.5)
        status = request(port, {"command": "status"})
        if status.get("renderer") != "Vulkan":
            raise RuntimeError(f"W1: {status.get('renderer')} / "
                f"{status.get('rendererFallbackReason')}")
        before = bounds(hwnd)
        if U.IsIconic(hwnd):
            raise RuntimeError("owned fixture is still minimized")
        ffmpeg = shutil.which("ffmpeg")
        if not ffmpeg:
            raise RuntimeError("FFmpeg is required for offline lossless desktop evidence")
        screen_dc = U.GetDC(None)
        capture_rate = max(60, G.GetDeviceCaps(screen_dc, 116))  # VREFRESH
        U.ReleaseDC(None, screen_dc)
        video_start = time.perf_counter_ns()
        video = DesktopDuplication()
        video.thread.start()
        if not video.ready.wait(10) or video.error:
            raise RuntimeError(f"Desktop Duplication capture failed: {video.error}")
        title = request(port, {"command": "getBounds", "node": "app-titlebar"})["rect"]
        x, y = title["x"] + title["width"] - 64, title["y"] + title["height"] // 2
        recording = WindowGeometryRecording(hwnd)
        recording.thread.start()
        recording.ready.wait(5)
        anchor_begin = time.perf_counter_ns()
        request(port, {"command": "startFrameTrace"})
        anchor_end = time.perf_counter_ns()
        transitions = []
        for action in ("maximize", "restore") * args.cycles:
            time.sleep(0.15)
            # Caption buttons move with the right edge. Recompute geometry:
            # clicking the old x after maximize hits the title, and only an
            # accidental double-click there would restore the fixture.
            title = request(port, {"command": "getBounds", "node": "app-titlebar"})["rect"]
            x, y = title["x"] + title["width"] - 64, title["y"] + title["height"] // 2
            begin = time.perf_counter_ns()
            request(port, {"command": "uiClick", "x": x, "y": y})
            end = time.perf_counter_ns()
            time.sleep(0.25)
            transitions.append(dict(action=action, beginNs=begin, endNs=end,
                                    target=bounds(hwnd)))
            transition_status = request(port, {"command": "status"})
            transitions[-1]["renderer"] = transition_status["renderer"]
            transitions[-1]["rendererFallbackReason"] = transition_status.get("rendererFallbackReason", "")
            if action == "maximize" and bounds(hwnd)[2] <= before[2]:
                raise RuntimeError("maximize did not resize the owned fixture")
        request(port, {"command": "stopFrameTrace"})
        trace = request(port, {"command": "frameTrace"})
        recording.stop.set()
        recording.thread.join(10)
        video.stop.set()
        video.thread.join(10)
        if video.thread.is_alive():
            raise RuntimeError("Desktop Duplication did not stop")
        video_report = video.save(args.out.resolve(), ffmpeg)
        references = []
        if args.layout_references:
            initial_width, initial_height = status["window"]["width"], status["window"]["height"]
            geometries = {(initial_width, initial_height, initial_width, initial_height)}
            geometries.update((f["width"], f["height"], f["layoutWidth"], f["layoutHeight"])
                              for f in trace["frames"])
            for width, height, layout_width, layout_height in sorted(geometries):
                name = f"layout-{width}x{height}-{layout_width}x{layout_height}.ppm"
                path = args.out.resolve() / name
                response = request(port, dict(command="layoutReference", path=str(path),
                    width=width, height=height, layoutWidth=layout_width, layoutHeight=layout_height))
                if not response.get("ok"):
                    raise RuntimeError(f"layout reference failed: {response}")
                png = path.with_suffix(".png")
                Image.open(path).save(png)
                path.unlink()
                references.append(dict(width=width, height=height, layoutWidth=layout_width,
                                       layoutHeight=layout_height, path=png.name))
        if recording.error:
            raise recording.error
        if recording.thread.is_alive():
            raise RuntimeError("desktop recording did not stop")
        report = dict(renderer=status["renderer"], before=before, glyphAnchor=args.glyph_anchor,
            initialWindow=status["window"],
            anchorBeginNs=anchor_begin, anchorEndNs=anchor_end,
            transitions=transitions, trace=trace, samples=recording.samples,
            desktop=[recording.width, recording.height])
        report["references"] = references
        artifacts = [args.host.resolve()]
        if args.plugin:
            artifacts.append(args.plugin.resolve())
        artifacts.extend(sorted(args.host.resolve().parent.glob("*.dll")))
        report["artifacts"] = [{"path": str(path), "sha256": hashlib.sha256(path.read_bytes()).hexdigest()}
                               for path in dict.fromkeys(artifacts)]
        report["scene"] = scene
        report["video"] = dict(video_report, captureRate=capture_rate, startNs=video_start)
        (args.out / "recording.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
        for transition in transitions:
            ids = sorted({sample["image"] for sample in video.samples
                          if transition["beginNs"] <= sample["acquiredNs"] <= transition["endNs"] + 100_000_000})
            print(transition["action"], "desktop images", ids, "target", transition["target"])
        print(f"Recorded {len(video.samples)} native desktop updates / "
              f"{len(video.images)} distinct images to {args.out}")
        return 0
    except BaseException as error:
        # A failed gesture is evidence too. Keep its native pixels and trace
        # instead of destroying the fixture and losing the actual failure.
        failure = dict(error=str(error), pid=host.pid)
        for command in ("status", "frameTrace"):
            try:
                failure[command] = request(port, {"command": command})
            except Exception as diagnostic_error:
                failure[command] = dict(error=str(diagnostic_error))
        if recording:
            recording.stop.set()
            recording.thread.join(10)
            failure["samples"] = recording.samples
        if video:
            video.stop.set()
            video.thread.join(10)
            if not video.thread.is_alive() and not video.error and video.samples:
                failure["video"] = video.save(args.out.resolve(), ffmpeg)
        (args.out / "failure.json").write_text(json.dumps(failure, indent=2), encoding="utf-8")
        raise
    finally:
        if recording:
            recording.stop.set()
            recording.thread.join(10)
        if video:
            video.stop.set()
            video.thread.join(10)
        try:
            request(port, {"command": "close"})
        except Exception:
            pass
        try:
            host.wait(timeout=5)
        except subprocess.TimeoutExpired:
            host.terminate()
            host.wait(timeout=5)
        (args.out / "host-stderr.log").write_bytes(host.stderr.read())


if __name__ == "__main__":
    raise SystemExit(main())
