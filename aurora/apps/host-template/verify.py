#!/usr/bin/env python3
"""Verify a disposable copy: native UI, state and live edits on one host PID."""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time

PROJECT = Path(__file__).resolve().parent
AURORA = PROJECT.parents[1]
sys.path.insert(0, str(AURORA / "aurora-host/tools"))
from live_scene_app import LiveWorkflowViolation, build_host, refuse_if_live_host_running


def request(port, command, **fields):
    request_id = int.from_bytes(os.urandom(6), "big")
    with socket.create_connection(("127.0.0.1", port), timeout=10) as client:
        client.sendall((json.dumps(dict(id=request_id, command=command, **fields)) + "\n").encode())
        for line in client.makefile("r", encoding="utf-8"):
            if line.startswith("RESPONSE "):
                result = json.loads(line[9:])
                if result.get("id") != request_id:
                    continue
                if not result.get("ok"):
                    raise RuntimeError(result)
                return result
    raise RuntimeError("host closed its control connection")


def until(predicate, timeout=15):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            result = predicate()
            if result:
                return result
        except (OSError, ValueError):
            pass
        time.sleep(.05)
    raise RuntimeError("template check timed out")


def text(port, node):
    return next(entry.get("text", "") for entry in request(port, "tree")["nodes"] if entry["id"] == node)


def contrast(a, b):
    def luminance(rgb):
        values = [value / 255 for value in rgb]
        values = [value / 12.92 if value <= .04045 else ((value + .055) / 1.055) ** 2.4 for value in values]
        return sum(x * weight for x, weight in zip(values, (.2126, .7152, .0722)))
    low, high = sorted((luminance(a), luminance(b)))
    return (high + .05) / (low + .05)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", type=Path)
    args = parser.parse_args()
    refuse_if_live_host_running(PROJECT / "build", "verification fixture")
    exe = args.host or build_host()
    fixture = Path(tempfile.mkdtemp(prefix=".host-check-", dir=AURORA / "apps")).resolve()
    output = PROJECT / "build"
    output.mkdir(exist_ok=True)
    log = (output / "template-check.log").open("w", encoding="utf-8")
    process = None
    port = None
    try:
        for name in ("run.py", "app.py", "scene.json"):
            shutil.copy2(PROJECT / name, fixture / name)
        scene_path = fixture / "scene.json"
        fixture_scene = json.loads(scene_path.read_text(encoding="utf-8"))
        window = fixture_scene.get("window")
        if isinstance(window, dict):
            window["title"] = str(window.get("title", "Aurora app")) + " (verification fixture)"
            for node in fixture_scene.get("root", {}).get("children", []):
                if isinstance(node, dict) and node.get("id") == "app-titlebar":
                    node["text"] = window["title"]
        scene_path.write_text(json.dumps(fixture_scene), encoding="utf-8")
        process = subprocess.Popen([sys.executable, "-B", str(fixture / "run.py"),
            "--host", str(exe), "--minimized"], stdout=log, stderr=subprocess.STDOUT,
            creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0)
        meta_path = fixture / "build/live.json"
        meta = until(lambda: json.loads(meta_path.read_text()) if meta_path.exists() else None)
        port, pid = meta["port"], meta["hostPid"]
        until(lambda: json.loads(meta_path.read_text())["generation"] == 1)
        assert request(port, "status")["renderer"] == "Vulkan"
        request(port, "restoreWindow")
        for width, height in ((800, 600), (1180, 780), (1920, 1040)):
            issues = request(port, "layoutAudit", width=width, height=height)["issues"]
            assert not issues, (width, height, issues)
        request(port, "setText", node="workspace-notes", text="Preserved draft", notify=True)
        request(port, "setSelection", node="workspace-notes", start=2, end=7)
        request(port, "trigger", node="add-item", action="add-item")
        until(lambda: text(port, "item-count") == "1 item")
        state_path = fixture / "build/state.json"
        until(lambda: json.loads(state_path.read_text()).get("workspace-notes") == "Preserved draft")
        scene = json.loads((fixture / "scene.json").read_text())
        workbench = scene["root"]["children"][1]["children"][1]
        next(node for node in workbench["children"] if node.get("id") == "heading")["text"] = "Updated workspace"
        (fixture / "scene.json").write_text(json.dumps(scene))
        until(lambda: text(port, "heading") == "Updated workspace")
        assert request(port, "getText", node="workspace-notes")["text"] == "Preserved draft"
        selection = request(port, "getEditorState", node="workspace-notes")
        assert {selection["cursor"], selection["anchor"]} == {2, 7}, selection
        original = (fixture / "app.py").read_text()
        changed = original + '\n_original_restore = restore\ndef restore(host, state):\n    _original_restore(host, state)\n    host.request("setText", node="item-count", text="Reloaded " + str(state.get("items", 0)))\n'
        (fixture / "app.py").write_text(changed)
        until(lambda: json.loads(meta_path.read_text()).get("generation") == 2)
        assert text(port, "item-count") == "Reloaded 1"
        (fixture / "app.py").write_text(changed + "\ndef broken(:\n")
        until(lambda: json.loads(meta_path.read_text()).get("reloadError"))
        assert json.loads(meta_path.read_text())["generation"] == 2
        assert text(port, "item-count") == "Reloaded 1"
        app_path = fixture / "app.py"
        app_path.write_text(changed + """
def restore(host, state):
    state["items"] = 999
    host.request("setText", node="item-count", text="partial change")
    raise RuntimeError("restore failed")
""")
        until(lambda: json.loads(meta_path.read_text()).get("reloadError") == "restore failed")
        assert text(port, "item-count") == "Reloaded 1"
        assert json.loads(state_path.read_text())["items"] == 1
        app_path.write_text(original + "\nhandle = None\n")
        until(lambda: "handle" in json.loads(meta_path.read_text()).get("reloadError", ""))
        assert json.loads(meta_path.read_text())["generation"] == 2
        app_path.write_text(original + """
def handle(host, state, event):
    state["items"] = 999
    raise RuntimeError("handler failed")
""")
        until(lambda: json.loads(meta_path.read_text()).get("generation") == 3)
        request(port, "trigger", node="add-item", action="add-item")
        until(lambda: json.loads(meta_path.read_text()).get("controllerError") == "handler failed")
        assert json.loads(state_path.read_text())["items"] == 1
        app_path.unlink()
        time.sleep(.25)
        assert process.poll() is None
        app_path.write_text(original)
        until(lambda: json.loads(meta_path.read_text()).get("generation") == 4)
        request(port, "trigger", node="add-item", action="add-item")
        until(lambda: text(port, "item-count") == "2 items")
        assert json.loads(meta_path.read_text())["hostPid"] == pid
        assert request(port, "getText", node="workspace-notes")["text"] == "Preserved draft"
        selection = request(port, "getEditorState", node="workspace-notes")
        assert {selection["cursor"], selection["anchor"]} == {2, 7}, selection
        assert request(port, "status")["renderer"] == "Vulkan"
        screenshot = output / "template-check.ppm"
        request(port, "screenshot", path=str(screenshot))
        from PIL import Image
        image = Image.open(screenshot).convert("RGB")
        logical = request(port, "status")["window"]
        sx, sy = image.width / logical["width"], image.height / logical["height"]
        for node in ("workspace-name", "add-item", "workspace-notes"):
            rect = request(port, "getBounds", node=node)["rect"]
            x, y = round((rect["x"] + rect["width"] / 2) * sx), round(rect["y"] * sy)
            # Straight top edges avoid corner antialiasing and text pixels.
            border, fill = image.getpixel((x, y)), image.getpixel((x, y + round(5 * sy)))
            assert contrast(border, fill) >= 3, (node, border, fill, contrast(border, fill))
        image.save(output / "template-check.png")
        screenshot.unlink()
    finally:
        if port:
            try:
                request(port, "close")
            except OSError:
                pass
        if process:
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                process.terminate()
                process.wait(timeout=5)
        log.close()
        if fixture.parent != (AURORA / "apps").resolve() or not fixture.name.startswith(".host-check-"):
            raise RuntimeError("refusing cleanup outside the owned fixture")
        shutil.rmtree(fixture)
        if process and process.returncode != 0 and sys.exc_info()[0] is None:
            raise RuntimeError(f"template runner exited {process.returncode}; see {output / 'template-check.log'}")
    print("PASS native host template: Vulkan, layout, pixel contrast, actions, draft/selection, scene reload, code reload, broken-edit recovery; one host PID; clean exit")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except LiveWorkflowViolation as error:
        print(f"verify refused: {error}", file=sys.stderr)
        raise SystemExit(2)
