#!/usr/bin/env python3
"""Verify the built-in host.inspector component end to end."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
from host_session import Host, read_ppm  # noqa: E402


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def wait_for(predicate, timeout=5.0, label="check"):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        try:
            value = predicate()
            if value:
                return value
        except Exception as error:
            last = error
        time.sleep(0.01)
    text = f"inspector test timed out: {label}"
    if last is not None:
        text += f" ({last})"
    raise RuntimeError(text)


def scene_document(items, state_path):
    return {
        "schemaVersion": 2,
        "window": {
            "title": "Inspector Test",
            "width": 1040,
            "height": 680,
            "minWidth": 420,
            "minHeight": 340,
            "theme": "dark",
        },
        "root": {
            "id": "root",
            "type": "column",
            "spacing": 0,
            "padding": 0,
            "background": "$windowBackground",
            "children": [
                {
                    "id": "titlebar",
                    "type": "titleBar",
                    "text": "Inspector Test",
                    "height": 34,
                },
                {
                    "id": "inspector-row",
                    "type": "row",
                    "flex": 1,
                    "padding": 16,
                    "spacing": 0,
                    "children": [
                        {
                            "id": "inspector",
                            "type": "component",
                            "component": "host.inspector",
                            "flex": 1,
                            "props": {
                                "title": "Scene Inspector",
                                "statePath": str(state_path),
                                "selected": "viewport",
                                "showDetails": True,
                                "compactBreakpoint": 620,
                                "emptyTitle": "Nothing to inspect",
                                "emptyBody": "Select an item or add a scene node to begin inspecting.",
                                "items": items,
                            },
                        }
                    ],
                },
            ],
        },
    }


ITEMS = [
    {
        "id": "viewport",
        "title": "Viewport",
        "status": "Active",
        "detail": "The main presentation area and paint surface.",
    },
    {
        "id": "scene-tree",
        "title": "Scene Tree",
        "status": "3 items",
        "detail": "A nested retained tree that survives reloads.",
    },
    {
        "id": "properties",
        "title": "Properties",
        "status": "Persisted",
        "detail": "Selection and detail visibility survive restart.",
    },
]


def inspector_metrics(host):
    rect = host.request("getBounds", node="inspector")["rect"]
    x = int(rect["x"])
    y = int(rect["y"])
    width = int(rect["width"])
    height = int(rect["height"])
    inner_width = max(0, width - 24)
    actions_x = x + width - 12 - 48
    actions_y = y + 12 + 15
    body_y = y + 12 + 36 + 8
    if width < 620:
        list_width = max(0, inner_width)
    else:
        list_width = inner_width * 38 // 100
        list_width = min(280, max(180, list_width))
        list_width = min(list_width, inner_width // 2)
        list_width = max(120, list_width)
    item_x = x + 12 + list_width // 2
    item_y = [body_y + 8 + 18 + 6 + 15 + index * 36 for index in range(3)]
    return {
        "rect": rect,
        "actions": (actions_x, actions_y),
        "items": [(item_x, item_y[index]) for index in range(3)],
    }


def tooltip(host, x, y, expected):
    host.request("uiMove", x=int(x), y=int(y))
    return wait_for(
        lambda: (
            lambda state: state
            if state.get("visible") and state.get("text") == expected
            else None
        )(host.request("tooltipState")["tooltip"]),
        label="tooltip " + expected,
    )


def menu(host, x, y):
    host.request("uiClick", x=int(x), y=int(y))
    state = wait_for(lambda: host.request("menuState").get("menu"), label="inspector menu")
    return state


def action_seen(host, action):
    host.pop_event(
        lambda event: event.get("event") == "action" and
        event.get("action") == action,
        timeout=3,
    )


def menu_index(state, label):
    for item in state["items"]:
        if not item.get("separator") and item.get("label") == label:
            return int(item["index"])
    raise RuntimeError(f"menu item {label!r} not found: {state}")


def menu_item(state, label):
    for item in state["items"]:
        if not item.get("separator") and item.get("label") == label:
            return item
    raise RuntimeError(f"menu item {label!r} not found: {state}")


def changed_pixels(left_path, right_path):
    lw, lh, left = read_ppm(left_path)
    rw, rh, right = read_ppm(right_path)
    require((lw, lh) == (rw, rh), "screenshot dimensions changed unexpectedly")
    count = 0
    for index in range(0, len(left), 3):
        if left[index:index + 3] != right[index:index + 3]:
            count += 1
    return count


def changed_pixels_region(left_path, right_path, logical_rect, logical_window):
    lw, lh, left = read_ppm(left_path)
    rw, rh, right = read_ppm(right_path)
    require((lw, lh) == (rw, rh), "screenshot dimensions changed unexpectedly")
    sx = lw / logical_window["width"]
    sy = lh / logical_window["height"]
    x0 = max(0, int(logical_rect["x"] * sx))
    y0 = max(0, int(logical_rect["y"] * sy))
    x1 = min(lw, int((logical_rect["x"] + logical_rect["width"]) * sx))
    y1 = min(lh, int((logical_rect["y"] + logical_rect["height"]) * sy))
    count = 0
    for y in range(y0, y1):
        for x in range(x0, x1):
            offset = (y * lw + x) * 3
            if left[offset:offset + 3] != right[offset:offset + 3]:
                count += 1
    return count


def run_main(host_path: Path):
    with tempfile.TemporaryDirectory(prefix="aurora-inspector-") as temp_name:
        temp = Path(temp_name)
        state_path = temp / "state.json"
        scene_path = temp / "inspector.scene.json"
        scene_path.write_text(
            json.dumps(scene_document(ITEMS, state_path), indent=2) + "\n",
            encoding="utf-8",
        )
        initial = temp / "initial.ppm"
        selected = temp / "selected.ppm"
        details_off = temp / "details-off.ppm"
        cleared = temp / "cleared.ppm"
        restored = temp / "restored.ppm"
        compact = temp / "compact.ppm"

        host = Host(scene_path, host_path, watch=True)
        try:
            tree = host.request("tree")
            nodes = {node["id"]: node for node in tree.get("nodes", [])}
            require(nodes.get("inspector", {}).get("type") == "component",
                    "host.inspector component node is missing")
            host.request("restoreWindow")
            require(not host.request("layoutAudit", width=1040, height=680)["issues"],
                    "inspector wide layout audit reported issues")
            metrics = inspector_metrics(host)
            ax, ay = metrics["actions"]
            rect = metrics["rect"]
            inner_width = max(0, int(rect["width"]) - 24)
            list_width = min(280, max(180, inner_width * 38 // 100))
            list_width = min(list_width, inner_width // 2)
            list_width = max(120, list_width)
            detail_rect = {
                "x": int(rect["x"]) + 12 + list_width + 10,
                "y": int(rect["y"]) + 56,
                "width": max(1, inner_width - list_width - 10),
                "height": max(1, int(rect["height"]) - 68),
            }
            host.request("uiMove", x=4, y=4)
            host.request("screenshot", path=str(initial))

            tip = tooltip(host, ax, ay, "Open inspector actions menu")
            require(tip.get("node") == "inspector", f"unexpected tooltip owner: {tip}")
            item_tip = tooltip(host, metrics["items"][1][0],
                               metrics["items"][1][1],
                               "Show details for Scene tree".replace("tree", "Tree"))
            require(item_tip.get("node") == "inspector",
                    f"unexpected item tooltip owner: {item_tip}")
            host.request("uiMove", x=4, y=4)
            wait_for(lambda: not host.request("tooltipState")["tooltip"].get("visible"),
                     label="tooltip hidden")

            ix, iy = metrics["items"][1]
            host.request("uiClick", x=ix, y=iy)
            action_seen(host, "inspector.select:scene-tree")
            saved = wait_for(lambda: state_path.exists() and json.loads(
                state_path.read_text(encoding="utf-8")), label="selected state saved")
            require(saved.get("selected") == "scene-tree" and saved.get("showDetails") is True,
                    f"selection was not persisted: {saved}")
            host.request("uiMove", x=4, y=4)
            host.request("screenshot", path=str(selected))
            require(changed_pixels(initial, selected) > 100,
                    "selecting an item did not visibly update the inspector")

            menu_state = menu(host, ax, ay)
            labels = [item["label"] for item in menu_state["items"]
                      if not item.get("separator")]
            require(labels == ["Show details", "Select first item", "Clear selection",
                               "Reset inspector"], f"unexpected inspector menu: {labels}")
            show_index = menu_index(menu_state, "Show details")
            clear_index = menu_index(menu_state, "Clear selection")
            first_index = menu_index(menu_state, "Select first item")
            host.request("menuClick", index=show_index)
            action_seen(host, "inspector.details:off")
            saved = json.loads(state_path.read_text(encoding="utf-8"))
            require(saved.get("showDetails") is False, "details toggle was not persisted")
            host.request("uiMove", x=4, y=4)
            host.request("screenshot", path=str(details_off))
            require(changed_pixels(selected, details_off) > 100,
                    "hiding details did not visibly change the inspector")
            menu_state = menu(host, ax, ay)
            require(menu_item(menu_state, "Show details").get("checked") is False,
                    "details menu check state did not update")
            host.request("menuClick", index=show_index)
            action_seen(host, "inspector.details:on")

            menu_state = menu(host, ax, ay)
            host.request("menuClick", index=clear_index)
            action_seen(host, "inspector.clear")
            saved = json.loads(state_path.read_text(encoding="utf-8"))
            require(saved.get("selected") == "", f"clear selection not persisted: {saved}")
            host.request("uiMove", x=4, y=4)
            host.request("screenshot", path=str(cleared))
            require(changed_pixels(selected, cleared) > 100,
                    "clearing selection did not visibly change the inspector")

            menu_state = menu(host, ax, ay)
            host.request("menuClick", index=first_index)
            action_seen(host, "inspector.select:viewport")
            saved = json.loads(state_path.read_text(encoding="utf-8"))
            require(saved.get("selected") == "viewport", "Select first item failed")
            ix, iy = metrics["items"][1]
            host.request("uiClick", x=ix, y=iy)
            action_seen(host, "inspector.select:scene-tree")
            host.request("uiMove", x=4, y=4)
            host.request("screenshot", path=str(selected))
            require(not host.request("layoutAudit", width=1040, height=680)["issues"],
                    "wide layout audit failed after interactions")
        finally:
            host.close()

        # Reload the same scene and state file; the second item must restore.
        host = Host(scene_path, host_path, watch=True)
        try:
            host.request("restoreWindow")
            host.request("uiMove", x=4, y=4)
            host.request("screenshot", path=str(restored))
            logical_window = host.request("status")["window"]
            require(changed_pixels_region(initial, restored, detail_rect, logical_window) > 100,
                    "restart did not restore the persisted selection")
            require(changed_pixels_region(selected, restored, detail_rect, logical_window) <= 10,
                    "restart detail panel differs from the selected state")
        finally:
            host.close()

        # A narrow window must lay out the compact inspector branch without
        # overflowing and keep actions/tooltips usable.
        compact_scene = temp / "compact-inspector.scene.json"
        compact_doc = scene_document(ITEMS, temp / "compact-state.json")
        compact_doc["window"]["width"] = 520
        compact_doc["window"]["height"] = 480
        compact_scene.write_text(json.dumps(compact_doc, indent=2) + "\n",
                                 encoding="utf-8")
        host = Host(compact_scene, host_path, watch=True)
        try:
            host.request("restoreWindow")
            wait_for(lambda: int(host.request("getBounds", node="inspector")["rect"]["width"]) < 620,
                     label="compact window width applied")
            compact_window = host.request("status")["window"]
            require(not host.request("layoutAudit", width=int(compact_window["width"]),
                                     height=int(compact_window["height"]))["issues"],
                    "compact inspector layout audit reported issues")
            host.request("uiMove", x=4, y=4)
            host.request("screenshot", path=str(compact))
            compact_metrics = inspector_metrics(host)
            cx, cy = compact_metrics["actions"]
            tooltip(host, cx, cy, "Open inspector actions menu")
            host.request("uiMove", x=4, y=4)
        finally:
            host.close()
        restored_width, _, _ = read_ppm(restored)
        compact_width, _, _ = read_ppm(compact)
        require(compact_width < restored_width and compact_width <= 700,
                "compact inspector did not render at the narrow width")

        # Empty item list must show the empty state without layout errors or
        # breaking the actions menu.
        empty_scene = temp / "empty-inspector.scene.json"
        empty_scene.write_text(
            json.dumps(scene_document([], temp / "empty-state.json"), indent=2) + "\n",
            encoding="utf-8",
        )
        empty_shot = temp / "empty.ppm"
        host = Host(empty_scene, host_path, watch=True)
        try:
            host.request("restoreWindow")
            require(not host.request("layoutAudit", width=1040, height=680)["issues"],
                    "empty inspector layout audit reported issues")
            empty_metrics = inspector_metrics(host)
            ex, ey = empty_metrics["actions"]
            tooltip(host, ex, ey, "Open inspector actions menu")
            menu_state = menu(host, ex, ey)
            require([item["label"] for item in menu_state["items"]
                     if not item.get("separator")] == [
                "Show details", "Select first item", "Clear selection", "Reset inspector"
            ], "empty inspector menu is wrong")
            host.request("uiMove", x=4, y=4)
            host.request("screenshot", path=str(empty_shot))
            require(not host.request("layoutAudit", width=1040, height=680)["issues"],
                    "empty inspector layout audit failed")
        finally:
            host.close()

        initial.unlink(missing_ok=True)
        selected.unlink(missing_ok=True)
        details_off.unlink(missing_ok=True)
        cleared.unlink(missing_ok=True)
        restored.unlink(missing_ok=True)
        compact.unlink(missing_ok=True)
        empty_shot.unlink(missing_ok=True)

    print("inspector component test passed: nested layout, tooltips, menu, persistence, restart, compact resize, empty state")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", required=True, type=Path)
    args = parser.parse_args()
    return run_main(args.host.resolve())


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"inspector component test failed: {error}", file=sys.stderr)
        raise SystemExit(1)
