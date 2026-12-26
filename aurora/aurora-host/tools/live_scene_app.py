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
import inspect
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import time
import types

from host_session import AttachedHost, Host, LiveWorkflowViolation
from live_files import staging

AURORA = Path(__file__).resolve().parents[2]


def runtime_executable() -> Path:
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
    return output / ("aurora-host.exe" if os.name == "nt" else "aurora-host")


def build_host() -> Path:
    exe = runtime_executable()
    if not exe.is_file():
        output = exe.parent
        output.mkdir(parents=True, exist_ok=True)
        with (output / "build.log").open("w", encoding="utf-8") as log:
            result = subprocess.run([os.environ.get("DUB", "dub"), "build", "--config=host", "--build=release",
                "--compiler=" + os.environ.get("DC", "dmd"), "--dest=" + str(output)],
                cwd=AURORA / "aurora-host", stdout=log, stderr=subprocess.STDOUT)
        if result.returncode or not exe.is_file():
            raise RuntimeError(f"Host build failed; see {output / 'build.log'}")
    return exe


def runtime_update_violation(metadata: dict, desired_executable: Path) -> str:
    stored = str(metadata.get("executable") or "")
    if not stored:
        return ""
    try:
        same = Path(stored).resolve() == Path(desired_executable).resolve()
    except Exception:
        same = str(stored) == str(desired_executable)
    if same:
        return ""
    host_pid = metadata.get("hostPid", "unknown")
    return (
        "Live development violation: running host PID "
        f"{host_pid} uses {stored}, while current source resolves to "
        f"{desired_executable}. Relaunching the visible host to apply a "
        "changed runtime is not allowed during live development; keep the "
        "host PID/window alive, apply app/scene changes via live reload and "
        "swappable UI modules/controllers, and fix the live-update path "
        "instead of restarting the program."
    )


def attach_existing(output: Path):
    metadata_path = output / "live.json"
    if not metadata_path.exists():
        return None, None
    try:
        metadata = json.loads(metadata_path.read_text(encoding="utf-8"))
        port = int(metadata.get("port") or 0)
        host_pid = int(metadata.get("hostPid") or 0)
        executable = metadata.get("executable") or ""
    except Exception:
        return None, None
    if port <= 0:
        return None, None
    host = None
    try:
        host = AttachedHost(
            port,
            executable=Path(executable) if executable else None,
            host_pid=host_pid,
            timeout=1.0,
        )
        status = host.request("status")
        if status.get("scenePath") and Path(status["scenePath"]).resolve() != (
                output.parent / "scene.json").resolve():
            raise LiveWorkflowViolation("The recorded port belongs to another project.")
        if status.get("renderer") != "Vulkan":
            raise LiveWorkflowViolation("Attached host is using " + str(status.get("renderer")))
        return host, metadata
    except LiveWorkflowViolation:
        host.close(close_host=False)
        raise
    except Exception:
        if host is not None:
            try:
                host.close(close_host=False)
            except Exception:
                pass
        return None, None


def refuse_if_live_host_running(output: Path,
                                purpose: str = "verification") -> None:
    existing, metadata = attach_existing(output)
    if existing is None:
        return
    existing.close(close_host=False)
    host_pid = (metadata or {}).get("hostPid", "unknown")
    raise LiveWorkflowViolation(
        f"live development host (PID {host_pid}) is already running; "
        f"refusing to launch or close a {purpose} host while live "
        "development is active")


def save(path: Path, value: dict) -> None:
    with staging(path) as temp:
        temp.write_text(json.dumps(value, indent=2), encoding="utf-8")


def load_app(path: Path) -> types.ModuleType:
    # Compile fresh source; timestamp-granularity .pyc reuse cannot delay edits.
    module = types.ModuleType("aurora_application")
    module.__file__ = str(path)
    exec(compile(path.read_text(encoding="utf-8"), str(path), "exec"), module.__dict__)
    for name, count in (("restore", 2), ("handle", 3), ("on_scene_reloaded", 2)):
        if name == "on_scene_reloaded" and not hasattr(module, name):
            continue
        callback = getattr(module, name, None)
        if not callable(callback) or inspect.iscoroutinefunction(callback):
            raise TypeError(f"app.py needs a synchronous {name} callback")
        inspect.signature(callback).bind(*([None] * count))
    return module


def run_controller(host, state, state_path, app_path, metadata):
    """Commit a generation only after restoring a private JSON state snapshot."""
    live_path = app_path.parent / "build/live.json"
    # Publish the connection before executing application code. A broken
    # first restore must leave an addressable host and a live repair loop.
    app = stamp = None
    saved = json.dumps(state, sort_keys=True)
    save(live_path, metadata)
    failed_stamp, attempts, next_check = None, 0, 0.0

    def report(key, message):
        if metadata.get(key, "") != message:
            metadata[key] = message
            save(live_path, metadata)
            if message:
                print(f"{key}: {message}", file=sys.stderr, flush=True)

    def commit(value):
        nonlocal saved
        encoded = json.dumps(value, sort_keys=True)
        if app is None or encoded != saved:
            save(state_path, value)
            saved = encoded

    while host.process.poll() is None:
        try:
            event = host.pop_event(lambda event: True, timeout=.1) if next_check else None
        except TimeoutError:
            event = None
        if event and app is not None:
            try:
                if event.get("event") == "sceneReloaded":
                    getattr(app, "on_scene_reloaded", app.restore)(host, state)
                else:
                    app.handle(host, state, event)
                commit(state)
                report("controllerError", "")
            except Exception as error:
                state.clear()
                state.update(json.loads(saved))
                report("controllerError", str(error))

        now = time.monotonic()
        if now < next_check:
            continue
        next_check = now + .1
        try:
            info = app_path.stat()
        except OSError as error:
            # Editors may unlink and replace the file in separate operations.
            if app is None:
                report("reloadError", str(error))
            continue
        current = (info.st_mtime_ns, info.st_size)
        if current == stamp:
            failed_stamp, attempts = None, 0
            report("reloadError", "")
            continue
        if current != failed_stamp:
            attempts = 0
        elif attempts >= 3:
            continue

        candidate = None
        try:
            candidate = load_app(app_path)
            trial = json.loads(saved)
            candidate.restore(host, trial)
            commit(trial)
        except Exception as error:
            failed_stamp, attempts = current, attempts + 1
            next_check = time.monotonic() + .15
            if candidate is not None and app is not None:
                # Restore the previous projection after a partially applied UI.
                try:
                    app.restore(host, json.loads(saved))
                except Exception as restore_error:
                    report("controllerError", str(restore_error))
            report("reloadError", str(error))
            continue
        state.clear()
        state.update(trial)
        app, stamp = candidate, current
        metadata.update(generation=metadata["generation"] + 1, reloadError="", controllerError="")
        save(live_path, metadata)


def main(project: Path) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", type=Path)
    parser.add_argument("--state-dir", type=Path)
    parser.add_argument("--control-port", type=int, default=0)
    parser.add_argument("--minimized", action="store_true", help="isolated diagnostic launch")
    parser.add_argument("--attach", action="store_true",
                        help="attach to a running live host; never launch a replacement")
    parser.add_argument("--close-host-on-exit", action="store_true",
                        help="explicit cleanup for disposable runs; normal live development keeps the host")
    args = parser.parse_args()
    if args.close_host_on_exit and not args.minimized:
        raise LiveWorkflowViolation(
            "live development violation: --close-host-on-exit is reserved for "
            "disposable minimized runs; refusing to close the live host")
    output = project / "build"
    output.mkdir(exist_ok=True)
    # A second runner must not subscribe to the same actions and write the
    # same state independently. The OS releases this lock on controller loss.
    with (output / "controller.lock").open("a+b") as lock:
        try:
            if os.name == "nt":
                import msvcrt
                lock.seek(0)
                msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                import fcntl
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as error:
            raise LiveWorkflowViolation(
                f"{project.name} already has a controller. Use build/live.json to inspect it."
            ) from error
        return run_project(project, output, args)


def run_project(project, output, args):
    state_dir = args.state_dir or output
    state_dir.mkdir(parents=True, exist_ok=True)
    state_path = state_dir / "state.json"
    state = json.loads(state_path.read_text(encoding="utf-8")) if state_path.exists() else {}
    app_path = project / "app.py"
    existing, existing_metadata = attach_existing(output)
    owned = False
    if existing is not None:
        desired = Path(args.host).resolve() if args.host else runtime_executable().resolve()
        violation = runtime_update_violation(existing_metadata or {}, desired)
        if violation:
            existing.close(close_host=False)
            try:
                save(output / "live-violation.json", dict(
                    hostPid=(existing_metadata or {}).get("hostPid"),
                    runningExecutable=(existing_metadata or {}).get("executable", ""),
                    desiredExecutable=str(desired),
                    message=violation,
                ))
            except Exception:
                pass
            raise LiveWorkflowViolation(violation)
        host = existing
        port = host.port
        executable = str((existing_metadata or {}).get("executable") or desired)
        host_pid = int((existing_metadata or {}).get("hostPid") or host.process.pid)
        attached = True
    else:
        if args.attach:
            raise LiveWorkflowViolation(
                "Live development violation: --attach requested but no running "
                "live host was found; refusing to launch a replacement window."
            )
        port = args.control_port
        if not port:
            with socket.socket() as sock:
                sock.bind(("127.0.0.1", 0))
                port = sock.getsockname()[1]
        host = Host(project / "scene.json", exe=args.host or build_host(), watch=True,
                    minimized=args.minimized, extra_args=("--listen", str(port)),
                    disposable=args.minimized)
        executable = str(host.exe)
        host_pid = int(host.process.pid)
        owned = True
        attached = False
    metadata = dict(controllerPid=os.getpid(), hostPid=host_pid, port=port,
                    executable=executable, generation=0, reloadError="", controllerError="")
    try:
        status = host.request("status")
        if status["renderer"] != "Vulkan":
            raise RuntimeError("Host renderer fallback: " + status.get("rendererFallbackReason", "unknown"))
        print(f"{'Attached to' if attached else 'Running'} {project.name}; "
              f"host PID {host_pid}", flush=True)
        run_controller(host, state, state_path, app_path, metadata)
    except KeyboardInterrupt:
        pass
    finally:
        host.close(close_host=owned and args.close_host_on_exit)
    return 0
