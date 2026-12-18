"""Shared runner for generated native host applications.

Scenes reload in the host. Successful reloads emit `sceneReloaded`; the
controller refreshes by calling `on_scene_reloaded(host, state)` when the app
defines it, otherwise `restore(host, state)`. Application code reloads in this
controller process; the host PID and domain-state dictionary survive both kinds
of edit. Short transient parse failures are retried without advancing the
reload timestamp.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import time
import types

from host_session import Host

AURORA = Path(__file__).resolve().parents[2]


def build_host() -> Path:
    digest = hashlib.sha256()
    digest.update(b"Aurora host optimized runtime revision 1")
    for package in ("aurora-d", "aurora-standard", "aurora-host-core", "aurora-host"):
        folder = AURORA / package
        paths = [folder / "dub.json"]
        for sub in ("source", "assets"):
            paths.extend(sorted((folder / sub).rglob("*")))
        for path in paths:
            if path.is_file():
                digest.update(path.relative_to(AURORA).as_posix().encode())
                digest.update(path.read_bytes())
    output = AURORA / "aurora-host/build" / ("runtime-" + digest.hexdigest()[:16])
    exe = output / ("aurora-host.exe" if os.name == "nt" else "aurora-host")
    if not exe.is_file():
        output.mkdir(parents=True, exist_ok=True)
        with (output / "build.log").open("w", encoding="utf-8") as log:
            result = subprocess.run([os.environ.get("DUB", "dub"), "build", "--config=host", "--build=release",
                "--compiler=" + os.environ.get("DC", "dmd"), "--dest=" + str(output)],
                cwd=AURORA / "aurora-host", stdout=log, stderr=subprocess.STDOUT)
        if result.returncode or not exe.is_file():
            raise RuntimeError(f"Host build failed; see {output / 'build.log'}")
    return exe


def save(path: Path, value: dict) -> None:
    temp = path.with_suffix(".tmp")
    temp.write_text(json.dumps(value, indent=2), encoding="utf-8")
    for attempt in range(20):
        try:
            os.replace(temp, path)
            return
        except PermissionError:
            if attempt == 19:
                raise
            time.sleep(.025)  # a Windows reader can briefly deny delete sharing


def load_app(path: Path) -> types.ModuleType:
    # Compile fresh source; timestamp-granularity .pyc reuse cannot delay edits.
    module = types.ModuleType("aurora_application")
    module.__file__ = str(path)
    exec(compile(path.read_text(encoding="utf-8"), str(path), "exec"), module.__dict__)
    return module


def main(project: Path) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", type=Path)
    parser.add_argument("--state-dir", type=Path)
    parser.add_argument("--control-port", type=int, default=0)
    parser.add_argument("--minimized", action="store_true", help="isolated diagnostic launch")
    args = parser.parse_args()
    output = project / "build"
    output.mkdir(exist_ok=True)
    state_dir = args.state_dir or output
    state_dir.mkdir(parents=True, exist_ok=True)
    state_path = state_dir / "state.json"
    state = json.loads(state_path.read_text(encoding="utf-8")) if state_path.exists() else {}
    app_path = project / "app.py"
    app = load_app(app_path)
    stamp = app_path.stat().st_mtime_ns
    failed_stamp = None
    failed_attempts = 0
    retry_at = 0.0
    max_reload_attempts = 3
    reload_retry_delay = 0.15
    generation, reload_error = 1, ""
    port = args.control_port
    if not port:
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
    host = Host(project / "scene.json", exe=args.host or build_host(), watch=True,
                minimized=args.minimized, extra_args=("--listen", str(port)),
                disposable=args.minimized)
    metadata = dict(controllerPid=os.getpid(), hostPid=host.process.pid, port=port,
                    executable=str(host.exe), generation=generation, reloadError=reload_error)
    try:
        status = host.request("status")
        if status["renderer"] != "Vulkan":
            raise RuntimeError("Host renderer fallback: " + status.get("rendererFallbackReason", "unknown"))
        app.restore(host, state)
        saved = json.dumps(state, sort_keys=True)
        save(output / "live.json", metadata)
        print(f"Running {project.name}; host PID {host.process.pid}", flush=True)
        while host.process.poll() is None:
            try:
                event = host.pop_event(lambda event: True, timeout=.2)
            except TimeoutError:
                event = None
            if event:
                if event.get("event") == "sceneReloaded":
                    try:
                        hook = getattr(app, "on_scene_reloaded", None)
                        if hook is not None:
                            hook(host, state)
                        else:
                            app.restore(host, state)
                    except Exception as error:
                        print(f"Application scene reload restore failed: {error}", file=sys.stderr, flush=True)
                else:
                    app.handle(host, state, event)
                current_state = json.dumps(state, sort_keys=True)
                if current_state != saved:
                    save(state_path, state)
                    saved = current_state
            current = app_path.stat().st_mtime_ns
            if current != stamp:
                should_attempt = True
                if failed_stamp == current:
                    if failed_attempts >= max_reload_attempts or time.monotonic() < retry_at:
                        should_attempt = False
                if should_attempt:
                    try:
                        candidate = load_app(app_path)
                        candidate.restore(host, state)
                        app, generation, reload_error = candidate, generation + 1, ""
                        stamp = current
                        failed_stamp = None
                        failed_attempts = 0
                        metadata.update(generation=generation, reloadError=reload_error)
                        save(output / "live.json", metadata)
                    except Exception as error:
                        if failed_stamp != current:
                            failed_stamp = current
                            failed_attempts = 0
                        failed_attempts += 1
                        retry_at = time.monotonic() + reload_retry_delay
                        message = str(error)
                        if message != reload_error:
                            reload_error = message
                            metadata.update(generation=generation, reloadError=reload_error)
                            save(output / "live.json", metadata)
                            print(f"Application reload retained the last good version: {error}", file=sys.stderr, flush=True)
    except KeyboardInterrupt:
        pass
    finally:
        save(state_path, state)
        host.close()
    return 0
