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
import subprocess
import sys
import time
import tempfile

APP = pathlib.Path(__file__).resolve().parents[1]
AURORA = APP.parents[1]
sys.path.insert(0, str(AURORA / "aurora-host/tools"))
from live_files import change_waiter, source_stamp, staging
from host_session import WatchConnection
from build_ui_module import LiveModuleBuilder, Superseded, build_batch, prewarm, build_module as compile_module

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
    return source_stamp(WATCH_ROOTS)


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


# Retain only the current revision of each file, including its import edges.
_imports = {}


def read_graph(snapshot=None) -> tuple[dict[str, pathlib.Path],
                          dict[pathlib.Path, set[str]]]:
    by_module: dict[str, pathlib.Path] = {}
    edges: dict[pathlib.Path, set[str]] = {}
    current = {}
    if snapshot is None:
        snapshot = stamp()
    for filename, modified, size in snapshot:
        key = (filename, modified, size)
        entry = _imports.get(key)
        if entry is None:
            path = pathlib.Path(filename)
            try:
                text = path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            module = MODULE_PATTERN.search(text)
            deps = {name.strip() for match in IMPORT_PATTERN.finditer(text)
                    for name in match.group(1).split(",")}
            entry = path.resolve(), module.group(1) if module else None, deps
        current[key] = entry
        resolved, name, deps = entry
        if name:
            by_module[name] = resolved
        edges[resolved] = deps
    _imports.clear()
    _imports.update(current)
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


def target_closures(graph=None) -> dict[str, set[pathlib.Path]]:
    by_module, edges = graph or read_graph()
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


def affected(changed: list[pathlib.Path], graph=None) -> tuple[list[str],
                                                   list[pathlib.Path]]:
    graph = graph or read_graph()
    closures = target_closures(graph)
    host_files = closure([APP / "source" / "hostlite.d"], *graph)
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
            # Popup and module-only helpers live entirely in replaceable DLLs.
            # The plugin loader itself runs inside the executable.
            if (not matched or resolved.name == "pluginloader.d" or
                    (resolved in host_files and any(
                        _is_within(resolved, root) for root in HOST_ROOTS))):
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


def control(port: int | WatchConnection, command: str, **fields) -> dict | None:
    if isinstance(port, WatchConnection):
        return port.request(command, **fields)
    with WatchConnection(port) as client:
        return client.request(command, **fields)


def status_label(port: int, text: str) -> None:
    control(port, "setText", node="live-status", text=text)


def module_generation(port: int, node: str, published=False) -> int | None:
    response = control(port, "moduleState", node=node, published=published)
    if response and response.get("ok"):
        generation = response.get("generation")
        if isinstance(generation, int):
            return generation
    return None


def activated_generation(port: int, node: str, previous: int | None) -> int | None:
    """An atomic publish completes before the host's asynchronous reload."""
    if previous is None:
        return None
    deadline = time.monotonic() + .5
    hint = True
    while True:
        current = module_generation(port, node, published=hint)
        hint = False
        if current is None or current > previous:
            return current
        if time.monotonic() >= deadline:
            return None  # hidden or busy widget, never advertise a stale number
        time.sleep(.015)


class WatchBuilds:
    """Keep the current import graph and one support object per live widget."""

    def __init__(self, directory: str, snapshot):
        self.directory = pathlib.Path(directory)
        self.snapshot = snapshot
        self.graph = read_graph(snapshot)
        self.builders = {}

    def builder(self, target: str, flags: tuple[str, ...]) -> LiveModuleBuilder:
        source = (APP / "source" / TARGET_ENTRIES[target][0]).resolve()
        modules, edges = self.graph
        imports = tuple(sorted({modules[name] for name in edges.get(source, ())
                                if name in modules}))
        current = self.builders.get(target)
        if current is None or current.imports != imports or current.flags != flags:
            current = LiveModuleBuilder(self.directory / target, source, imports, *flags)
            self.builders[target] = current
        return current


def build_widget(target: str, *flags: str, builds=None, on_start=None) -> tuple[bool, str]:
    try:
        if builds is None:
            compile_module(APP / "source" / TARGET_ENTRIES[target][0],
                           TARGET_ARTIFACTS[target], *flags)
        else:
            builds.builder(target, flags).build(TARGET_ARTIFACTS[target], on_start=on_start)
        return True, ""
    except Superseded:
        raise
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        return False, str(error)


def build_module(probe: bool, builds=None, on_start=None) -> tuple[bool, str]:
    flags = ["-version=ConversationProbe"] if probe else []
    return build_widget("conversation", *flags, builds=builds, on_start=on_start)


def build_controller() -> tuple[bool, str]:
    try:
        with staging(CONTROLLER) as candidate:
            completed = subprocess.run(
                [DUB, "build", "--config=plugin", f"--compiler={COMPILER}",
                 f"--dest={candidate.parent}"],
                cwd=APP, capture_output=True, text=True, timeout=900)
            if completed.returncode != 0:
                raise RuntimeError((completed.stdout + completed.stderr).strip()[-3000:])
            # DUB preserves the configured targetPath below --dest.
            (candidate.parent / "build" / candidate.name).replace(candidate)
    except Exception as error:
        return False, str(error)
    return True, ""


def build_targets(targets: list[str], target_label: str, probe: bool,
                  port: int,
                  host_only: list[pathlib.Path] | None = None, builds=None) -> bool:
    host_only = host_only or []
    if host_only:
        names = ", ".join(path.name for path in host_only[:6])
        print("[live] host rebuild required for: " + names, file=sys.stderr)

    write_status("building", target_label, targets=targets,
                 host_rebuild=[str(path) for path in host_only])
    before = rail_before = None

    def snapshot():
        nonlocal before, rail_before
        status_label(port, "live · building")
        if "conversation" in targets:
            before = module_generation(port, "conversation-widget")
        if "sessions" in targets:
            rail_before = module_generation(port, "session-list")

    overlap = builds is not None and any(name != "controller" for name in targets)
    if not overlap:
        snapshot()
    errors = []
    widgets = [name for name in targets if name != "controller"]
    if builds is not None and len(widgets) > 1:
        jobs = []
        for name in widgets:
            flags = ("-version=ConversationProbe",) if probe and name == "conversation" else ()
            jobs.append((builds.builder(name, flags), TARGET_ARTIFACTS[name]))
        try:
            build_batch(jobs, on_start=snapshot, is_current=lambda: stamp() == builds.snapshot)
        except Superseded:
            raise
        except (OSError, RuntimeError, subprocess.SubprocessError) as error:
            errors.append(str(error))
    else:
        for name in widgets:
            callback = snapshot if overlap else None
            if name == "conversation":
                ok, error = build_module(probe, builds, callback)
            else:
                ok, error = build_widget(name, builds=builds, on_start=callback)
            if not ok:
                errors.append(f"{name}: {error}")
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

    generation = activated_generation(port, "conversation-widget", before)
    sessions_generation = activated_generation(port, "session-list", rail_before)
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
              changed: list[pathlib.Path] | None = None, builds=None) -> bool:
    if target == "auto" and changed is None:
        target = "all"
    host_only: list[pathlib.Path] = []
    if target == "auto":
        targets, host_only = affected(changed or [], builds.graph if builds else None)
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
    return build_targets(targets, target_label, probe, port, host_only, builds)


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
        response = control(port, "reload", ifChanged=True)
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
          poll: float = 0.25, debounce: float = 0.008,
          seconds: float = 0.0,
          scene: str | pathlib.Path | None = None, *, ready=None, stop=None) -> int:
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
    with WatchConnection(port) as client, tempfile.TemporaryDirectory(prefix="aurora-objects-") as directory, \
            change_waiter((*WATCH_ROOTS, scene_path.parent)) as wait:
        builds = WatchBuilds(directory, previous)
        stale = stale_targets() if target == "auto" else []
        if stale:
            print(f"[live] rebuilding stale targets: {', '.join(stale)}", flush=True)
            try:
                build_targets(stale, ",".join(stale), probe, client, builds=builds)
            except Superseded:
                pass  # the loop will pick up the newer save
        # Both visible views are commonly edited together. Popup widgets
        # stay lazy unless explicitly targeted.
        if target != "controller" and APP / "source" in WATCH_ROOTS:
            names = ("conversation", "sessions") if target in ("auto", "all") else (target,)
            prewarm([builds.builder(name, ("-version=ConversationProbe",)
                                    if probe and name == "conversation" else ())
                     for name in names])
        if ready is not None:
            ready(builds)
        retry = False
        while deadline is None or time.monotonic() < deadline:
            if stop is not None and stop.is_set():
                break
            if not retry:
                wait(poll)
            retry = False
            current = stamp()
            current_scene = scene_stamp(scene_path)
            if current == previous and current_scene == previous_scene:
                continue
            time.sleep(debounce)
            current = stamp()
            current_scene = scene_stamp(scene_path)
            if current != previous:
                changed = changed_paths(previous, current)
                builds.snapshot = current
                builds.graph = read_graph(current)
                try:
                    run_build(target, probe, client, changed, builds=builds)
                except Superseded:
                    retry = True
                    continue
                previous = current
            if current_scene != previous_scene:
                previous_scene = current_scene
                handle_scene_change(client, scene_path)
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
    parser.add_argument("--debounce", type=float, default=0.008)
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
