#!/usr/bin/env python3
"""End-to-end test for the --dev design style inspector.

Launches the windowed host in dev mode, switches the panel to Styles, and edits
presets, custom colors, and metrics through the registered inspector fields. It
verifies the live frame, computed layout, and the rewritten scene source.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import time

from image_io import read_ppm

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def request(port: int, payload: dict, timeout: float = 20.0) -> dict:
    with socket.create_connection(("127.0.0.1", port), timeout=timeout) as conn:
        conn.sendall(
            (json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8")
        )
        for line in conn.makefile("rb"):
            text = line.decode("utf-8").rstrip("\r\n")
            if text.startswith("EVENT "):
                continue
            if text.startswith("RESPONSE "):
                return json.loads(text[9:])
            if text:
                return json.loads(text)
    raise RuntimeError("host closed the connection")


def wait_ready(port: int, timeout: float = 20.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            if request(port, {"command": "ping"}, timeout=2.0).get("ok"):
                return
        except OSError:
            pass
        time.sleep(0.25)
    raise RuntimeError(f"dev bridge on port {port} did not become ready")


def tree_by_id(port: int) -> dict[str, dict]:
    response = request(port, {"command": "tree"})
    return {
        node["id"]: node for node in response.get("nodes", []) if "id" in node
    }


def text_of(port: int, node_id: str) -> str:
    response = request(port, {"command": "getText", "node": node_id})
    if not response.get("ok"):
        raise RuntimeError(f"getText failed for {node_id}: {response}")
    return response.get("text", "")


def set_text(port: int, node_id: str, value: str) -> None:
    response = request(
        port, {"command": "setText", "node": node_id, "text": value}
    )
    if not response.get("ok"):
        raise RuntimeError(f"setText failed for {node_id}: {response}")


def click(port: int, node_id: str) -> None:
    response = request(port, {"command": "click", "node": node_id})
    if not response.get("ok"):
        raise RuntimeError(f"click failed for {node_id}: {response}")


def capture(port: int, path: Path) -> tuple[int, int, bytes]:
    path.parent.mkdir(parents=True, exist_ok=True)
    response = request(port, {"command": "screenshot", "path": str(path)})
    if not response.get("ok"):
        raise RuntimeError(f"screenshot failed: {response}")
    return read_ppm(path)


def status_text(port: int) -> str:
    return tree_by_id(port)["aurora.dev.status"]["text"]


def bounds_of(port: int, node_id: str) -> dict:
    response = request(port, {"command": "getBounds", "node": node_id})
    if not response.get("ok"):
        raise RuntimeError(f"getBounds failed for {node_id}: {response}")
    return response.get("rect", {})


def count_color(pixels: bytes, color: bytes) -> int:
    return sum(
        1
        for index in range(0, len(pixels), 3)
        if pixels[index:index + 3] == color
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", default="build/live-harness/host/aurora-host.exe")
    parser.add_argument("--scene", default="samples/design.scene.json")
    parser.add_argument("--port", type=int, default=0)
    args = parser.parse_args()

    exe = Path(args.exe)
    if not exe.is_absolute():
        exe = ROOT / exe
    source = Path(args.scene)
    if not source.is_absolute():
        source = ROOT / source
    if not exe.is_file():
        raise RuntimeError(f"host executable not found: {exe}")
    if not source.is_file():
        raise RuntimeError(f"scene not found: {source}")

    work = ROOT / "build" / "live-harness"
    work.mkdir(parents=True, exist_ok=True)
    scene = work / "inspector.scene.json"
    shutil.copy2(source, scene)
    shot_colors = work / "shots" / "inspector-colors.ppm"
    shot_metrics = work / "shots" / "inspector-metrics.ppm"
    shot_presets = work / "shots" / "inspector-presets.ppm"
    for shot in (shot_colors, shot_metrics, shot_presets):
        try:
            shot.unlink()
        except FileNotFoundError:
            pass

    port = args.port or free_port()
    host = subprocess.Popen(
        [str(exe), "--dev", str(scene), "--listen", str(port),
         "--minimized", "--no-activate", "--allow-termination"],
        cwd=str(ROOT),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )

    try:
        wait_ready(port)
        tree = tree_by_id(port)
        expected = {
            "aurora.dev.mode.styles",
            "aurora.dev.kind.presets",
            "aurora.dev.kind.colors",
            "aurora.dev.kind.metrics",
            "aurora.dev.style.name",
            "aurora.dev.style.load",
            "aurora.dev.style.add",
            "aurora.dev.style.apply",
            "aurora.dev.style.reset",
            "aurora.dev.delete",
            "aurora.dev.value",
            "aurora.dev.style.field.background",
            "aurora.dev.style.field.radius",
            "aurora.dev.style.field.textColor",
        }
        missing = sorted(expected - set(tree))
        if missing:
            raise RuntimeError(f"inspector nodes missing: {missing}")

        click(port, "aurora.dev.mode.styles")

        # Custom colors: edit the page canvas, verify the live frame, add and
        # remove a token.
        click(port, "aurora.dev.kind.colors")
        set_text(port, "aurora.dev.style.name", "canvas")
        click(port, "aurora.dev.style.load")
        if "Loaded color 'canvas'" not in status_text(port):
            raise RuntimeError("color load was not reported")
        if text_of(port, "aurora.dev.value") != "$windowBackground":
            raise RuntimeError("canvas color token was not loaded")
        set_text(port, "aurora.dev.value", "#00ff00")
        click(port, "aurora.dev.style.apply")
        if "Applied color 'canvas'" not in status_text(port):
            raise RuntimeError("color apply was not reported")
        updated = json.loads(scene.read_text(encoding="utf-8"))
        if updated["design"]["colors"].get("canvas") != "#00ff00":
            raise RuntimeError("color was not written to the scene")
        width, height, pixels = capture(port, shot_colors)
        if count_color(pixels, b"\x00\xff\x00") < 1000:
            raise RuntimeError(
                "color token did not reach the live scene"
            )

        set_text(port, "aurora.dev.style.name", "probeColor")
        set_text(port, "aurora.dev.value", "#123456")
        click(port, "aurora.dev.style.add")
        if "Added color 'probeColor'" not in status_text(port):
            raise RuntimeError("color add was not reported")
        updated = json.loads(scene.read_text(encoding="utf-8"))
        if updated["design"]["colors"].get("probeColor") != "#123456":
            raise RuntimeError("added color was not written")
        click(port, "aurora.dev.delete")
        if "Click Delete again" not in status_text(port):
            raise RuntimeError("color delete was not confirmed")
        click(port, "aurora.dev.delete")
        if "Deleted color 'probeColor'" not in status_text(port):
            raise RuntimeError("color delete was not reported")
        updated = json.loads(scene.read_text(encoding="utf-8"))
        if "probeColor" in updated["design"]["colors"]:
            raise RuntimeError("deleted color survived")

        # Metrics: edit a spacing metric used by the page preset, verify the
        # live layout moved, add and remove a metric.
        click(port, "aurora.dev.kind.metrics")
        set_text(port, "aurora.dev.style.name", "space-lg")
        click(port, "aurora.dev.style.load")
        if "Loaded metric 'space-lg'" not in status_text(port):
            raise RuntimeError("metric load was not reported")
        if text_of(port, "aurora.dev.value") != "24":
            raise RuntimeError("metric value was not loaded")
        before = bounds_of(port, "title")
        set_text(port, "aurora.dev.value", "36")
        click(port, "aurora.dev.style.apply")
        if "Applied metric 'space-lg'" not in status_text(port):
            raise RuntimeError("metric apply was not reported")
        updated = json.loads(scene.read_text(encoding="utf-8"))
        if updated["design"]["metrics"].get("space-lg") != 36:
            raise RuntimeError("metric was not written to the scene")
        after = bounds_of(port, "title")
        if not (
            after.get("x", 0) > before.get("x", 0)
            and after.get("y", 0) > before.get("y", 0)
        ):
            raise RuntimeError(
                f"metric did not affect layout: {before} -> {after}"
            )
        capture(port, shot_metrics)

        set_text(port, "aurora.dev.value", "not-a-number")
        click(port, "aurora.dev.style.apply")
        if "must be an integer" not in status_text(port):
            raise RuntimeError("invalid metric was not rejected")
        updated = json.loads(scene.read_text(encoding="utf-8"))
        if updated["design"]["metrics"].get("space-lg") != 36:
            raise RuntimeError("invalid metric modified the scene")
        click(port, "aurora.dev.style.reset")
        if text_of(port, "aurora.dev.value") != "36":
            raise RuntimeError("metric reset did not restore the source value")

        set_text(port, "aurora.dev.style.name", "probeMetric")
        set_text(port, "aurora.dev.value", "7")
        click(port, "aurora.dev.style.add")
        if "Added metric 'probeMetric'" not in status_text(port):
            raise RuntimeError("metric add was not reported")
        updated = json.loads(scene.read_text(encoding="utf-8"))
        if updated["design"]["metrics"].get("probeMetric") != 7:
            raise RuntimeError("added metric was not written")
        click(port, "aurora.dev.delete")
        click(port, "aurora.dev.delete")
        if "Deleted metric 'probeMetric'" not in status_text(port):
            raise RuntimeError("metric delete was not reported")
        updated = json.loads(scene.read_text(encoding="utf-8"))
        if "probeMetric" in updated["design"]["metrics"]:
            raise RuntimeError("deleted metric survived")

        # Presets: the original style workflow still works.
        click(port, "aurora.dev.kind.presets")
        set_text(port, "aurora.dev.style.name", "page")
        click(port, "aurora.dev.style.load")
        if "Loaded preset 'page'" not in status_text(port):
            raise RuntimeError("preset load was not reported")
        if text_of(port, "aurora.dev.style.field.background") != "$canvas":
            raise RuntimeError("page background token was not loaded")

        set_text(port, "aurora.dev.style.field.background", "#ff0000")
        set_text(port, "aurora.dev.style.field.radius", "20")
        click(port, "aurora.dev.style.apply")
        status = status_text(port)
        if "Applied preset 'page'" not in status:
            raise RuntimeError(f"style apply was not reported: {status}")

        updated = json.loads(scene.read_text(encoding="utf-8"))
        page = updated["design"]["styles"]["page"]
        if page.get("background") != "#ff0000" or page.get("radius") != 20:
            raise RuntimeError(f"style was not written to the scene: {page}")
        if "#ff0000" not in text_of(port, "aurora.dev.source"):
            raise RuntimeError("inspector did not update the source editor")

        width, height, pixels = capture(port, shot_presets)
        if count_color(pixels, b"\xff\x00\x00") < 1000:
            raise RuntimeError(
                "preset change did not reach the live scene"
            )

        set_text(port, "aurora.dev.style.name", "probe")
        click(port, "aurora.dev.style.add")
        if "Added preset 'probe'" not in status_text(port):
            raise RuntimeError("preset add was not reported")
        updated = json.loads(scene.read_text(encoding="utf-8"))
        if updated["design"]["styles"].get("probe") != {}:
            raise RuntimeError("Add did not create an empty style")
        set_text(port, "aurora.dev.style.field.textColor", "$accent")
        set_text(port, "aurora.dev.style.field.fontSize", "18")
        click(port, "aurora.dev.style.apply")
        updated = json.loads(scene.read_text(encoding="utf-8"))
        probe = updated["design"]["styles"]["probe"]
        if probe.get("textColor") != "$accent" or probe.get("fontSize") != 18:
            raise RuntimeError(f"new style was not written: {probe}")

        set_text(port, "aurora.dev.style.field.radius", "not-a-number")
        click(port, "aurora.dev.style.apply")
        status = status_text(port)
        if "must be an integer" not in status:
            raise RuntimeError(f"invalid integer was not rejected: {status}")
        updated = json.loads(scene.read_text(encoding="utf-8"))
        if "radius" in updated["design"]["styles"]["probe"]:
            raise RuntimeError("invalid integer modified the scene")

        click(port, "aurora.dev.style.reset")
        if text_of(port, "aurora.dev.style.field.radius") != "":
            raise RuntimeError("Reset did not restore the source value")

        click(port, "aurora.dev.mode.source")
        source_text = text_of(port, "aurora.dev.source")
        if (
            "#00ff00" not in source_text
            or "#ff0000" not in source_text
            or "probe" not in source_text
        ):
            raise RuntimeError("Source mode did not show the edited styles")

        print("dev inspector test passed")
        return 0
    finally:
        try:
            request(port, {"command": "close"}, timeout=5.0)
        except Exception:
            pass
        try:
            host.wait(timeout=5)
        except subprocess.TimeoutExpired:
            host.terminate()
            try:
                host.wait(timeout=5)
            except subprocess.TimeoutExpired:
                host.kill()
                host.wait(timeout=5)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"dev inspector self-test failed: {error}", file=sys.stderr)
        raise SystemExit(1)
