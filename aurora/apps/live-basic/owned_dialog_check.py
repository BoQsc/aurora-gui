#!/usr/bin/env python3
"""End-to-end owned-dialog controller integration on an isolated host."""
from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import socket
import sys
import tempfile
import time

BASE = Path(__file__).resolve().parent
TOOLS = BASE.parents[1] / "aurora-host" / "tools"
RUNTIME = Path(r"C:\Users\windows10\Documents\github_repositories\aurora-gui\aurora\aurora-host\build\runtime-06cc10778f0185aa\aurora-host.exe")
sys.path.insert(0, str(TOOLS))
sys.path.insert(0, str(BASE))
from host_session import Host
import app as notepad_app


def wait_until(predicate, label, timeout=20.0):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        try:
            value = predicate()
            if value:
                return value
        except Exception as error:
            last = error
        time.sleep(0.05)
    raise RuntimeError(f"timed out: {label}; last={last!r}")


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def temp_path(pid, suffix):
    return Path(tempfile.gettempdir()) / f"aurora-owned-dialog-{pid}{suffix}"


def atomic_json(path: Path, value: dict):
    temp = path.with_name(path.name + ".tmp")
    temp.write_text(json.dumps(value), encoding="utf-8")
    os.replace(temp, path)


def command(pid, value):
    path = temp_path(pid, ".command.json")
    atomic_json(path, value)
    deadline = time.monotonic() + 3.0
    while path.exists() and time.monotonic() < deadline:
        time.sleep(0.01)


def module_state(host):
    raw = host.request("moduleState", node="owned-dialog-service").get("state", "{}")
    try:
        return json.loads(raw)
    except Exception:
        return {"_raw": raw}


def action_event(host, action, timeout=8.0):
    event = host.pop_event(
        lambda e: e.get("event") == "action" and e.get("action") == action,
        timeout=timeout,
    )
    notepad_app.handle(host, event.get("_state", {}), event) if False else None
    return event


def main():
    fixture = Path(tempfile.mkdtemp(prefix="aurora-owned-integration-"))
    for name in ("empty", "many", "missing"):
        if name != "missing":
            (fixture / name).mkdir()
    (fixture / "note.txt").write_text("Initial owned note\n", encoding="utf-8")
    (fixture / "overwrite.txt").write_text("Old overwrite\n", encoding="utf-8")
    port = free_port()
    host = Host(
        BASE / "scene.json",
        exe=RUNTIME,
        watch=False,
        minimized=False,
        extra_args=("--no-single-instance", "--listen", str(port)),
        disposable=True,
    )
    state = {
        "path": str(fixture / "note.txt"),
        "text": "Controller owned note\n",
        "message": "Ready",
        "items": [],
    }
    try:
        time.sleep(0.2)
        if host.process.poll() is not None:
            raise RuntimeError(f"host exited early: {host.errors!r}")
        host.request("status")
        notepad_app.restore(host, state)
        print("controller restored on disposable host", host.process.pid)

        def click_command(node, action):
            host.request("click", node=node)
            event = host.pop_event(
                lambda e: e.get("event") == "action" and e.get("action") == action,
                timeout=5.0,
            )
            notepad_app.handle(host, state, event)

        # Open a real owned dialog from the toolbar action.
        click_command("toolbar-open", "file.open")
        opened = wait_until(
            lambda: (lambda s: s if s.get("open") and s.get("owned") else None)(module_state(host)),
            "owned Open dialog from controller",
        )
        assert state.get("file_dialog_open") is True, state
        assert opened.get("title") == "Open File", opened
        assert opened.get("focusTarget") == "files", opened
        print("opened", {k: opened.get(k) for k in (
            "open", "owned", "title", "focusTarget", "directory", "entryCount", "status")})

        # Empty directory state.
        command(host.process.pid, {"action": "setPath", "text": str(fixture / "empty")})
        command(host.process.pid, {"action": "submitPath"})
        wait_until(lambda: module_state(host).get("status") == "0 items", "empty folder state")

        # Invalid open name stays open with an error.
        command(host.process.pid, {"action": "setPath", "text": str(fixture)})
        command(host.process.pid, {"action": "submitPath"})
        command(host.process.pid, {"action": "setName", "text": "missing.txt"})
        command(host.process.pid, {"action": "accept"})
        wait_until(lambda: "File does not exist: missing.txt" in module_state(host).get("status", ""),
                   "Open error state")
        assert module_state(host).get("open") is True

        # Drag outside owner bounds.
        before = module_state(host)
        command(host.process.pid, {"action": "drag", "dx": 1000, "dy": 0})
        moved = wait_until(
            lambda: (lambda s: s if s.get("dialogRect", {}).get("x", 0) >
                before["dialogRect"]["x"] + 50 else None)(module_state(host)),
            "owned dialog dragged outside owner",
        )
        assert moved["dialogRect"]["x"] > moved["ownerRect"]["x"] + moved["ownerRect"]["width"] - 10
        assert moved.get("owned") is True, moved
        command(host.process.pid, {"action": "drag", "dx": -1000, "dy": 0})
        wait_until(lambda: module_state(host).get("dialogRect", {}).get("x", 0) <=
                   before["dialogRect"]["x"] + 5, "owned dialog back inside owner")

        # Module hot reload while open preserves dialog and controller state.
        gen_before = int(host.request("moduleState", node="owned-dialog-service").get("generation", 1))
        host.request("moduleReload", node="owned-dialog-service")
        wait_until(lambda: module_state(host).get("open") and
                   int(host.request("moduleState", node="owned-dialog-service").get("generation", 0)) > gen_before,
                   "controller-owned dialog moduleReload")
        assert state.get("file_dialog_open") is True, state
        assert module_state(host).get("owned") is True

        # Cancel via controller toggle (same trigger closes).
        host.request("click", node="toolbar-open")
        toggle_event = host.pop_event(
            lambda e: e.get("event") == "action" and e.get("action") == "file.open",
            timeout=5.0,
        )
        notepad_app.handle(host, state, toggle_event)
        wait_until(lambda: not module_state(host).get("open"), "owned dialog toggled closed")
        event = host.pop_event(
            lambda e: e.get("event") == "action" and e.get("action") == "owned.dialog.result",
            timeout=5.0,
        )
        notepad_app.handle(host, state, event)
        assert state.get("file_dialog_open") is False, state
        print("toggle closed owned dialog")

        # Open a file through the module result -> controller event.
        click_command("toolbar-open", "file.open")
        wait_until(lambda: module_state(host).get("open") is True, "Open dialog after toggle")
        command(host.process.pid, {"action": "setName", "text": "note.txt"})
        command(host.process.pid, {"action": "accept"})
        event = host.pop_event(
            lambda e: e.get("event") == "action" and e.get("action") == "owned.dialog.result",
            timeout=8.0,
        )
        notepad_app.handle(host, state, event)
        assert state.get("text") == "Initial owned note\n", state
        assert Path(state.get("path", "")).name == "note.txt", state
        assert host.request("getText", node="notepad-text")["text"] == "Initial owned note\n"
        print("opened file through controller", state.get("path"), state.get("message"))

        # Save As and overwrite confirmation.
        state["text"] = "Updated owned text\n"
        host.request("setText", node="notepad-text", text=state["text"], notify=True)
        click_command("toolbar-save", "file.save")
        wait_until(lambda: module_state(host).get("open") is True and
                   module_state(host).get("mode") == "save", "Save dialog from controller")
        command(host.process.pid, {"action": "setName", "text": "newfile.txt"})
        command(host.process.pid, {"action": "accept"})
        event = host.pop_event(
            lambda e: e.get("event") == "action" and e.get("action") == "owned.dialog.result",
            timeout=8.0,
        )
        notepad_app.handle(host, state, event)
        assert (fixture / "newfile.txt").read_text(encoding="utf-8") == "Updated owned text\n"
        assert state.get("file_dialog_open") is False

        state["text"] = "Replacement text\n"
        click_command("toolbar-save", "file.save")
        wait_until(lambda: module_state(host).get("open") is True, "Save overwrite dialog")
        command(host.process.pid, {"action": "setName", "text": "newfile.txt"})
        command(host.process.pid, {"action": "accept"})
        wait_until(lambda: module_state(host).get("overwritePending") is True,
                   "overwrite pending state")
        assert (fixture / "newfile.txt").read_text(encoding="utf-8") == "Updated owned text\n"
        command(host.process.pid, {"action": "accept"})
        event = host.pop_event(
            lambda e: e.get("event") == "action" and e.get("action") == "owned.dialog.result",
            timeout=8.0,
        )
        notepad_app.handle(host, state, event)
        assert (fixture / "newfile.txt").read_text(encoding="utf-8") == "Replacement text\n"
        assert state.get("file_dialog_open") is False

        # Controller loss/reload while dialog result completed offline is reconciled.
        state["text"] = "Offline result reconciled\n"
        click_command("toolbar-save", "file.save")
        wait_until(lambda: module_state(host).get("open") is True, "Save dialog for offline test")
        command(host.process.pid, {"action": "setName", "text": "offline.txt"})
        command(host.process.pid, {"action": "accept"})
        wait_until(lambda: not module_state(host).get("open") and
                   module_state(host).get("resultSerial", 0) > 0, "offline dialog result")
        # Simulate controller reload/loss without consuming result event.
        notepad_app.restore(host, state)
        assert (fixture / "offline.txt").read_text(encoding="utf-8") == "Offline result reconciled\n"
        assert state.get("file_dialog_open") is False

        print("PASS owned-dialog controller integration (disposable host)")
        return 0
    except Exception:
        print("integration host exit", host.process.poll(), "errors", host.errors,
              file=sys.stderr)
        raise
    finally:
        try:
            host.close()
        except Exception as error:
            print("close error", error, file=sys.stderr)
        shutil.rmtree(fixture, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
