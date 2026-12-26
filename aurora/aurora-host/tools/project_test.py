"""Check native authoring, external edits and a relocated scene app."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import subprocess
import tempfile
import time

from host_session import Host, ROOT
from image_io import read_ppm, write_png


def wait(predicate):
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if result := predicate():
            return result
        time.sleep(.025)
    raise RuntimeError("Timed out waiting for the project to update")


def text(host, node):
    return next(row["text"] for row in host.request("tree")["nodes"] if row["id"] == node)


def rename(host):
    host.request("setText", node="name", text="Edited in Aurora")
    host.request("click", node="rename")
    assert text(host, "heading") == "Edited in Aurora"


def check(host, scene):
    status = lambda: host.request("status")
    click = lambda name: host.request("click", node="aurora.dev." + name)
    edit = lambda source: host.request("setText", node="aurora.dev.source", text=source)
    tree = lambda: host.request("tree")["nodes"]
    assert status()["sceneGeneration"] == 1
    host.request("restoreWindow")
    wait(lambda: status()["window"]["width"] >= 1024)
    original = scene.read_bytes()
    stamp = scene.stat().st_mtime_ns
    click("open")
    assert scene.stat().st_mtime_ns == stamp
    click("new")
    assert scene.read_bytes() == original and status()["reloadError"]
    click("open")
    assert not status()["reloadError"]
    screenshot = scene.with_suffix(".ppm")
    host.request("screenshot", path=str(screenshot))
    output = ROOT / "build/project-check.png"
    output.parent.mkdir(exist_ok=True)
    write_png(output, *read_ppm(screenshot))
    preview = host.request("getBounds", node="root")["rect"]
    assert preview["width"] < status()["window"]["width"]
    click("hide")
    assert host.request("getBounds", node="root")["rect"]["width"] > preview["width"]
    click("expand")
    rename(host)
    host.request("setText", node="notes", text="Keep this draft")
    host.request("setSelection", node="notes", start=2, end=5)
    document = json.loads(original)
    generation = status()["sceneGeneration"]
    document["root"]["children"].append(dict(id="bad", type="component",
                                             component="host.badge", props={}))
    edit(json.dumps(document))
    wait(lambda: status()["reloadError"])
    click("save")
    assert status()["reloadError"] and scene.read_bytes() == original
    click("export")
    assert status()["reloadError"] and not (scene.parent / "working-portable").exists()
    assert text(host, "heading") == "Edited in Aurora"
    assert status()["sceneGeneration"] == generation
    document["root"]["children"].pop()
    document["actions"]["rename"][0]["node"] = "missing"
    edit(json.dumps(document))
    click("save")
    assert "missing" in status()["reloadError"] and scene.read_bytes() == original
    click("open")
    document = json.loads(original)
    document["root"]["children"][0]["text"] = "EXTERNAL"
    scene.write_text(json.dumps(document), encoding="utf-8")
    wait(lambda: "EXTERNAL" in host.request("getText", node="aurora.dev.source")["text"])
    assert host.request("getText", node="notes")["text"] == "Keep this draft"
    selection = host.request("getEditorState", node="notes")
    assert (selection["anchor"], selection["cursor"]) == (2, 5), selection
    # Concurrent writes must leave both versions available.
    local = json.dumps(document).replace("EXTERNAL", "LOCAL")
    edit(local)
    disk = local.replace("LOCAL", "DISK")
    scene.write_text(disk, encoding="utf-8")
    wait(lambda: "Disk changed" in status()["reloadError"])
    click("reload")
    assert scene.read_text(encoding="utf-8") == disk
    assert host.request("getText", node="aurora.dev.source")["text"] == local
    alternate = scene.with_name("copy.scene.json")
    host.request("setText", node="aurora.dev.path", text=str(alternate))
    click("saveas")
    assert alternate.read_text(encoding="utf-8") == local
    assert Path(status()["scenePath"]) == alternate
    host.request("reload")
    assert tree()[1]["text"] == "LOCAL"
    assert scene.read_text(encoding="utf-8") == disk
    # A new project with the same node IDs must not inherit another draft.
    fresh = scene.with_name("fresh.scene.json")
    host.request("setText", node="aurora.dev.path", text=str(fresh))
    click("new")
    assert host.request("getText", node="notes")["text"] == ""
    click("export")
    assert not status()["reloadError"], status()
    click("export")
    assert status()["reloadError"]
    return fresh.parent / "fresh-portable"


def check_assets(exe, folder):
    image = ROOT / "samples/image.scene.json"
    target = folder / "Image preview"
    subprocess.run([exe, "--export", image, "--out", target], check=True, timeout=15)
    moved = target.rename(folder / "Moved image")
    assert (moved / "assets/checker.ppm").read_bytes() == (image.parent / "assets/checker.ppm").read_bytes()
    subprocess.run([moved / "Image preview.exe", "--check", moved / "Image preview.scene.json"],
                   cwd=folder, check=True, timeout=15)
    # A missing module must not leave a partially published directory.
    missing = folder / "missing.json"
    document = json.loads(image.read_text(encoding="utf-8"))
    document["root"] = dict(id="ui", type="component", component="host.module",
                            props=dict(path="missing.dll"))
    missing.write_text(json.dumps(document), encoding="utf-8")
    result = subprocess.run([exe, "--export", missing, "--out", target],
                            capture_output=True, timeout=15)
    assert result.returncode and not target.exists() and not list(folder.glob("*.tmp"))


def check_repair(exe, path):
    valid = path.read_text(encoding="utf-8")
    broken = '{"schemaVersion": 2, "root": '
    path.write_text(broken, encoding="utf-8")
    host = Host(path, exe=exe, dev=True)
    try:
        status = host.request("status")
        assert status["sceneGeneration"] == 0 and status["reloadError"]
        assert host.request("getText", node="aurora.dev.source")["text"] == broken
        assert path.read_text(encoding="utf-8") == broken
        host.request("setText", node="aurora.dev.source", text=valid)
        wait(lambda: host.request("status")["sceneGeneration"] == 1)
        assert not host.request("status")["reloadError"]
        assert json.loads(path.read_text(encoding="utf-8")) == json.loads(valid)
        rename(host)
    finally:
        host.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", type=Path, required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="aurora-project-") as temp:
        check_assets(args.host.resolve(), Path(temp))
        scene = Path(temp) / "working.scene.json"
        host = Host(scene, exe=args.host.resolve(), dev=True)
        try:
            package = check(host, scene)
        finally:
            host.close()
        check_repair(args.host.resolve(), scene)
        moved = package.rename(Path(temp) / "Relocated app")
        assert sorted(p.suffix for p in moved.iterdir()) == [".exe", ".json"]
        app = Host(None, exe=moved / "fresh-portable.exe")
        try:
            assert Path(app.request("status")["scenePath"]).parent == moved
            assert not any(n["id"].startswith("aurora.dev.") for n in app.request("tree")["nodes"])
            rename(app)
        finally:
            app.close()
    print("PASS native project editing, conflict recovery, local actions and portable launch")


if __name__ == "__main__":
    main()
