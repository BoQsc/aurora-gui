#!/usr/bin/env python3
"""W8/W16: caption actions can interrupt motion without dropping a toggle."""
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time

from run_frame_trace_test import APP, HOST, request


def main():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    host = subprocess.Popen([str(HOST), "--scene", str(APP / "assets/lite.scene.json"),
        "--state-dir", tempfile.mkdtemp(prefix="lite-rapid-transition-"),
        "--embedded-controller", "--no-plugin", "--start-minimized", "--no-activate",
        "--no-single-instance", "--instance-group", "rapid-transition",
        "--control-port", str(port), "--allow-termination"], cwd=APP,
        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
        creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0)
    try:
        for _ in range(200):
            try:
                if request(port, {"command": "ping"}).get("ok"):
                    break
            except OSError:
                time.sleep(.03)
        else:
            raise RuntimeError("rapid-toggle fixture did not start")
        request(port, {"command": "restoreWindow"})
        time.sleep(.2)
        initial = request(port, {"command": "status"})["window"]
        request(port, {"command": "startFrameTrace"})
        sizes = []
        for _ in range(8):
            title = request(port, {"command": "getBounds", "node": "app-titlebar"})["rect"]
            request(port, {"command": "uiClick", "x": title["x"] + title["width"] - 64,
                           "y": title["y"] + title["height"] // 2})
            time.sleep(.03)
            status = request(port, {"command": "status"})
            assert status["renderer"] == "Vulkan", status
            sizes.append(status["window"]["width"])
        time.sleep(.25)
        request(port, {"command": "stopFrameTrace"})
        trace = request(port, {"command": "frameTrace"})
        assert len(trace["resizes"]) == 8, trace["resizes"]
        assert all(a != b for a, b in zip(sizes, sizes[1:])), sizes
        restored = request(port, {"command": "status"})["window"]
        assert all(restored[key] == initial[key] for key in ("x", "y", "outerWidth", "outerHeight")), (initial, restored)
        output = APP / "build/rapid-transition.json"
        output.write_text(json.dumps(dict(widths=sizes, trace=trace), indent=2))
        print("rapid transitions passed: 8 interrupted toggles, Vulkan, exact restored bounds")
    finally:
        try:
            request(port, {"command": "close"})
        except OSError:
            pass
        try:
            host.wait(timeout=10)
        except subprocess.TimeoutExpired:
            host.terminate()
            host.wait(timeout=5)


if __name__ == "__main__":
    main()
