#!/usr/bin/env python3
"""Check every presented frame across maximize and restore."""
from __future__ import annotations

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


def wait_for_renderer(port: int, timeout=8) -> dict:
    """Wait for the asynchronous handoff, never accept a software fallback."""
    deadline = time.monotonic() + timeout
    while True:
        status = request(port, {"command": "status"})
        if not status.get("rendererPending"):
            if status["renderer"] != "Vulkan" or status.get("rendererFallbackReason"):
                raise RuntimeError(f"Vulkan did not start: {status}")
            return status
        if time.monotonic() >= deadline:
            raise TimeoutError(f"Vulkan startup did not complete: {status}")
        time.sleep(.025)


def main() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        port = int(sock.getsockname()[1])
    state = Path(tempfile.mkdtemp(prefix="lite-frame-trace-"))
    (state / "settings.json").write_text("{}", encoding="utf-8")
    (state / "sessions.json").write_text(json.dumps({
        "activeId": "s1",
        "sessions": [{"id": "s1", "name": "Frame trace",
                      "updatedAt": "2026-12-10 12:00:00", "messages": []}],
    }), encoding="utf-8")
    env = dict(__import__("os").environ)
    env["AURORA_LITE_STATE_DIR"] = str(state)
    host = subprocess.Popen(
        [str(HOST), "--scene", str(SCENE), "--state-dir", str(state),
         "--no-single-instance", "--instance-group", "frame-trace",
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
        request(port, {"command": "restoreWindow"})
        status = wait_for_renderer(port)
        renderer = status.get("renderer")
        before = status["window"]
        titlebar = request(port, {"id": 2, "command": "getBounds",
                                  "node": "app-titlebar"})["rect"]
        x = titlebar["x"] + titlebar["width"] - 64
        y = titlebar["y"] + titlebar["height"] // 2
        request(port, {"id": 3, "command": "startFrameTrace"})
        request(port, {"id": 4, "command": "uiClick", "x": x, "y": y})
        time.sleep(0.45)
        maximized_titlebar = request(port, {"id": 40, "command": "getBounds",
                                           "node": "app-titlebar"})["rect"]
        x = maximized_titlebar["x"] + maximized_titlebar["width"] - 64
        y = maximized_titlebar["y"] + maximized_titlebar["height"] // 2
        request(port, {"id": 5, "command": "uiClick", "x": x, "y": y})
        time.sleep(0.45)
        request(port, {"id": 6, "command": "stopFrameTrace"})
        trace = request(port, {"id": 7, "command": "frameTrace"})
        restored_status = request(port, {"id": 8, "command": "status"})
        restored = restored_status["window"]
        for key in ("x", "y", "outerWidth", "outerHeight"):
            if restored.get(key) != before.get(key):
                raise RuntimeError(f"W8: restore changed {key}: {before} -> {restored}")
        frames = trace.get("frames", [])
        print(f"renderer={renderer} before={before['width']}x{before['height']}")
        for frame in frames:
            print("frame", frame)
        for resize in trace.get("resizes", []):
            print("resize", resize)
        if not frames:
            raise RuntimeError("no presented frames were traced")
        widths = [int(frame["width"]) for frame in frames]
        heights = [int(frame["height"]) for frame in frames]
        if max(widths) <= int(before["width"]):
            raise RuntimeError(f"maximize never presented a larger frame: {widths}")
        if (widths[-1], heights[-1]) != (int(before["width"]), int(before["height"])):
            raise RuntimeError(f"restore did not return to original size: {frames[-1]}")
        # A snap must not emit a sequence of intermediate window widths.
        intermediate = [w for w in widths
                        if int(before["width"]) < w < max(widths)]
        intermediate_heights = [h for h in heights
                                if int(before["height"]) < h < max(heights)]
        if intermediate or intermediate_heights:
            raise RuntimeError(f"intermediate/stretched sizes: {frames}")
        resizes = trace.get("resizes", [])
        if len(resizes) != 2:
            raise RuntimeError(f"expected maximize and restore resizes: {resizes}")
        allowed_sizes = {(int(before["width"]), int(before["height"])),
                         (int(resizes[0]["width"]), int(resizes[0]["height"]))}
        if any((frame["width"], frame["height"]) not in allowed_sizes for frame in frames):
            raise RuntimeError(f"W5: present at an intermediate size: {frames}")
        timing_failures = []
        for resize in resizes:
            after = [frame for frame in frames
                     if int(frame["micros"]) >= int(resize["micros"])]
            if not after:
                raise RuntimeError(f"no present after resize: {resize}")
            first = min(after, key=lambda frame: int(frame["micros"]))
            gap = int(first["micros"]) - int(resize["micros"])
            if first.get("stage") == "visible-commit":
                if int(first["queuedMicros"]) > int(resize["micros"]):
                    raise RuntimeError(f"prepared GPU image was queued after the bounds change: {first}")
                print(f"prepared GPU queue at {first['queuedMicros']}us; "
                      f"visible commit at {first['micros']}us")
            if gap >= 1000:
                timing_failures.append(
                    f"resize-to-present gap {gap}us exceeds 1000us: {resize} -> {first}")
            if first.get("presentation") != "Vulkan" and not restored_status.get("resizePreparationFallbackReason"):
                raise RuntimeError(f"W1: non-Vulkan resize preparation without a fallback reason: {first}")
            if int(first["width"]) != int(resize["width"]) or \
                    int(first["height"]) != int(resize["height"]):
                raise RuntimeError(
                    f"first present after resize is stale: {resize} -> {first}")
            target = (int(resize["framebufferWidth"]), int(resize["framebufferHeight"]))
            for frame in after:
                # The next transition belongs to its own target size.
                if (frame["width"], frame["height"]) != (resize["width"], resize["height"]):
                    break
                if not frame["exact"] or (frame.get("sourceWidth"), frame.get("sourceHeight")) != target \
                        or (frame.get("sceneWidth"), frame.get("sceneHeight")) != target:
                    raise RuntimeError(f"W6: actual pixels/scene viewport mismatch: {frame}")
            print(f"resize -> visible frame gap {gap}us for "
                  f"{resize['oldWidth']}x{resize['oldHeight']} -> "
                  f"{resize['width']}x{resize['height']}")
        if timing_failures:
            raise RuntimeError("\n".join(timing_failures))
        print(f"frame trace passed: {len(frames)} presented frames, "
              "no intermediate sizes, exact source extents, resize-to-present < 1 ms")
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
        print(f"frame trace test failed: {error}",
              file=__import__("sys").stderr)
        raise SystemExit(1)
