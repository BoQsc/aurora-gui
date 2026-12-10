#!/usr/bin/env python3
"""Watch Lite sources and rebuild the live controller/module generations.

The host window stays open. A successful module build atomically replaces
`build/conversation.dll`; the host module watcher swaps the next generation.
The controller plugin build follows the same path when the host runs with
`--plugin`.
"""
from __future__ import annotations

import argparse
import datetime
import json
import os
import pathlib
import socket
import subprocess
import sys
import time

APP = pathlib.Path(__file__).resolve().parents[1]
BUILD = APP / "build"
MODULE = BUILD / "conversation.dll"
SESSIONS = BUILD / "sessions.dll"
COMMANDS = BUILD / "commands.dll"
SETTINGS = BUILD / "settings.dll"
CONTROLLER = BUILD / "opencode-lite-v2-controller.dll"
STATUS = BUILD / "live-status.json"
DUB = os.environ.get("DUB", "dub")
COMPILER = os.environ.get("DC", "dmd")
PYTHON = sys.executable


def stamp() -> tuple:
    values = []
    for path in sorted((APP / "source").rglob("*.d")):
        try:
            stat = path.stat()
        except OSError:
            continue
        values.append((str(path), stat.st_mtime_ns, stat.st_size))
    return tuple(values)


def write_status(state: str, target: str, error: str = "",
                 generation: int | None = None,
                 sessions_generation: int | None = None) -> None:
    BUILD.mkdir(parents=True, exist_ok=True)
    document = {
        "state": state,
        "target": target,
        "generation": generation,
        "sessions_generation": sessions_generation,
        "error": error,
        "updated": datetime.datetime.now().isoformat(timespec="seconds"),
    }
    temp = STATUS.with_suffix(".tmp.json")
    temp.write_text(json.dumps(document, indent=2) + "\n", encoding="utf-8")
    os.replace(temp, STATUS)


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


def run_build(target: str, probe: bool, port: int) -> bool:
    write_status("building", target)
    status_label(port, "live · building")
    errors = []
    if target in ("all", "conversation"):
        ok, error = build_module(probe)
        if not ok:
            errors.append("conversation: " + error)
    if target in ("all", "sessions"):
        ok, error = build_sessions()
        if not ok:
            errors.append("sessions: " + error)
    if target in ("all", "commands"):
        ok, error = build_commands()
        if not ok:
            errors.append("commands: " + error)
    if target in ("all", "settings"):
        ok, error = build_settings()
        if not ok:
            errors.append("settings: " + error)
    if target in ("all", "controller"):
        ok, error = build_controller()
        if not ok:
            errors.append("controller: " + error)
    if errors:
        message = "\n\n".join(errors)
        write_status("error", target, message)
        status_label(port, "live · error")
        print("[live] build failed:\n" + message, file=sys.stderr)
        return False

    generation = module_generation(port, "conversation-widget") \
        if target in ("all", "conversation") else None
    sessions_generation = module_generation(port, "session-list") \
        if target in ("all", "sessions") else None
    write_status("live", target, "", generation, sessions_generation)
    if generation is not None and sessions_generation is not None:
        status_label(port, f"live · gen {generation}/{sessions_generation}")
        print(f"[live] {target}: conversation {generation}, rail "
              f"{sessions_generation}")
    elif generation is not None:
        status_label(port, f"live · gen {generation}")
        print(f"[live] {target}: generation {generation}")
    elif sessions_generation is not None:
        status_label(port, f"live · rail {sessions_generation}")
        print(f"[live] {target}: rail generation {sessions_generation}")
    elif target == "commands":
        status_label(port, "live · commands")
        print("[live] commands: updated")
    elif target == "settings":
        status_label(port, "live · settings")
        print("[live] settings: updated")
    else:
        status_label(port, "live · controller" if target == "controller"
                     else "live · ready")
        print(f"[live] {target}: updated")
    return True


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--once", action="store_true",
                        help="build once and exit")
    parser.add_argument("--seconds", type=float, default=0.0,
                        help="watch for this many seconds (0 = forever)")
    parser.add_argument("--target",
                        choices=("all", "conversation", "sessions", "commands",
                                 "settings", "controller"),
                        default="all")
    parser.add_argument("--port", type=int, default=8792,
                        help="host control port for the live-status label")
    parser.add_argument("--poll", type=float, default=0.25)
    parser.add_argument("--debounce", type=float, default=0.25)
    parser.add_argument("--probe", action="store_true",
                        help="build the visual live-swap probe marker")
    args = parser.parse_args()

    if args.once:
        return 0 if run_build(args.target, args.probe, args.port) else 1

    previous = stamp()
    deadline = time.monotonic() + args.seconds if args.seconds > 0 else None
    print(f"[live] watching {APP / 'source'} (target={args.target})")
    while deadline is None or time.monotonic() < deadline:
        time.sleep(args.poll)
        current = stamp()
        if current == previous:
            continue
        time.sleep(args.debounce)
        previous = stamp()
        run_build(args.target, args.probe, args.port)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
