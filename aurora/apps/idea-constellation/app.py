"""Idea Constellation - a native Aurora Host example application.

The host owns the window, native controls, canvas widget and event loop.
This controller owns domain state, actions and canvas commands. Edit
scene.json or this file while the host is open: the scene reloads in the host
and this controller reloads in-process, keeping the same host PID and domain
state.

The canvas also draws a caption and highlights the newest star so live code
edits are visible without restarting the host.
"""
from __future__ import annotations

import hashlib

STAR_LIMIT = 36

PALETTES = (
    {
        "name": "Aurora",
        "accent": "#38bdf8",
        "line": "#38bdf899",
        "star": "#e0f2fe",
        "muted": "#7dd3fc",
    },
    {
        "name": "Ember",
        "accent": "#fb923c",
        "line": "#fb923c99",
        "star": "#fff7ed",
        "muted": "#fdba74",
    },
    {
        "name": "Moss",
        "accent": "#4ade80",
        "line": "#4ade8099",
        "star": "#f0fdf4",
        "muted": "#86efac",
    },
    {
        "name": "Orchid",
        "accent": "#c084fc",
        "line": "#c084fc99",
        "star": "#faf5ff",
        "muted": "#d8b4fe",
    },
)


def _palette(state):
    index = int(state.get("palette", 0)) % len(PALETTES)
    state["palette"] = index
    return PALETTES[index]


def _ensure_state(host, state):
    if "name" not in state:
        state["name"] = host.request("getText", node="constellation-name")["text"]
    if "notes" not in state:
        state["notes"] = host.request("getText", node="constellation-notes")["text"]
    if not isinstance(state.get("stars"), list):
        state["stars"] = []
    state["palette"] = int(state.get("palette", 0)) % len(PALETTES)


def _sky_size(host):
    try:
        rect = host.request("getBounds", node="sky")["rect"]
        return max(200, int(rect["width"])), max(160, int(rect["height"]))
    except Exception:
        return 720, 560


def _build_commands(width, height, state):
    palette = _palette(state)
    stars = state.get("stars", [])
    commands = []

    for gx in range(64, width, 64):
        commands.append({
            "op": "line", "x": gx, "y": 0, "x2": gx, "y2": height,
            "color": "#0f1b2e", "thickness": 1,
        })
    for gy in range(64, height, 64):
        commands.append({
            "op": "line", "x": 0, "y": gy, "x2": width, "y2": gy,
            "color": "#0f1b2e", "thickness": 1,
        })

    # A small canvas caption makes the live code-reload visible even when the
    # native label above already shows the stars count.
    caption = (state.get("name") or "Untitled constellation").upper()[:32]
    commands.append({
        "op": "text", "x": 24, "y": 30,
        "text": caption, "color": palette["muted"], "scale": 1,
    })

    points = []
    for star in stars:
        px = int(round(float(star.get("x", 0.5)) * width))
        py = int(round(float(star.get("y", 0.5)) * height))
        points.append((px, py))

    for index in range(1, len(points)):
        x1, y1 = points[index - 1]
        x2, y2 = points[index]
        commands.append({
            "op": "line", "x": x1, "y": y1, "x2": x2, "y2": y2,
            "color": palette["line"], "thickness": 2,
        })

    if not points:
        commands.append({
            "op": "text", "x": 34, "y": height // 2 - 12,
            "text": "Click the sky to place your first star",
            "color": "#334155", "scale": 2,
        })
        commands.append({
            "op": "text", "x": 34, "y": height // 2 + 22,
            "text": "or use Add spark",
            "color": "#243244", "scale": 1,
        })

    for index, (px, py) in enumerate(points):
        if index == len(points) - 1:
            commands.append({
                "op": "ring", "x": px, "y": py, "radius": 17,
                "color": palette["accent"], "thickness": 2,
            })
        commands.append({
            "op": "ring", "x": px, "y": py, "radius": 11,
            "color": palette["line"], "thickness": 1,
        })
        commands.append({
            "op": "circle", "x": px, "y": py, "radius": 3,
            "color": palette["accent"],
        })
        commands.append({
            "op": "circle", "x": px, "y": py, "radius": 1,
            "color": palette["star"],
        })
        commands.append({
            "op": "text", "x": px + 12, "y": py - 10,
            "text": str(index + 1), "color": palette["muted"], "scale": 1,
        })
    return commands


def _draw(host, state):
    width, height = _sky_size(host)
    host.request("setCanvas", node="sky", commands=_build_commands(width, height, state))


def _sync_text(host, node, value):
    value = "" if value is None else str(value)
    if host.request("getText", node=node)["text"] != value:
        host.request("setText", node=node, text=value, notify=False)


def _update(host, state):
    palette = _palette(state)
    count = len(state.get("stars", []))
    plural = "" if count == 1 else "s"
    host.request("setText", node="star-count", text=f"{count} star{plural}")
    host.request("setText", node="palette-name", text="Palette: " + palette["name"])
    host.request("setText", node="sky-meta", text=f"{count} star{plural} | {palette['name']}")
    host.request(
        "setText",
        node="selection-hint",
        text="Click the sky to add another star." if count else "Click the sky to place your first star.",
    )
    _draw(host, state)


def restore(host, state):
    _ensure_state(host, state)
    _sync_text(host, "constellation-name", state.get("name", ""))
    _sync_text(host, "constellation-notes", state.get("notes", ""))
    _update(host, state)


def _add_star(host, state, x=None, y=None):
    stars = state.setdefault("stars", [])
    while len(stars) >= STAR_LIMIT:
        stars.pop(0)
    if x is None or y is None:
        seed_text = (
            f"{state.get('name', '')}|{state.get('notes', '')}|"
            f"{len(stars)}|{state.get('palette', 0)}"
        )
        digest = hashlib.sha256(seed_text.encode("utf-8")).digest()
        x = (digest[0] / 255.0) * 0.74 + 0.13
        y = (digest[1] / 255.0) * 0.66 + 0.17
    else:
        x = min(0.96, max(0.04, float(x)))
        y = min(0.94, max(0.06, float(y)))
    stars.append({"x": round(x, 4), "y": round(y, 4)})
    _update(host, state)


def _handle_pointer(host, state, event):
    try:
        x = int(event.get("x", 0))
        y = int(event.get("y", 0))
        rect = host.request("getBounds", node="sky")["rect"]
        width = max(1, int(rect["width"]))
        height = max(1, int(rect["height"]))
    except Exception:
        return
    if not (0 <= x <= width and 0 <= y <= height):
        gx, gy = x - int(rect.get("x", 0)), y - int(rect.get("y", 0))
        if 0 <= gx <= width and 0 <= gy <= height:
            x, y = gx, gy
        else:
            return
    _add_star(host, state, x / width, y / height)


def _reset(host, state):
    state.clear()
    state.update({
        "name": "Untitled constellation",
        "notes": "A quiet interface for loud ideas.",
        "stars": [],
        "palette": 0,
    })
    _sync_text(host, "constellation-name", state["name"])
    _sync_text(host, "constellation-notes", state["notes"])
    _update(host, state)


def handle(host, state, event):
    kind = event.get("event")
    node = event.get("node")

    if kind in ("editor", "change"):
        if event.get("kind", "change") not in ("change", "editor"):
            return
        if node == "constellation-name":
            state["name"] = host.request("getText", node=node)["text"]
        elif node == "constellation-notes":
            state["notes"] = host.request("getText", node=node)["text"]
        return

    if kind == "action":
        action = event.get("action")
        if action == "spark.add":
            _add_star(host, state)
        elif action == "palette.next":
            state["palette"] = (int(state.get("palette", 0)) + 1) % len(PALETTES)
            _update(host, state)
        elif action == "sky.clear":
            state["stars"] = []
            _update(host, state)
        elif action == "state.reset":
            _reset(host, state)
        return

    if kind == "pointer" and node == "sky" and event.get("kind") == "down":
        _handle_pointer(host, state, event)
