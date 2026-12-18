#!/usr/bin/env python3
"""Verify the live-reload contract: retry failed writes and preserve runtime state."""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
from host_session import Host  # noqa: E402

from PIL import Image  # noqa: E402


def wait_for(predicate, timeout=5.0, label="check"):
    deadline = time.monotonic() + timeout
    last_error = None
    while time.monotonic() < deadline:
        try:
            value = predicate()
            if value:
                return value
        except (OSError, ValueError, KeyError, RuntimeError) as error:
            last_error = error
        time.sleep(.01)
    message = f"reload contract timed out: {label}"
    if last_error is not None:
        message += f" ({last_error})"
    raise RuntimeError(message)


def node_text(tree, node_id):
    for node in tree.get("nodes", []):
        if node.get("id") == node_id:
            return node.get("text")
    return None


def write_atomic(path, text, stamp_ns=None):
    temp = path.with_name(path.name + ".tmp")
    temp.write_text(text, encoding="utf-8")
    if stamp_ns is not None:
        os.utime(temp, ns=(stamp_ns, stamp_ns))
    os.replace(temp, path)


def selection(host, node):
    state = host.request("getEditorState", node=node)
    return state["anchor"], state["cursor"]


def count_color(image, rgb):
    raw = image.tobytes()
    total = 0
    for index in range(0, len(raw), 3):
        if raw[index] == rgb[0] and raw[index + 1] == rgb[1] and raw[index + 2] == rgb[2]:
            total += 1
    return total


def node_crop(host, image, node_id):
    rect = host.request("getBounds", node=node_id)["rect"]
    logical = host.request("status")["window"]
    sx = image.width / logical["width"]
    sy = image.height / logical["height"]
    return image.crop((
        int(rect["x"] * sx), int(rect["y"] * sy),
        int((rect["x"] + rect["width"]) * sx),
        int((rect["y"] + rect["height"]) * sy),
    ))


def hover_node(host, node_id):
    rect = host.request("getBounds", node=node_id)["rect"]
    host.request("uiMove", x=rect["x"] + rect["width"] // 2,
                 y=rect["y"] + rect["height"] // 2)


def tooltip_state(host):
    return host.request("tooltipState")["tooltip"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", type=pathlib.Path)
    args = parser.parse_args()
    if args.host:
        host_path = args.host.resolve()
    else:
        from live_scene_app import build_host
        host_path = build_host()
    if not host_path.is_file():
        print("reload contract failed: missing host executable", file=sys.stderr)
        return 1

    document = {
        "schemaVersion": 2,
        "window": {"title": "Reload Contract", "width": 640, "height": 680, "theme": "dark"},
        "root": {
            "id": "root",
            "type": "column",
            "spacing": 6,
            "padding": 12,
            "children": [
                {"id": "heading", "type": "label", "text": "Original heading", "height": 28},
                {"id": "dynamic-label", "type": "label", "text": "scene-label", "height": 22},
                {"id": "field", "type": "textField", "text": "scene-field", "height": 34, "events": ["change"]},
                {"id": "notes", "type": "textArea", "text": "scene-notes", "height": 80, "events": ["change", "cursor"]},
                {"id": "toggle", "type": "button", "text": "Toggle", "action": "toggle", "height": 32},
                {
                    "id": "tabs",
                    "type": "tabs",
                    "height": 30,
                    "items": [
                        {"label": "One", "action": "tab.one", "active": True},
                        {"label": "Two", "action": "tab.two"},
                    ],
                },
                {
                    "id": "menu",
                    "type": "menu",
                    "text": "Menu",
                    "height": 30,
                    "items": [
                        {"label": "Scene Menu", "action": "menu.scene"},
                    ],
                },
                {
                    "id": "nested-card",
                    "type": "column",
                    "padding": 10,
                    "spacing": 6,
                    "background": "#101827",
                    "border": "#3b4a63",
                    "radius": 8,
                    "children": [
                        {
                            "id": "nested-row",
                            "type": "row",
                            "height": 30,
                            "spacing": 8,
                            "children": [
                                {
                                    "id": "nested-label",
                                    "type": "label",
                                    "text": "Nested label",
                                    "height": 24,
                                    "flex": 1,
                                    "scale": 1,
                                    "fontSize": 12,
                                    "tooltip": "Tooltip for nested label",
                                },
                                {
                                    "id": "nested-button",
                                    "type": "button",
                                    "text": "Nested action",
                                    "action": "nested.action",
                                    "height": 28,
                                    "width": 130,
                                    "tooltip": "Tooltip for nested button",
                                },
                            ],
                        },
                        {
                            "id": "nested-inner",
                            "type": "column",
                            "spacing": 4,
                            "children": [
                                {
                                    "id": "nested-note",
                                    "type": "label",
                                    "text": "Nested container inside a container",
                                    "height": 20,
                                    "scale": 1,
                                    "fontSize": 11,
                                    "textColor": "$textMuted",
                                    "tooltip": "Nested tooltip text",
                                }
                            ],
                        },
                    ],
                },
                {
                    "id": "sky",
                    "type": "canvas",
                    "height": 120,
                    "background": "#101820",
                    "commands": [
                        {"op": "rect", "x": 8, "y": 8, "width": 40, "height": 40, "color": "#ff00ff"},
                    ],
                },
            ],
        },
    }

    with tempfile.TemporaryDirectory(prefix="aurora-reload-contract-") as temp_name:
        temp = pathlib.Path(temp_name)
        scene_path = temp / "contract.scene.json"
        scene_path.write_text(json.dumps(document, indent=2) + "\n", encoding="utf-8")
        host = Host(scene_path, host_path, watch=True)
        try:
            tree = host.request("tree")
            assert node_text(tree, "heading") == "Original heading"
            assert node_text(tree, "field") == "scene-field"
            assert node_text(tree, "notes") == "scene-notes"
            assert node_text(tree, "dynamic-label") == "scene-label"
            assert node_text(tree, "menu") == "Menu"
            assert node_text(tree, "nested-label") == "Nested label"
            host.request("restoreWindow")
            issues = host.request("layoutAudit", width=640, height=680)["issues"]
            assert not issues, issues

            def visible_tooltip(node_id):
                tip = tooltip_state(host)
                return tip if tip.get("visible") and tip.get("node") == node_id else None

            # Hover tooltips on nested nodes; a live reload clears the open
            # overlay and makes updated tooltip text available on hover.
            hover_node(host, "nested-button")
            tip = wait_for(lambda: visible_tooltip("nested-button"),
                           label="nested button tooltip")
            assert tip["text"] == "Tooltip for nested button", tip
            nested_card = next(child for child in document["root"]["children"]
                               if child.get("id") == "nested-card")
            nested_row = nested_card["children"][0]
            nested_label_node = nested_row["children"][0]
            nested_button_node = nested_row["children"][1]
            nested_label_node["text"] = "Nested label v2"
            nested_button_node["tooltip"] = "Updated nested tooltip"
            write_atomic(scene_path, json.dumps(document, indent=2) + "\n")
            wait_for(lambda: node_text(host.request("tree"), "nested-label") == "Nested label v2",
                     label="nested scene reload")
            wait_for(lambda: not tooltip_state(host).get("visible"),
                     label="tooltip cleared by scene reload")
            hover_node(host, "nested-button")
            tip = wait_for(lambda: visible_tooltip("nested-button"),
                           label="updated nested tooltip")
            assert tip["text"] == "Updated nested tooltip", tip
            host.request("uiMove", x=4, y=4)
            wait_for(lambda: not tooltip_state(host).get("visible"),
                     label="tooltip hidden")

            host.request("setText", node="dynamic-label", text="runtime-label")
            host.request("setText", node="field", text="runtime field draft", notify=True)
            host.request("setText", node="notes", text="runtime notes draft", notify=True)
            host.request("setSelection", node="field", start=3, end=7)
            host.request("setSelection", node="notes", start=2, end=6)
            host.request("setHeight", node="heading", height=64)
            host.request("setCanvas", node="sky", commands=[
                {"op": "rect", "x": 8, "y": 8, "width": 40, "height": 40, "color": "#00ff00"},
            ])
            host.request("setTick", node="sky", hz=24)
            host.request("setTabs", node="tabs", items=[
                {"label": "Runtime A", "action": "tab.a", "active": True},
            ])
            host.request("setChrome", node="toggle", style="toggle", active=True,
                         textColor="#00ff00", fontSize=18)
            host.request("setChrome", node="dynamic-label", textColor="#ff8800",
                         fontSize=17)
            host.request("setMenu", node="menu", items=[
                {"label": "Runtime Menu", "action": "menu.runtime"},
            ])
            assert node_text(host.request("tree"), "dynamic-label") == "runtime-label"
            assert selection(host, "field") == (3, 7)
            assert selection(host, "notes") == (2, 6)
            wait_for(lambda: host.request("getBounds", node="heading")["rect"]["height"] == 64,
                     label="runtime height")
            assert [tab["label"] for tab in host.request("getTabs", node="tabs")["tabs"]] == ["Runtime A"]
            before = temp / "before.ppm"
            host.request("screenshot", path=str(before))
            before_image = Image.open(before).convert("RGB")
            toggle_before = node_crop(host, before_image, "toggle")
            label_before = node_crop(host, before_image, "dynamic-label")
            assert count_color(before_image, (0, 255, 0)) > 100
            assert count_color(before_image, (255, 0, 255)) == 0

            # 1. Unrelated scene edit reloads live and preserves runtime state.
            document["root"]["children"][0]["text"] = "Edited heading"
            write_atomic(scene_path, json.dumps(document, indent=2) + "\n")
            wait_for(lambda: node_text(host.request("tree"), "heading") == "Edited heading",
                     label="scene reload")
            host.wait_event(lambda event: event.get("event") == "sceneReloaded", timeout=3)
            tree = host.request("tree")
            assert node_text(tree, "dynamic-label") == "runtime-label", tree
            assert node_text(tree, "field") == "runtime field draft", tree
            assert node_text(tree, "notes") == "runtime notes draft", tree
            assert selection(host, "field") == (3, 7)
            assert selection(host, "notes") == (2, 6)
            wait_for(lambda: host.request("getBounds", node="heading")["rect"]["height"] == 64,
                     label="preserved runtime height")
            assert [tab["label"] for tab in host.request("getTabs", node="tabs")["tabs"]] == ["Runtime A"]
            after = temp / "after.ppm"
            host.request("screenshot", path=str(after))
            after_image = Image.open(after).convert("RGB")
            assert count_color(after_image, (0, 255, 0)) > 100, "runtime canvas commands were lost"
            assert count_color(after_image, (255, 0, 255)) == 0, "scene canvas commands replaced runtime state"
            assert node_crop(host, after_image, "toggle").tobytes() == toggle_before.tobytes(), \
                "runtime button chrome state was lost"
            assert node_crop(host, after_image, "dynamic-label").tobytes() == label_before.tobytes(), \
                "runtime label chrome state was lost"

            # 2. Explicit scene edits still win for the properties they change.
            label_node = document["root"]["children"][1]
            heading_node = document["root"]["children"][0]
            label_node["text"] = "scene override"
            heading_node["height"] = 40
            write_atomic(scene_path, json.dumps(document, indent=2) + "\n")
            wait_for(lambda: node_text(host.request("tree"), "dynamic-label") == "scene override",
                     label="explicit scene text wins")
            tree = host.request("tree")
            assert node_text(tree, "heading") == "Edited heading"
            assert node_text(tree, "field") == "runtime field draft"
            wait_for(lambda: host.request("getBounds", node="heading")["rect"]["height"] == 40,
                     label="explicit scene height wins")

            # 3. A failed parse is retried even if the file is fixed with the same timestamp.
            fixed_stamp = 1_600_000_000_000_000_000
            write_atomic(scene_path, '{"schemaVersion": 2, "root": ', stamp_ns=fixed_stamp)
            wait_for(lambda: any("reload failed" in line for line in list(host.errors)),
                     label="invalid scene reported")
            document["root"]["children"][0]["text"] = "Recovered heading"
            write_atomic(scene_path, json.dumps(document, indent=2) + "\n", stamp_ns=fixed_stamp)
            wait_for(lambda: node_text(host.request("tree"), "heading") == "Recovered heading",
                     label="same-timestamp retry applied")
            tree = host.request("tree")
            assert node_text(tree, "field") == "runtime field draft"
            assert node_text(tree, "dynamic-label") == "scene override"

            # 4. Keyed state survives node removal and re-add.
            host.request("setText", node="dynamic-label", text="runtime before removal")
            host.request("setText", node="field", text="removed field draft", notify=True)
            host.request("setText", node="notes", text="removed notes draft", notify=True)
            host.request("setSelection", node="field", start=1, end=4)
            host.request("setSelection", node="notes", start=2, end=5)
            host.request("setCanvas", node="sky", commands=[
                {"op": "rect", "x": 8, "y": 8, "width": 40, "height": 40, "color": "#0000ff"},
            ])
            host.request("setTick", node="sky", hz=30)
            host.request("setTabs", node="tabs", items=[
                {"label": "Removed Tab", "action": "tab.removed", "active": True},
            ])
            assert node_text(host.request("tree"), "field") == "removed field draft"
            assert selection(host, "field") == (1, 4)
            assert [tab["label"] for tab in host.request("getTabs", node="tabs")["tabs"]] == ["Removed Tab"]

            removed_ids = {"dynamic-label", "field", "notes", "tabs", "menu", "sky"}
            removed_nodes = {}
            kept = []
            for child in document["root"]["children"]:
                if child.get("id") in removed_ids:
                    removed_nodes[child["id"]] = child
                else:
                    kept.append(child)
            assert set(removed_nodes) == removed_ids
            document["root"]["children"] = kept
            write_atomic(scene_path, json.dumps(document, indent=2) + "\n")
            wait_for(
                lambda: not any(node["id"] in removed_ids for node in host.request("tree")["nodes"]),
                label="nodes removed",
            )
            document["root"]["children"] = kept + [
                removed_nodes["dynamic-label"],
                removed_nodes["field"],
                removed_nodes["notes"],
                removed_nodes["tabs"],
                removed_nodes["menu"],
                removed_nodes["sky"],
            ]
            write_atomic(scene_path, json.dumps(document, indent=2) + "\n")
            wait_for(
                lambda: all(any(node["id"] == name for node in host.request("tree")["nodes"])
                            for name in removed_ids),
                label="nodes re-added",
            )
            tree = host.request("tree")
            assert node_text(tree, "dynamic-label") == "runtime before removal", tree
            assert node_text(tree, "field") == "removed field draft", tree
            assert node_text(tree, "notes") == "removed notes draft", tree
            assert selection(host, "field") == (1, 4)
            assert selection(host, "notes") == (2, 5)
            assert [tab["label"] for tab in host.request("getTabs", node="tabs")["tabs"]] == ["Removed Tab"]
            restored_shot = temp / "readded.ppm"
            host.request("screenshot", path=str(restored_shot))
            restored_image = Image.open(restored_shot).convert("RGB")
            assert count_color(restored_image, (0, 0, 255)) > 100, "removed/re-added canvas state was lost"
            assert count_color(restored_image, (255, 0, 255)) == 0
            restored_shot.unlink(missing_ok=True)

            # 5. Type changes preserve keyed runtime state.
            for child in document["root"]["children"]:
                if child.get("id") == "field":
                    child["type"] = "textArea"
                    child["height"] = 80
                    child["events"] = ["change", "cursor"]
                elif child.get("id") == "dynamic-label":
                    child["type"] = "button"
                    child["height"] = 32
                    child["action"] = "dynamic.action"
            write_atomic(scene_path, json.dumps(document, indent=2) + "\n")

            def types_applied():
                nodes = host.request("tree")["nodes"]
                field_ready = any(node["id"] == "field" and node["type"] == "textArea"
                                  for node in nodes)
                label_ready = any(node["id"] == "dynamic-label" and node["type"] == "button"
                                  for node in nodes)
                return field_ready and label_ready

            wait_for(types_applied, label="type changes applied")
            tree = host.request("tree")
            assert node_text(tree, "field") == "removed field draft", tree
            assert selection(host, "field") == (1, 4)
            assert node_text(tree, "dynamic-label") == "runtime before removal", tree

            sky_node = next(child for child in document["root"]["children"]
                            if child.get("id") == "sky")
            saved_sky = dict(sky_node)
            sky_node.clear()
            sky_node.update({"id": "sky", "type": "label", "text": "sky placeholder", "height": 120})
            write_atomic(scene_path, json.dumps(document, indent=2) + "\n")
            wait_for(
                lambda: any(node["id"] == "sky" and node["type"] == "label" and
                            node["text"] == "sky placeholder"
                            for node in host.request("tree")["nodes"]),
                label="canvas changed to label",
            )
            sky_node.clear()
            sky_node.update(saved_sky)
            write_atomic(scene_path, json.dumps(document, indent=2) + "\n")
            wait_for(
                lambda: any(node["id"] == "sky" and node["type"] == "canvas"
                            for node in host.request("tree")["nodes"]),
                label="canvas restored",
            )
            canvas_shot = temp / "canvas-type-change.ppm"
            host.request("screenshot", path=str(canvas_shot))
            canvas_image = Image.open(canvas_shot).convert("RGB")
            assert count_color(canvas_image, (0, 0, 255)) > 100, "canvas state lost across type change"
            assert count_color(canvas_image, (255, 0, 255)) == 0
            canvas_shot.unlink(missing_ok=True)

            # 6. Nested subtree state survives nested removal/re-add, and
            # tooltips are re-registered for the restored nested children.
            host.request("setText", node="nested-label", text="runtime nested label")
            host.request("setHeight", node="nested-note", height=30)
            nested_card = next(child for child in document["root"]["children"]
                               if child.get("id") == "nested-card")
            nested_index = document["root"]["children"].index(nested_card)
            document["root"]["children"].remove(nested_card)
            write_atomic(scene_path, json.dumps(document, indent=2) + "\n")
            wait_for(
                lambda: not any(node["id"] in ("nested-card", "nested-label",
                                                "nested-button", "nested-note")
                                for node in host.request("tree")["nodes"]),
                label="nested subtree removed",
            )
            document["root"]["children"].insert(nested_index, nested_card)
            write_atomic(scene_path, json.dumps(document, indent=2) + "\n")
            wait_for(
                lambda: any(node["id"] == "nested-card"
                            for node in host.request("tree")["nodes"]),
                label="nested subtree re-added",
            )
            wait_for(
                lambda: node_text(host.request("tree"), "nested-label") ==
                "runtime nested label",
                label="nested label state restored",
            )
            wait_for(
                lambda: host.request("getBounds", node="nested-note")["rect"]["height"] == 30,
                label="nested height restored",
            )
            hover_node(host, "nested-label")
            tip = wait_for(lambda: visible_tooltip("nested-label"),
                           label="nested tooltip after re-add")
            assert tip["text"] == "Tooltip for nested label", tip
            host.request("uiMove", x=4, y=4)
            wait_for(lambda: not tooltip_state(host).get("visible"),
                     label="tooltip hidden after re-add")
            menu_state = host.request("menu", node="menu")["menu"]
            assert [item["label"] for item in menu_state["items"]] == ["Runtime Menu"], \
                menu_state
            before.unlink(missing_ok=True)
            after.unlink(missing_ok=True)
        finally:
            host.close()

    print("reload contract passed: watcher retries same-timestamp failures; "
          "runtime text/editor/height/tabs/canvas state preserved across reloads, "
          "node removals and type changes; menu/chrome overrides preserved; "
          "nested layouts/tooltips verified; explicit scene edits win")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"reload contract failed: {error}", file=sys.stderr)
        raise SystemExit(1)
