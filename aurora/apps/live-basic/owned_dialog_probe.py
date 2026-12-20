#!/usr/bin/env python3
"""Disposable-host probe for the hot-swappable owned top-level dialog module."""
from __future__ import annotations

import json
import os
from pathlib import Path
import socket
import sys
import tempfile
import time

TOOLS = Path(r"C:\Users\windows10\Documents\github_repositories\aurora-gui\aurora\aurora-host\tools")
LIVE = Path(r"C:\Users\windows10\Documents\github_repositories\aurora-gui\aurora\apps\live-basic")
DLL = LIVE / "build" / "owned-dialog.dll"
EXE = Path(r"C:\Users\windows10\Documents\github_repositories\aurora-gui\aurora\aurora-host\build\runtime-06cc10778f0185aa\aurora-host.exe")
sys.path.insert(0, str(TOOLS))
from host_session import Host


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


def module_state(host):
    response = host.request("moduleState", node="owned-dialog")
    raw = response.get("state", "{}")
    try:
        return json.loads(raw)
    except Exception:
        return {"_raw": raw}


def temp_path(pid, suffix):
    return Path(tempfile.gettempdir()) / f"aurora-owned-dialog-{pid}{suffix}"


def atomic_json(path: Path, value: dict):
    temp = path.with_name(path.name + ".tmp")
    temp.write_text(json.dumps(value), encoding="utf-8")
    os.replace(temp, path)


def send_command(pid, command):
    atomic_json(temp_path(pid, ".command.json"), command)


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def main():
    root = Path(tempfile.mkdtemp(prefix="aurora-owned-dialog-probe-"))
    fixture = root / "fixture"
    fixture.mkdir()
    (fixture / "note.txt").write_text("Owned dialog note\n", encoding="utf-8")
    (fixture / "empty").mkdir()
    scene = {
        "schemaVersion": 2,
        "window": {
            "title": "Owned Dialog Probe",
            "width": 900,
            "height": 600,
            "minWidth": 700,
            "minHeight": 500,
            "theme": "dark",
            "decorated": False,
        },
        "themeOverrides": {"windowBackground": "#0b1017"},
        "root": {
            "id": "root",
            "type": "column",
            "padding": 12,
            "children": [
                {
                    "id": "owned-dialog",
                    "type": "component",
                    "component": "host.module",
                    "width": 1,
                    "height": 1,
                    "props": {"path": str(DLL)},
                }
            ],
        },
    }
    scene_path = root / "scene.json"
    scene_path.write_text(json.dumps(scene), encoding="utf-8")
    port = free_port()
    host = Host(scene_path, exe=EXE, watch=False, minimized=False,
                extra_args=("--no-single-instance", "--listen", str(port)),
                disposable=True)
    try:
        time.sleep(0.2)
        if host.process.poll() is not None:
            raise RuntimeError(
                f"probe host exited {host.process.returncode}: {host.errors!r}")
        status = wait_until(lambda: host.request("status"), "probe host status")
        print("host pid", host.process.pid, "renderer", status.get("renderer"))
        request_path = temp_path(host.process.pid, ".request.json")
        atomic_json(request_path, {
            "mode": "save",
            "title": "Save File",
            "initialPath": str(fixture / "note.txt"),
            "defaultFileName": "note.txt",
            "acceptLabel": "Save",
            "width": 760,
            "height": 540,
        })
        host.request("click", node="owned-dialog")
        state = wait_until(lambda: (lambda s: s if s.get("open") and s.get("dialogHwnd") else None)(module_state(host)), "owned dialog opens")
        print("open state", {k: state.get(k) for k in (
            "open", "dialogHwnd", "ownerHwnd", "owned", "title", "directory",
            "nameText", "status", "entryCount", "acceptButton", "focusTarget", "revision")})
        assert state.get("owned") is True, state
        assert state.get("dialogHwnd") and state.get("ownerHwnd"), state
        owner_rect = state["ownerRect"]
        dialog_rect = state["dialogRect"]
        print("rects", owner_rect, dialog_rect)
        assert owner_rect["valid"] and dialog_rect["valid"]
        assert owner_rect["width"] > 0 and dialog_rect["width"] > 0
        assert dialog_rect["x"] >= owner_rect["x"] - 4
        assert dialog_rect["y"] >= owner_rect["y"] - 4
        assert dialog_rect["x"] + dialog_rect["width"] <= owner_rect["x"] + owner_rect["width"] + 4
        assert dialog_rect["y"] + dialog_rect["height"] <= owner_rect["y"] + owner_rect["height"] + 4

        # Repeated state queries are a controller/test hot path; the module
        # must stay stable under hundreds of serializations.
        for state_index in range(500):
            if host.process.poll() is not None:
                raise RuntimeError(
                    f"probe host exited during state stress at {state_index}: {host.errors!r}")
            stress_state = module_state(host)
            assert stress_state.get("open") is True, stress_state

        # Soak the hot module tick path while the owned dialog is open.
        for tick_index in range(80):
            time.sleep(0.125)
            if host.process.poll() is not None:
                raise RuntimeError(
                    f"probe host exited during tick soak at {tick_index}: {host.errors!r}")
            if tick_index % 20 == 0:
                probe_state = module_state(host)
                assert probe_state.get("open") is True, probe_state

        # Hot-swap the module DLL generation while the owned dialog is open.
        before_reload = module_state(host)
        before_generation = int(
            host.request("moduleState", node="owned-dialog").get("generation", 1)
        )
        host.request("moduleReload", node="owned-dialog")
        reloaded = wait_until(
            lambda: (lambda s: s if s.get("open") and
                int(host.request("moduleState", node="owned-dialog").get("generation", 0)) >
                before_generation else None)(module_state(host)),
            "module reload with open owned dialog",
        )
        print("reloaded generation", before_generation + 1,
              {k: reloaded.get(k) for k in (
                  "open", "dialogHwnd", "owned", "title", "directory", "nameText",
                  "focusTarget", "overwritePending", "revision")})
        assert reloaded.get("owned") is True, reloaded
        assert reloaded.get("ownerHwnd") == before_reload.get("ownerHwnd"), reloaded
        assert reloaded.get("nameText") == before_reload.get("nameText"), reloaded
        assert reloaded.get("directory") == before_reload.get("directory"), reloaded
        assert reloaded.get("title") == before_reload.get("title"), reloaded
        assert reloaded.get("focusTarget") == before_reload.get("focusTarget"), reloaded
        assert reloaded.get("dialogHwnd") != before_reload.get("dialogHwnd"), reloaded

        shot = LIVE / "build" / "owned-dialog-open.ppm"
        if shot.exists():
            shot.unlink()
        send_command(host.process.pid, {"action": "screenshot", "path": str(shot)})
        wait_until(lambda: shot.is_file() and shot.stat().st_size > 1000, "owned dialog screenshot")
        print("screenshot", shot, shot.stat().st_size)

        # Exercise the same window-drag delegate used by pointer drags and move
        # the dialog outside the owner window bounds.
        send_command(host.process.pid, {"action": "drag", "dx": 1000, "dy": 0})
        moved = wait_until(
            lambda: (lambda s: s if s.get("dialogRect", {}).get("x", 0) > dialog_rect["x"] + 50 else None)(module_state(host)),
            "owned dialog drag",
        )
        print("moved dialog", moved["dialogRect"], "owner", moved["ownerRect"])
        assert moved["dialogRect"]["x"] > owner_rect["x"] + owner_rect["width"] - 10, moved["dialogRect"]
        assert moved.get("owned") is True
        send_command(host.process.pid, {"action": "drag", "dx": -1000, "dy": 0})
        wait_until(lambda: module_state(host).get("dialogRect", {}).get("x", 0) <= dialog_rect["x"] + 5, "owned dialog dragged back")

        send_command(host.process.pid, {"action": "cancel"})
        closed = wait_until(lambda: (lambda s: s if not s.get("open") and s.get("resultSerial", 0) >= 1 else None)(module_state(host)), "owned dialog cancel")
        print("closed state", {k: closed.get(k) for k in (
            "open", "resultSerial", "resultReady", "accepted", "resultPath", "error")})
        assert closed.get("accepted") is False, closed
        print("PASS owned dialog module probe")
        return 0
    except Exception:
        print("probe host exit", host.process.poll(), "errors", host.errors, file=sys.stderr)
        raise
    finally:
        try:
            host.close()
        except Exception as error:
            print("host close:", error, file=sys.stderr)
        # best-effort temp cleanup for files outside workspace
        try:
            import shutil
            for pid in {host.process.pid}:
                for suffix in (".request.json", ".command.json"):
                    p = temp_path(pid, suffix)
                    if p.exists():
                        p.unlink()
            shutil.rmtree(root, ignore_errors=True)
        except Exception:
            pass


if __name__ == "__main__":
    raise SystemExit(main())
