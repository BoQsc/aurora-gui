#!/usr/bin/env python3
"""W1: a genuinely unavailable Win32 Vulkan surface must recover without software.

The host pauses only its own isolated presentation HWND for four seconds,
including a zero drawable extent. This exercises real Vulkan WSI results;
no renderer or successful frame is substituted. It is not a DWM pixel test.
"""
import argparse
import json
from pathlib import Path
import socket
import subprocess
import tempfile
import time

from run_frame_trace_test import request, APP, SCENE, wait_for_renderer


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    state = Path(tempfile.mkdtemp(prefix="lite-wsi-backpressure-"))
    # Owned display views can remain WSI-drawable even when hidden/zero-sized.
    # Exercise renderer backpressure on a real canonical HWND instead. The
    # companion lifecycle test covers the normal frameless owned-view path.
    scene = json.loads(SCENE.read_text(encoding="utf-8"))
    scene["window"].update(decorated=True, minWidth=0, minHeight=0)
    fixture = state / "wsi.scene.json"
    fixture.write_text(json.dumps(scene), encoding="utf-8")
    host = subprocess.Popen([str(args.host.resolve()), "--scene", str(fixture),
        "--state-dir", str(state), "--instance-group", "wsi-backpressure", "--no-single-instance",
        "--no-activate", "--start-minimized", "--embedded-controller", "--no-plugin",
        "--control-port", str(port), "--allow-termination"], cwd=APP,
        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    try:
        for _ in range(100):
            try:
                initial = request(port, {"command": "frameStats"})
                break
            except OSError:
                time.sleep(.05)
        else:
            raise RuntimeError("fixture did not start")
        wait_for_renderer(port)
        initial = request(port, {"command": "frameStats"})
        assert initial["renderer"] == "Vulkan", initial
        assert request(port, {"command": "restoreWindow"}).get("ok")
        time.sleep(.2)
        assert request(port, {"command": "probePresentationPause", "milliseconds": 4000}).get("ok")
        samples = []
        started = time.monotonic()
        while time.monotonic() - started < 4.5:
            request(port, {"command": "setText", "node": "app-status",
                "text": f"Backpressure frame {len(samples)}"})
            sample = request(port, {"command": "frameStats"})
            sample["seconds"] = time.monotonic() - started
            samples.append(sample)
            time.sleep(.020)
        assert request(port, {"command": "startFrameTrace"}).get("ok")
        assert request(port, {"command": "setText", "node": "app-status",
            "text": "Fresh Vulkan frame after WSI recovery"}).get("ok")
        time.sleep(.3)
        final = request(port, {"command": "frameStats"})
        request(port, {"command": "stopFrameTrace"})
        trace = request(port, {"command": "frameTrace"})
        result = dict(initial=initial, samples=samples, final=final, trace=trace)
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(result, indent=2), encoding="utf-8")
        deferrals = max(sample["deferrals"] for sample in samples) - initial["deferrals"]
        reasons = sorted({sample.get("deferralReason", "") for sample in samples} - {""})
        print(f"real WSI deferrals: {deferrals}; reasons: {reasons}", flush=True)
        assert all(sample["renderer"] == "Vulkan" for sample in samples), \
            next(sample for sample in samples if sample["renderer"] != "Vulkan")
        assert deferrals > 180, "fixture did not cross the old fallback threshold with real WSI backpressure"
        assert reasons, "Vulkan backpressure must have an observable reason"
        assert final["renderer"] == "Vulkan" and not final["fallbackReason"], final
        assert final["frames"] > samples[-1]["frames"], "no fresh hardware frame after availability returned"
        assert any(frame["stage"] == "queue-present" and frame["presentation"] == "Vulkan"
                   for frame in trace["frames"]), "no fresh Vulkan submission after surface recovery"
        print("W1 passed: unavailable surface stayed on Vulkan and resumed fresh frames")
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
