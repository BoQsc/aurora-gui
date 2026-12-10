#!/usr/bin/env python3
"""Measure host CPU, tick/paint work, and control latency on an isolated fixture."""
import argparse
import ctypes as C
from ctypes import wintypes as W
import json
from pathlib import Path
import socket
import statistics
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "apps/opencode-lite-v2"


class ControlConnection:
    """Keep the controller connection warm; exclude per-connection thread startup."""
    def __init__(self, port):
        self.socket = socket.create_connection(("127.0.0.1", port), timeout=10)
        self.socket.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.reader = self.socket.makefile("rb")

    def request(self, payload):
        self.socket.sendall((json.dumps(payload) + "\n").encode())
        for raw in self.reader:
            line = raw.decode().strip()
            if line.startswith("EVENT "):
                continue
            if line.startswith("RESPONSE "):
                return json.loads(line[9:])
        raise RuntimeError("host closed the control connection")

    def close(self):
        self.reader.close()
        self.socket.close()

K = C.WinDLL("kernel32", use_last_error=True)
K.OpenProcess.argtypes, K.OpenProcess.restype = [W.DWORD, W.BOOL, W.DWORD], W.HANDLE
K.GetProcessTimes.argtypes = [W.HANDLE] + [C.POINTER(W.FILETIME)] * 4
K.CloseHandle.argtypes = [W.HANDLE]


def cpu_ms(handle):
    values = [W.FILETIME() for _ in range(4)]
    if not K.GetProcessTimes(handle, *(C.byref(v) for v in values)):
        raise C.WinError(C.get_last_error())
    return sum((v.dwHighDateTime << 32) + v.dwLowDateTime for v in values[2:]) / 10000


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--seconds", type=float, default=3)
    parser.add_argument("--phases", nargs="+", choices=["minimized", "minimized-ping", "idle", "ping", "updates"],
        default=["minimized", "idle", "ping", "updates"],
        help="Select workloads; minimized-ping isolates command service from presentation.")
    args = parser.parse_args()
    if args.seconds <= 0:
        parser.error("--seconds must be positive")
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    state = tempfile.mkdtemp(prefix="aurora-foundation-perf-")
    host = subprocess.Popen([str(args.host.resolve()), "--scene", str(APP / "assets/lite.scene.json"),
        "--state-dir", state, "--instance-group", "foundation-perf", "--no-single-instance",
        "--start-minimized", "--no-activate", "--embedded-controller", "--no-plugin",
        "--control-port", str(port), "--allow-termination"], cwd=APP,
        stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    handle = connection = None
    try:
        for _ in range(100):
            try:
                connection = ControlConnection(port)
                connection.request({"command": "status"})
                break
            except OSError:
                time.sleep(.05)
        else:
            raise RuntimeError("benchmark host did not start")
        handle = K.OpenProcess(0x1000, False, host.pid)
        if not handle:
            raise C.WinError(C.get_last_error())
        request = connection.request
        results = []
        for mode in args.phases:
            request({"command": "minimizeWindow" if mode.startswith("minimized") else "restoreWindow"})
            time.sleep(.5)
            before = request({"command": "frameStats"})
            request({"command": "startFrameTrace"})
            cpu_before, start = cpu_ms(handle), time.perf_counter()
            latencies, updates = [], 0
            while time.perf_counter() - start < args.seconds:
                if mode in {"ping", "minimized-ping", "updates"}:
                    tick = time.perf_counter()
                    payload = {"command": "ping"} if mode != "updates" else {
                        "command": "setText", "node": "app-status", "text": f"Foundation update {updates}"}
                    response = request(payload)
                    assert response.get("ok"), response
                    latencies.append((time.perf_counter() - tick) * 1000)
                    updates += 1
                    time.sleep(max(0, .020 - (time.perf_counter() - tick)))
                else:
                    time.sleep(.05)
            duration = time.perf_counter() - start
            cpu_used = cpu_ms(handle) - cpu_before
            after = request({"command": "frameStats"})
            request({"command": "stopFrameTrace"})
            trace = request({"command": "frameTrace"})["frames"]
            timings = {}
            for key in ["layoutMicros", "paintMicros", "sceneMicros", "renderMicros"]:
                values = [frame[key] for frame in trace if frame.get("stage") == "queue-present"]
                timings[key] = dict(median=statistics.median(values), max=max(values)) if values else None
            counters = {key: after[key] - before[key] for key in ["ticks", "frames", "deferrals",
                "geometryUploads", "geometryUploadBytes", "atlasUploads", "baseBuilds", "layerBuilds"]}
            result = dict(mode=mode, seconds=duration, cpuMs=cpu_used,
                cpuOneCorePercent=cpu_used / (duration * 10), renderer=after["renderer"],
                fallbackReason=after["fallbackReason"], counters=counters, updates=updates,
                commandMedianMs=statistics.median(latencies) if latencies else None,
                commandMaxMs=max(latencies, default=None), frameTimings=timings)
            results.append(result)
            print(json.dumps(result), flush=True)
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(dict(host=str(args.host.resolve()), phases=results), indent=2))
        assert all(r["renderer"] == "Vulkan" for r in results), "benchmark encountered software fallback"
    finally:
        if handle:
            K.CloseHandle(handle)
        try:
            if connection:
                connection.request({"command": "close"})
        except Exception:
            pass
        if connection:
            connection.close()
        try:
            host.wait(timeout=5)
        except subprocess.TimeoutExpired:
            host.terminate()
            host.wait(timeout=5)


if __name__ == "__main__":
    main()
