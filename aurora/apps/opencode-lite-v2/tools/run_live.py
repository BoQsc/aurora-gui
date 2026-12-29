#!/usr/bin/env python3
"""Launch Lite with the live controller plugin and all UI-module sidecars.

Pass `--watch` to run the dependency-aware source watcher beside the host in
the same command. When a live host is already reachable on the control port,
`--watch` attaches the watcher to it instead of opening another window.
"""
from __future__ import annotations

import argparse
import pathlib
import subprocess
import sys
import threading
import time

APP = pathlib.Path(__file__).resolve().parents[1]
HOST = APP / "build" / "aurora-opencode-lite-v2-host.exe"
NEXT_HOST = APP / "build" / "next-host" / "build" / HOST.name
PLUGIN = APP / "build" / "opencode-lite-v2-controller.dll"
SCENE = APP / "assets" / "lite.scene.json"
MODULES = ["conversation.dll", "sessions.dll", "commands.dll", "settings.dll"]


def _live_dev():
    tools = str(pathlib.Path(__file__).resolve().parent)
    if tools not in sys.path:
        sys.path.insert(0, tools)
    import live_dev
    return live_dev


def host_reachable(port: int) -> bool:
    if port <= 0:
        return False
    response = _live_dev().control(port, "ping")
    return bool(response and response.get("ok"))


def newest_host() -> pathlib.Path:
    if NEXT_HOST.is_file() and (not HOST.is_file() or
                                NEXT_HOST.stat().st_mtime_ns > HOST.stat().st_mtime_ns):
        return NEXT_HOST
    return HOST


def promote_staged_host(attempts: int = 40, delay: float = 0.25) -> None:
    """Promote a newer staged host, retrying brief Windows file locks."""
    from windows_processes import running_image_at
    if running_image_at(HOST):
        return
    last_error = None
    for attempt in range(attempts):
        try:
            NEXT_HOST.replace(HOST)
            return
        except PermissionError as error:
            last_error = error
            if attempt + 1 < attempts:
                time.sleep(delay)
    raise last_error


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scene", default=str(SCENE))
    parser.add_argument("--state-dir", default="")
    parser.add_argument("--control-port", default="8792")
    parser.add_argument("--stage-host", action="store_true",
                        help="build the native host for the next launch without touching the live EXE")
    parser.add_argument("--watch", action="store_true",
                        help="also watch sources and rebuild live targets; "
                             "attaches to an already-running host")
    parser.add_argument("args", nargs=argparse.REMAINDER)
    options = parser.parse_args()
    if options.stage_host:
        dev = _live_dev()
        return subprocess.call([dev.DUB, "build", "--config=host-lite",
                                f"--compiler={dev.COMPILER}", f"--dest={NEXT_HOST.parents[1]}"],
                               cwd=APP)
    try:
        port = int(options.control_port)
    except ValueError:
        parser.error("--control-port must be an integer")
    if options.watch and host_reachable(port):
        print(f"live host already running on control port {port}; "
              "attaching the source watcher", flush=True)
        try:
            return _live_dev().watch("auto", port, scene=options.scene)
        except KeyboardInterrupt:
            return 0
    # Keep @exe sidecars beside the normal host. Promotion is atomic and
    # happens only at launch, never while attaching to a working window.
    if newest_host() == NEXT_HOST and not host_reachable(port):
        promote_staged_host()
    for path in [HOST, PLUGIN, *[APP / "build" / name for name in MODULES]]:
        if not path.is_file():
            print(f"missing live artifact: {path}", file=sys.stderr)
            return 1
    command = [
        str(HOST), "--scene", options.scene,
        "--plugin", str(PLUGIN),
        "--instance-group", "lite-live",
        "--control-port", options.control_port,
        "--allow-termination",
    ]
    if options.state_dir:
        command += ["--state-dir", options.state_dir]
    command += options.args
    # Let the source watcher detach without propagating Ctrl+C to the app.
    host = subprocess.Popen(command, cwd=str(APP),
                            creationflags=getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0))

    def start_watcher() -> None:
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline and host.poll() is None:
            if host_reachable(port):
                break
            time.sleep(0.05)
        if host.poll() is None:
            print("[run_live] source watcher attached", flush=True)
            _live_dev().watch("auto", port, scene=options.scene)

    if options.watch:
        threading.Thread(target=start_watcher, daemon=True).start()
    try:
        return host.wait()
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
