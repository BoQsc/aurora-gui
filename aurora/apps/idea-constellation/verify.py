#!/usr/bin/env python3
"""Verify a disposable copy of Idea Constellation: native UI, state and live edits on one host PID."""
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
from live_scene_app import build_host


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


def until(predicate, timeout=20, label="check"):
    deadline = time.monotonic() + timeout
    last_error = None
    while time.monotonic() < deadline:
        try:
            result = predicate()
            if result:
                return result
        except (OSError, ValueError, KeyError, RuntimeError) as error:
            last_error = error
        time.sleep(.05)
    message = f"Idea Constellation check timed out: {label}"
    if last_error is not None:
        message += f" ({last_error})"
    raise RuntimeError(message)


def texts(port):
    return {entry["id"]: entry.get("text", "") for entry in request(port, "tree")["nodes"]}


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def write_atomic(path, text):
    temp = path.with_name(path.name + ".tmp")
    temp.write_text(text, encoding="utf-8")
    os.replace(temp, path)


def state_of(fixture):
    path = fixture / "build/state.json"
    return read_json(path) if path.exists() else {}


def meta_where(meta_path, predicate, label):
    def check():
        meta = read_json(meta_path)
        return meta if predicate(meta) else None
    return until(check, label=label)


def contrast(a, b):
    def luminance(rgb):
        values = [value / 255 for value in rgb]
        values = [
            value / 12.92 if value <= .04045 else ((value + .055) / 1.055) ** 2.4
            for value in values
        ]
        return sum(x * weight for x, weight in zip(values, (.2126, .7152, .0722)))

    low, high = sorted((luminance(a), luminance(b)))
    return (high + .05) / (low + .05)


def find_node(node, node_id):
    if node.get("id") == node_id:
        return node
    for child in node.get("children", []):
        found = find_node(child, node_id)
        if found is not None:
            return found
    return None


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", type=Path)
    args = parser.parse_args()
    exe = args.host or build_host()
    fixture = Path(tempfile.mkdtemp(prefix=".host-check-", dir=AURORA / "apps")).resolve()
    output = PROJECT / "build"
    output.mkdir(exist_ok=True)
    log = (output / "verify.log").open("w", encoding="utf-8")
    process = None
    port = None
    try:
        for name in ("run.py", "app.py", "scene.json"):
            shutil.copy2(PROJECT / name, fixture / name)
        process = subprocess.Popen(
            [sys.executable, "-B", str(fixture / "run.py"), "--host", str(exe), "--minimized"],
            stdout=log,
            stderr=subprocess.STDOUT,
            creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0,
        )
        meta_path = fixture / "build/live.json"
        meta = meta_where(meta_path, lambda value: True, "live metadata")
        port, pid = meta["port"], meta["hostPid"]
        assert request(port, "status")["renderer"] == "Vulkan"
        request(port, "restoreWindow")
        for width, height in ((900, 620), (1180, 780), (1440, 900)):
            issues = request(port, "layoutAudit", width=width, height=height)["issues"]
            assert not issues, (width, height, issues)
        assert texts(port)["heading"] == "Map a living idea"
        assert texts(port)["star-count"] == "0 stars"
        assert texts(port)["constellation-name"] == "Untitled constellation"

        request(port, "setText", node="constellation-name", text="Signal Garden", notify=True)
        request(port, "setText", node="constellation-notes", text="A map of small signals.", notify=True)
        until(lambda: texts(port)["constellation-name"] == "Signal Garden", label="name text")
        until(lambda: state_of(fixture).get("name") == "Signal Garden", label="name state")
        until(lambda: state_of(fixture).get("notes") == "A map of small signals.", label="notes state")

        request(port, "trigger", node="add-spark", action="spark.add")
        until(lambda: texts(port)["star-count"] == "1 star", label="first star label")
        until(lambda: len(state_of(fixture).get("stars", [])) == 1, label="first star state")
        first = state_of(fixture)["stars"][0]
        assert 0.13 <= first["x"] <= 0.87 and 0.17 <= first["y"] <= 0.83, first

        request(port, "trigger", node="shuffle-palette", action="palette.next")
        until(lambda: texts(port)["palette-name"] == "Palette: Ember", label="palette label")
        until(lambda: state_of(fixture).get("palette") == 1, label="palette state")
        assert texts(port)["sky-meta"] == "1 star | Ember"

        rect = request(port, "getBounds", node="sky")["rect"]
        request(port, "uiClick", x=rect["x"] + rect["width"] // 2, y=rect["y"] + rect["height"] // 2)
        until(lambda: texts(port)["star-count"] == "2 stars", label="click star label")
        until(lambda: len(state_of(fixture).get("stars", [])) == 2, label="click star state")
        clicked = state_of(fixture)["stars"][1]
        assert abs(clicked["x"] - 0.5) < 0.03 and abs(clicked["y"] - 0.5) < 0.03, clicked

        scene = read_json(fixture / "scene.json")
        heading = find_node(scene["root"], "heading")
        assert heading is not None
        heading["text"] = "Map a living system"
        write_atomic(fixture / "scene.json", json.dumps(scene, indent=2) + "\n")
        until(lambda: texts(port)["heading"] == "Map a living system", label="scene reload")
        assert read_json(meta_path)["hostPid"] == pid
        assert state_of(fixture).get("name") == "Signal Garden"
        assert len(state_of(fixture).get("stars", [])) == 2
        preserved = texts(port)
        assert preserved["constellation-name"] == "Signal Garden", preserved
        assert preserved["constellation-notes"] == "A map of small signals.", preserved
        assert preserved["star-count"] == "2 stars", preserved
        assert preserved["palette-name"] == "Palette: Ember", preserved
        assert preserved["sky-meta"] == "2 stars | Ember", preserved
        from PIL import Image
        reload_shot = output / "verify-scene-reload.ppm"
        request(port, "screenshot", path=str(reload_shot))
        reload_image = Image.open(reload_shot).convert("RGB")
        logical = request(port, "status")["window"]
        sx, sy = reload_image.width / logical["width"], reload_image.height / logical["height"]
        sky = request(port, "getBounds", node="sky")["rect"]
        reload_crop = reload_image.crop((
            int(sky["x"] * sx), int(sky["y"] * sy),
            int((sky["x"] + sky["width"]) * sx), int((sky["y"] + sky["height"]) * sy),
        ))
        raw = reload_crop.tobytes()
        ember = sum(
            1 for index in range(0, len(raw), 3)
            if abs(raw[index] - 251) <= 10
            and abs(raw[index + 1] - 146) <= 10
            and abs(raw[index + 2] - 60) <= 10
        )
        assert ember > 100, f"expected preserved Ember canvas pixels after scene reload, found {ember}"
        reload_shot.unlink(missing_ok=True)

        original = (fixture / "app.py").read_text(encoding="utf-8")
        changed = (
            original + "\n_original_restore = restore\n"
            "def restore(host, state):\n"
            "    _original_restore(host, state)\n"
            '    host.request("setText", node="edit-hint", text="Reloaded " + str(len(state.get("stars", []))))\n'
        )
        write_atomic(fixture / "app.py", changed)
        meta2 = meta_where(meta_path, lambda value: value.get("generation") == 2, "controller reload")
        assert meta2["hostPid"] == pid and not meta2.get("reloadError")
        until(lambda: texts(port).get("edit-hint") == "Reloaded 2", label="controller reload UI")
        restored = texts(port)
        assert restored["constellation-name"] == "Signal Garden"
        assert restored["star-count"] == "2 stars"
        assert restored["palette-name"] == "Palette: Ember"

        screenshot = output / "verify.ppm"
        request(port, "screenshot", path=str(screenshot))
        from PIL import Image
        image = Image.open(screenshot).convert("RGB")
        logical = request(port, "status")["window"]
        sx, sy = image.width / logical["width"], image.height / logical["height"]
        assert image.width >= 900 and image.height >= 600
        colors = image.getcolors(maxcolors=image.width * image.height)
        assert colors is not None and len(colors) > 64, "screenshot should contain rendered theme colors"
        rendered = {tuple(color) for _, color in colors}
        for expected in ((7, 11, 20), (14, 21, 34), (93, 115, 149), (229, 238, 251)):
            assert expected in rendered, f"expected rendered color {expected} missing"
        for node in ("constellation-name", "add-spark", "constellation-notes"):
            bounds = request(port, "getBounds", node=node)["rect"]
            x = round((bounds["x"] + bounds["width"] / 2) * sx)
            y = round(bounds["y"] * sy)
            fill = image.getpixel((x, y + round(6 * sy)))
            edge = [
                image.getpixel((x, y + dy))
                for dy in range(0, max(2, round(3 * sy)))
            ]
            border = max(edge, key=lambda color: contrast(color, fill))
            assert contrast(border, fill) >= 3, (node, border, fill, contrast(border, fill))
        sky = request(port, "getBounds", node="sky")["rect"]
        crop = image.crop((
            int(sky["x"] * sx), int(sky["y"] * sy),
            int((sky["x"] + sky["width"]) * sx), int((sky["y"] + sky["height"]) * sy),
        ))
        raw = crop.tobytes()
        ember = sum(
            1 for index in range(0, len(raw), 3)
            if abs(raw[index] - 251) <= 10
            and abs(raw[index + 1] - 146) <= 10
            and abs(raw[index + 2] - 60) <= 10
        )
        assert ember > 100, f"expected Ember canvas pixels, found {ember}"
        image.save(output / "verify.png")
        screenshot.unlink(missing_ok=True)

        write_atomic(fixture / "app.py", changed + "\ndef broken(:\n")
        meta_err = meta_where(meta_path, lambda value: bool(value.get("reloadError")), "broken edit reported")
        assert meta_err["generation"] == 2 and meta_err["hostPid"] == pid
        assert texts(port)["star-count"] == "2 stars"
        assert texts(port)["edit-hint"] == "Reloaded 2"
        write_atomic(fixture / "app.py", changed)
        meta3 = meta_where(meta_path, lambda value: value.get("generation") == 3, "recovery reload")
        assert meta3["hostPid"] == pid and not meta3.get("reloadError")
        until(lambda: texts(port)["constellation-name"] == "Signal Garden", label="recovered UI")
        assert texts(port)["star-count"] == "2 stars"

        request(port, "trigger", node="clear-sky", action="sky.clear")
        until(lambda: texts(port)["star-count"] == "0 stars", label="clear sky")
        until(lambda: state_of(fixture).get("stars") == [], label="clear sky state")
        assert texts(port)["palette-name"] == "Palette: Ember"

        request(port, "trigger", node="reset-state", action="state.reset")
        until(lambda: texts(port)["constellation-name"] == "Untitled constellation", label="reset name")
        until(lambda: texts(port)["palette-name"] == "Palette: Aurora", label="reset palette")
        until(lambda: texts(port)["constellation-notes"] == "A quiet interface for loud ideas.", label="reset notes")
        until(lambda: state_of(fixture).get("palette") == 0, label="reset state")
        assert read_json(meta_path)["hostPid"] == pid
    finally:
        if port:
            try:
                request(port, "close")
            except Exception:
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
        shutil.rmtree(fixture, ignore_errors=True)
        if process and process.returncode != 0 and sys.exc_info()[0] is None:
            raise RuntimeError(f"runner exited {process.returncode}; see {output / 'verify.log'}")
    print(
        "PASS Idea Constellation: Vulkan, layout, actions, pointer canvas, state, "
        "scene/code reload, broken-edit recovery, contrast and canvas pixels; "
        "one host PID; clean exit"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
