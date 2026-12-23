#!/usr/bin/env python3
"""Watch Lite sources and rebuild the live controller/module generations.

The host window stays open. A successful module build atomically replaces
`build/conversation.dll`; the host module watcher swaps the next generation.
The controller plugin build follows the same path when the host runs with
`--plugin`.

By default the watcher rebuilds only the targets affected by the changed
source files (following `import` statements between local modules), so a
UI-only edit does not pay for a controller `dub build`. Changes that are only
compiled into the host executable are reported as a host-rebuild requirement
instead of being silently ignored. Edits to the watched scene file are
reloaded through the host control channel and reported as `live · scene` or
`live · scene error`.
"""
from __future__ import annotations

import argparse
import datetime
import json
import os
import pathlib
import re
import socket
import subprocess
import sys
import time

APP = pathlib.Path(__file__).resolve().parents[1]
AURORA = APP.parents[1]
CORE = AURORA / "aurora-host-core"
BUILD = APP / "build"
MODULE = BUILD / "conversation.dll"
SESSIONS = BUILD / "sessions.dll"
COMMANDS = BUILD / "commands.dll"
SETTINGS = BUILD / "settings.dll"
CONTROLLER = BUILD / "opencode-lite-v2-controller.dll"
STATUS = BUILD / "live-status.json"
SCENE = APP / "assets" / "lite.scene.json"
DUB = os.environ.get("DUB", "dub")
COMPILER = os.environ.get("DC", "dmd")
PYTHON = sys.executable

FRAMEWORK_ROOTS = (
    AURORA / "aurora-d" / "source",
    AURORA / "aurora-standard" / "source",
)
WATCH_ROOTS = (APP / "source", CORE / "source") + FRAMEWORK_ROOTS
HOST_ROOTS = (CORE / "source",) + FRAMEWORK_ROOTS
TARGET_ORDER = ("conversation", "sessions", "commands", "settings",
                "controller")
TARGET_ENTRIES = {
    "conversation": ("conversation_module.d",),
    "sessions": ("sessions_module.d",),
    "commands": ("commands_module.d",),
    "settings": ("settings_module.d",),
    "controller": ("plugin_entry.d", "plugin_main.d", "controller_main.d"),
}
TARGET_ARTIFACTS = {
    "conversation": MODULE,
    "sessions": SESSIONS,
    "commands": COMMANDS,
    "settings": SETTINGS,
    "controller": CONTROLLER,
}
MODULE_PATTERN = re.compile(r"(?m)^\s*module\s+([A-Za-z_][\w.]*)\s*;")
IMPORT_PATTERN = re.compile(
    r"(?m)^\s*(?:(?:public|private|protected|package|static)\s+)?import\s+"
    r"([A-Za-z_][\w.]*(?:\s*,\s*[A-Za-z_][\w.]*)*)\s*(?::|;)")


def stamp() -> tuple:
    values = []
    for root in WATCH_ROOTS:
        if not root.is_dir():
            continue
        for path in sorted(root.rglob("*.d")):
            try:
                stat = path.stat()
            except OSError:
                continue
            values.append((str(path), stat.st_mtime_ns, stat.st_size))
    return tuple(values)


def changed_paths(previous: tuple, current: tuple) -> list[pathlib.Path]:
    before = {entry[0]: (entry[1], entry[2]) for entry in previous}
    after = {entry[0]: (entry[1], entry[2]) for entry in current}
    changed = []
    for path, value in after.items():
        if before.get(path) != value:
            changed.append(pathlib.Path(path))
    for path in before:
        if path not in after:
            changed.append(pathlib.Path(path))
    return changed


def read_graph() -> tuple[dict[str, pathlib.Path],
                          dict[pathlib.Path, set[str]]]:
    files = []
    for root in WATCH_ROOTS:
        if root.is_dir():
            files.extend(sorted(root.rglob("*.d")))
    by_module: dict[str, pathlib.Path] = {}
    texts: dict[pathlib.Path, str] = {}
    for path in files:
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        resolved = path.resolve()
        texts[resolved] = text
        match = MODULE_PATTERN.search(text)
        if match:
            by_module[match.group(1)] = resolved
    edges: dict[pathlib.Path, set[str]] = {}
    for resolved, text in texts.items():
        deps: set[str] = set()
        for match in IMPORT_PATTERN.finditer(text):
            for name in match.group(1).split(","):
                deps.add(name.strip())
        edges[resolved] = deps
    return by_module, edges


def closure(entries: list[pathlib.Path],
            by_module: dict[str, pathlib.Path],
            edges: dict[pathlib.Path, set[str]]) -> set[pathlib.Path]:
    seen: set[pathlib.Path] = set()
    stack = [path.resolve() for path in entries]
    while stack:
        path = stack.pop()
        if path in seen:
            continue
        seen.add(path)
        for name in edges.get(path, ()):
            target = by_module.get(name)
            if target is not None and target not in seen:
                stack.append(target)
    return seen


def target_closures() -> dict[str, set[pathlib.Path]]:
    by_module, edges = read_graph()
    closures: dict[str, set[pathlib.Path]] = {}
    for target, entries in TARGET_ENTRIES.items():
        paths = [APP / "source" / entry for entry in entries]
        closures[target] = closure([path for path in paths if path.is_file()],
                                   by_module, edges)
    return closures


def _is_within(path: pathlib.Path, root: pathlib.Path) -> bool:
    try:
        path.resolve().relative_to(root.resolve())
        return True
    except ValueError:
        return False


def affected(changed: list[pathlib.Path]) -> tuple[list[str],
                                                   list[pathlib.Path]]:
    closures = target_closures()
    matched_targets: set[str] = set()
    host_only: list[pathlib.Path] = []
    for path in changed:
        resolved = path.resolve()
        matched = [target for target, files in closures.items()
                   if resolved in files]
        if matched:
            matched_targets.update(matched)
        elif not path.exists() and any(
                _is_within(resolved, root) for root in WATCH_ROOTS):
            # A removed file cannot be mapped through the current graph; a
            # safe rebuild of every live target surfaces any broken imports.
            matched_targets.update(TARGET_ORDER)
        if any(_is_within(resolved, root) for root in WATCH_ROOTS):
            # Host-core and framework code is also compiled into the host
            # executable, so a change there needs a host relink even when a
            # live target (the controller plugin) is rebuilt too.
            if not matched or any(
                    _is_within(resolved, root) for root in HOST_ROOTS):
                host_only.append(resolved)
    targets = [target for target in TARGET_ORDER if target in matched_targets]
    return targets, host_only


def stale_targets() -> list[str]:
    """Targets whose artifact is missing or older than a source it compiles."""
    closures = target_closures()
    stale: list[str] = []
    for target in TARGET_ORDER:
        artifact = TARGET_ARTIFACTS[target]
        try:
            built = artifact.stat().st_mtime_ns
        except OSError:
            stale.append(target)
            continue
        for source in closures[target]:
            try:
                if source.stat().st_mtime_ns > built:
                    stale.append(target)
                    break
            except OSError:
                continue
    return stale


def write_status(state: str, target: str, error: str = "",
                 generation: int | None = None,
                 sessions_generation: int | None = None,
                 targets: list[str] | None = None,
                 host_rebuild: list[str] | None = None) -> None:
    BUILD.mkdir(parents=True, exist_ok=True)
    document = {
        "state": state,
        "target": target,
        "targets": targets if targets is not None else [],
        "generation": generation,
        "sessions_generation": sessions_generation,
        "host_rebuild": host_rebuild if host_rebuild else [],
        "error": error,
        "updated": datetime.datetime.now().isoformat(timespec="seconds"),
    }
    text = json.dumps(document, indent=2) + "\n"
    temp = STATUS.with_name(
        f"{STATUS.name}.{os.getpid()}.{time.monotonic_ns()}.tmp")
    for attempt in range(40):
        try:
            temp.write_text(text, encoding="utf-8")
            os.replace(temp, STATUS)
            return
        except OSError:
            if attempt == 39:
                try:
                    temp.unlink()
                except OSError:
                    pass
                print(f"[live] could not update {STATUS.name}", file=sys.stderr)
                return
            time.sleep(0.05)


def control(port: int, command: str, **fields) -> dict | None:
    if port == 0:
        return None
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.5) as sock:
            payload = {"id": 1, "command": command}
            payload.update(fields)
            sock.sendall((json.dumps(payload) + "\n").encode())
            buffer = b""
            for line in sock.makefile("rb"):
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
    except OSError:
        return None
    return None


def status_label(port: int, text: str) -> None:
    control(port, "setText", node="live-status", text=text)


def module_generation(port: int, node: str) -> int | None:
    response = control(port, "moduleState", node=node)
    if response and response.get("ok"):
        generation = response.get("generation")
        if isinstance(generation, int):
            return generation
    return None


def build_module(probe: bool) -> tuple[bool, str]:
    command = [PYTHON, "-B", "tools/build_conversation_module.py",
               "--out", str(MODULE)]
    if probe:
        command.append("--probe")
    try:
        completed = subprocess.run(command, cwd=APP, capture_output=True,
                                   text=True, timeout=300)
    except Exception as error:
        return False, str(error)
    if completed.returncode != 0:
        return False, (completed.stdout + completed.stderr).strip()[-3000:]
    return True, ""


def build_controller() -> tuple[bool, str]:
    try:
        completed = subprocess.run(
            [DUB, "build", "--config=plugin", f"--compiler={COMPILER}"],
            cwd=APP, capture_output=True, text=True, timeout=900)
    except Exception as error:
        return False, str(error)
    if completed.returncode != 0:
        return False, (completed.stdout + completed.stderr).strip()[-3000:]
    return True, ""


def build_sessions() -> tuple[bool, str]:
    try:
        completed = subprocess.run(
            [PYTHON, "-B", "tools/build_sessions_module.py",
             "--out", str(SESSIONS)],
            cwd=APP, capture_output=True, text=True, timeout=300)
    except Exception as error:
        return False, str(error)
    if completed.returncode != 0:
        return False, (completed.stdout + completed.stderr).strip()[-3000:]
    return True, ""


def build_commands() -> tuple[bool, str]:
    try:
        completed = subprocess.run(
            [PYTHON, "-B", "tools/build_commands_module.py",
             "--out", str(COMMANDS)],
            cwd=APP, capture_output=True, text=True, timeout=300)
    except Exception as error:
        return False, str(error)
    if completed.returncode != 0:
        return False, (completed.stdout + completed.stderr).strip()[-3000:]
    return True, ""


def build_settings() -> tuple[bool, str]:
    try:
        completed = subprocess.run(
            [PYTHON, "-B", "tools/build_settings_module.py",
             "--out", str(SETTINGS)],
            cwd=APP, capture_output=True, text=True, timeout=300)
    except Exception as error:
        return False, str(error)
    if completed.returncode != 0:
        return False, (completed.stdout + completed.stderr).strip()[-3000:]
    return True, ""


def build_targets(targets: list[str], target_label: str, probe: bool,
                  port: int,
                  host_only: list[pathlib.Path] | None = None) -> bool:
    host_only = host_only or []
    if host_only:
        names = ", ".join(path.name for path in host_only[:6])
        print("[live] host rebuild required for: " + names, file=sys.stderr)

    write_status("building", target_label, targets=targets,
                 host_rebuild=[str(path) for path in host_only])
    status_label(port, "live · building")
    errors = []
    if "conversation" in targets:
        ok, error = build_module(probe)
        if not ok:
            errors.append("conversation: " + error)
    if "sessions" in targets:
        ok, error = build_sessions()
        if not ok:
            errors.append("sessions: " + error)
    if "commands" in targets:
        ok, error = build_commands()
        if not ok:
            errors.append("commands: " + error)
    if "settings" in targets:
        ok, error = build_settings()
        if not ok:
            errors.append("settings: " + error)
    if "controller" in targets:
        ok, error = build_controller()
        if not ok:
            errors.append("controller: " + error)
    if errors:
        message = "\n\n".join(errors)
        write_status("error", target_label, message, targets=targets,
                     host_rebuild=[str(path) for path in host_only])
        status_label(port, "live · error")
        print("[live] build failed:\n" + message, file=sys.stderr)
        return False

    generation = module_generation(port, "conversation-widget") \
        if "conversation" in targets else None
    sessions_generation = module_generation(port, "session-list") \
        if "sessions" in targets else None
    write_status("live", target_label, "", generation, sessions_generation,
                 targets=targets,
                 host_rebuild=[str(path) for path in host_only])
    if generation is not None and sessions_generation is not None:
        status_label(port, f"live · gen {generation}/{sessions_generation}")
        print(f"[live] {target_label}: conversation {generation}, rail "
              f"{sessions_generation}")
    elif generation is not None:
        status_label(port, f"live · gen {generation}")
        print(f"[live] {target_label}: generation {generation}")
    elif sessions_generation is not None:
        status_label(port, f"live · rail {sessions_generation}")
        print(f"[live] {target_label}: rail generation {sessions_generation}")
    elif targets == ["commands"]:
        status_label(port, "live · commands")
        print("[live] commands: updated")
    elif targets == ["settings"]:
        status_label(port, "live · settings")
        print("[live] settings: updated")
    elif targets == ["controller"]:
        status_label(port, "live · controller")
        print("[live] controller: updated")
    else:
        status_label(port, "live · ready")
        print(f"[live] {target_label}: updated")
    return True


def run_build(target: str, probe: bool, port: int,
              changed: list[pathlib.Path] | None = None) -> bool:
    if target == "auto" and changed is None:
        target = "all"
    host_only: list[pathlib.Path] = []
    if target == "auto":
        targets, host_only = affected(changed or [])
        if not targets:
            if host_only:
                names = ", ".join(path.name for path in host_only[:6])
                message = "host rebuild required for: " + names
                write_status("host", "host", message,
                             host_rebuild=[str(path) for path in host_only])
                status_label(port, "live · host rebuild")
                print("[live] " + message, file=sys.stderr)
            return True
        target_label = ",".join(targets)
    elif target == "all":
        targets = list(TARGET_ORDER)
        target_label = "all"
    else:
        targets = [target]
        target_label = target
    return build_targets(targets, target_label, probe, port, host_only)


def scene_stamp(path: pathlib.Path):
    try:
        stat = path.stat()
    except OSError:
        return None
    return (str(path), stat.st_mtime_ns, stat.st_size)


def reload_scene(port: int, path: pathlib.Path,
                 attempts: int = 3) -> dict | None:
    if not path.is_file():
        return {"ok": False, "error": f"scene file is missing: {path}"}
    if not (control(port, "ping") or {}).get("ok"):
        return None
    last = "scene reload failed"
    for _ in range(attempts):
        response = control(port, "reload")
        if response is None:
            return None
        if response.get("ok"):
            return response
        last = str(response.get("error") or last)
        time.sleep(0.15)
    return {"ok": False, "error": last}


def handle_scene_change(port: int, path: pathlib.Path) -> None:
    response = reload_scene(port, path)
    if response is None:
        write_status("scene", "scene", "", targets=[])
        print(f"[live] scene changed: {path.name} (no host on control port "
              f"{port}; saved scene reloads when a host is attached)",
              flush=True)
        return
    if response.get("ok"):
        write_status("scene", "scene", "", targets=[])
        status_label(port, "live · scene")
        print(f"[live] scene reloaded: {response.get('scene', path.name)}",
              flush=True)
        return
    message = str(response.get("error") or "scene reload failed")
    write_status("scene-error", "scene", message, targets=[])
    status_label(port, "live · scene error")
    print("[live] scene reload failed: " + message, file=sys.stderr)


def watch(target: str, port: int, probe: bool = False,
          poll: float = 0.25, debounce: float = 0.25,
          seconds: float = 0.0,
          scene: str | pathlib.Path | None = None) -> int:
    scene_path = pathlib.Path(scene) if scene else SCENE
    if not scene_path.is_absolute():
        scene_path = APP / scene_path
    previous = stamp()
    previous_scene = scene_stamp(scene_path)
    deadline = time.monotonic() + seconds if seconds > 0 else None
    response = control(port, "ping")
    if response and response.get("ok"):
        print(f"[live] attached to host on control port {port}", flush=True)
    else:
        print(f"[live] no host on control port {port}; builds still write "
              "artifacts for an attached or later host", flush=True)
    print(f"[live] watching {APP / 'source'}, {CORE / 'source'}, framework "
          f"sources, and {scene_path.name} (target={target})", flush=True)
    stale = stale_targets() if target == "auto" else []
    if stale:
        print(f"[live] rebuilding stale targets: {', '.join(stale)}",
              flush=True)
        build_targets(stale, ",".join(stale), probe, port)
    while deadline is None or time.monotonic() < deadline:
        time.sleep(poll)
        current = stamp()
        current_scene = scene_stamp(scene_path)
        if current == previous and current_scene == previous_scene:
            continue
        time.sleep(debounce)
        current = stamp()
        current_scene = scene_stamp(scene_path)
        if current != previous:
            changed = changed_paths(previous, current)
            previous = current
            run_build(target, probe, port, changed)
        if current_scene != previous_scene:
            previous_scene = current_scene
            handle_scene_change(port, scene_path)
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--once", action="store_true",
                        help="build once and exit")
    parser.add_argument("--seconds", type=float, default=0.0,
                        help="watch for this many seconds (0 = forever)")
    parser.add_argument("--target",
                        choices=("auto", "all", "conversation", "sessions",
                                 "commands", "settings", "controller"),
                        default="auto")
    parser.add_argument("--port", type=int, default=8792,
                        help="host control port for the live-status label")
    parser.add_argument("--scene", default=str(SCENE),
                        help="scene file watched for live reload feedback")
    parser.add_argument("--poll", type=float, default=0.25)
    parser.add_argument("--debounce", type=float, default=0.25)
    parser.add_argument("--probe", action="store_true",
                        help="build the visual live-swap probe marker")
    parser.add_argument("--changed", action="append", default=[],
                        help="with --once: treat this path as changed "
                             "(repeatable; auto target selection)")
    args = parser.parse_args()

    if args.once:
        changed = None
        if args.changed:
            changed = []
            for item in args.changed:
                path = pathlib.Path(item)
                if not path.is_absolute():
                    path = APP / path
                changed.append(path)
        elif args.target == "auto":
            args.target = "all"
        return 0 if run_build(args.target, args.probe, args.port,
                              changed) else 1

    try:
        return watch(args.target, args.port, args.probe, args.poll,
                     args.debounce, args.seconds, args.scene)
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
