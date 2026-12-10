#!/usr/bin/env python3
"""W1/W16: owned compositor sources survive shell minimize/restore requests."""
import argparse
import json
from pathlib import Path
import socket
import subprocess
import tempfile
import time

from run_frame_trace_test import request, APP

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", type=Path, required=True)
    args = parser.parse_args()
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    state = tempfile.mkdtemp(prefix="lite-source-lifecycle-")
    host = subprocess.Popen([str(args.host.resolve()), "--scene", str(APP / "assets/lite.scene.json"),
        "--state-dir", state, "--instance-group", "source-lifecycle", "--no-single-instance",
        "--no-activate", "--start-minimized", "--embedded-controller", "--no-plugin", "--control-port", str(port),
        "--allow-termination"], cwd=APP, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    try:
        for _ in range(100):
            try:
                status = request(port, {"command": "status"})
                break
            except OSError:
                time.sleep(.05)
        else:
            raise RuntimeError("fixture did not start")
        assert status["renderer"] == "Vulkan", status
        request(port, {"command": "minimizeWindow"})
        time.sleep(.1)
        request(port, {"command": "restoreWindow"})
        for cycle in range(3):
            title = request(port, {"command": "getBounds", "node": "app-titlebar"})["rect"]
            request(port, {"command": "uiClick", "x": title["x"] + title["width"] - 64,
                "y": title["y"] + title["height"] // 2})
            time.sleep(.25)
            request(port, {"command": "startFrameTrace"})
            # The host exercises its own source lifecycle; no external HWND,
            # desktop input, or production process is targeted by this test.
            probe = request(port, {"command": "probePresentationLifecycle"})
            time.sleep(.08)
            assert probe.get("ok"), \
                "W1: a presentation-only HWND accepted minimize and stopped being drawable"
            changed = request(port, {"command": "setText", "node": "app-status",
                "text": f"Lifecycle repaint {cycle}"})
            assert changed.get("ok"), changed
            time.sleep(.8)
            status = request(port, {"command": "status"})
            assert status["renderer"] == "Vulkan", status
            request(port, {"command": "stopFrameTrace"})
            trace = request(port, {"command": "frameTrace"})
            assert any(f.get("stage") == "queue-present" and f["presentation"] == "Vulkan"
                       for f in trace["frames"]), "no fresh Vulkan repaint after source minimize"
        print("W1/W16 lifecycle passed: sources stay drawable, minimize/restore retains Vulkan")
    finally:
        try:
            request(port, {"command": "close"})
        except Exception:
            pass
        try:
            host.wait(timeout=5)
        except subprocess.TimeoutExpired:
            host.terminate()
            host.wait(timeout=5)


if __name__ == "__main__":
    main()
