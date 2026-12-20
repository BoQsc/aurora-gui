#!/usr/bin/env python3
"""Exercise the Live Notepad command palette on the running live host."""
from __future__ import annotations

import json
from pathlib import Path
import socket
import time

from PIL import Image

BASE = Path(__file__).resolve().parent / "build"


def request(command, **fields):
    live = json.loads((BASE / "live.json").read_text(encoding="utf-8"))
    port = live["port"]
    request_id = int(time.time() * 1000) % 1_000_000_000
    with socket.create_connection(("127.0.0.1", port), timeout=10) as connection:
        payload = {"id": request_id, "command": command, **fields}
        connection.sendall((json.dumps(payload) + "\n").encode("utf-8"))
        for line in connection.makefile("r", encoding="utf-8"):
            if line.startswith("RESPONSE "):
                response = json.loads(line[len("RESPONSE "):])
                if response.get("id") == request_id:
                    if not response.get("ok"):
                        raise RuntimeError(response)
                    return response
    raise RuntimeError(f"live host closed during {command}")


def texts():
    return {node["id"]: node.get("text", "") for node in request("tree")["nodes"]}


def bounds(node):
    return request("getBounds", node=node)["rect"]


def center(node):
    rect = bounds(node)
    return int(rect["x"]) + int(rect["width"]) // 2, int(rect["y"]) + int(rect["height"]) // 2


def wait_for(predicate, label, timeout=8.0):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        try:
            value = predicate()
            if value:
                return value
        except Exception as error:
            last = error
        time.sleep(0.03)
    message = f"palette check timed out: {label}"
    if last is not None:
        message += f" ({last})"
    raise RuntimeError(message)


def live_state():
    try:
        return json.loads((BASE / "state.json").read_text(encoding="utf-8"))
    except Exception:
        return {}


def is_open():
    return bool(live_state().get("palette_open"))


def is_dialog_open():
    return bool(live_state().get("file_dialog_open"))


def dialog_state():
    return request("fileDialogState")


def click_dialog_control(name):
    rect = dialog_state()["rects"][name]
    request(
        "uiClick",
        x=int(rect["x"]) + int(rect["width"]) // 2,
        y=int(rect["y"]) + int(rect["height"]) // 2,
    )


def wait_open():
    wait_for(is_open, "palette open")


def wait_closed():
    wait_for(lambda: not is_open(), "palette closed")


def wait_dialog_closed():
    wait_for(
        lambda: not is_dialog_open() and not dialog_state().get("open"),
        "file dialog closed",
    )


def ensure_window():
    request("restoreWindow")

    def designed_size():
        window = request("status").get("window", {})
        return int(window.get("width", 0)) == 1180 and int(window.get("height", 0)) == 780

    if not designed_size():
        request("resize", width=1180, height=780)
        wait_for(designed_size, "designed Notepad window size")


def open_palette():
    x, y = center("toolbar-palette")
    request("uiClick", x=x, y=y)
    wait_open()
    wait_for(
        lambda: request("getText", node="palette-search")["text"] == ""
        and "match(es)" not in texts().get("palette-status", "")
        and int(bounds("palette-panel")["height"]) == 316,
        "palette opened with cleared query",
    )


def snap(name, width=None, height=None):
    ppm = BASE / f"{name}.ppm"
    png = BASE / f"{name}.png"
    fields = {"path": str(ppm)}
    if width is not None:
        fields["width"] = int(width)
    if height is not None:
        fields["height"] = int(height)
    request("screenshot", **fields)
    Image.open(ppm).convert("RGB").save(png)
    ppm.unlink(missing_ok=True)
    return png


def main():
    live = json.loads((BASE / "live.json").read_text(encoding="utf-8"))
    wait_for(lambda: "palette-panel" in texts(), "palette scene nodes")
    ensure_window()
    assert live.get("reloadError", "") == "", f"live reload error: {live}"
    assert request("layoutAudit", width=1180, height=780)["issues"] == []
    if is_open():
        x, y = center("palette-close")
        request("uiClick", x=x, y=y)
    wait_closed()
    if is_dialog_open():
        request("dismissFileDialog")
    if dialog_state().get("open"):
        request("dismissFileDialog")
    wait_dialog_closed()
    snap("focus-unfocused")
    request("setText", node="notepad-path", text="notes.txt", notify=True)
    wait_for(
        lambda: json.loads((BASE / "state.json").read_text(encoding="utf-8")).get("path")
        == "notes.txt",
        "path normalized to notes.txt",
    )

    # Cold open via the real toolbar button; palette takes layout space and
    # the editor shrinks without overflow at both desktop and compact sizes.
    open_palette()
    assert request("layoutAudit", width=1180, height=780)["issues"] == []
    assert request("layoutAudit", width=900, height=600)["issues"] == []
    panel = bounds("palette-panel")
    assert int(panel["height"]) == 316, panel
    last_result = bounds("palette-result-3")
    assert int(last_result["y"]) + int(last_result["height"]) <= (
        int(panel["y"]) + int(panel["height"]) - 10
    ), "last result row is clipped by the palette panel"
    labels = texts()
    assert labels.get("palette-result-0", "").strip()
    status = labels.get("palette-status", "")
    assert "commands" in status or status.startswith("Recent:"), status
    snap("palette-open")

    # Fuzzy non-contiguous query: "sv" must rank Save File first and use one row.
    request("setText", node="palette-search", text="sv", notify=True)
    wait_for(lambda: "Enter runs Save File" in texts().get("palette-status", ""),
             "fuzzy sv -> Save File")
    wait_for(lambda: int(bounds("palette-panel")["height"]) == 178,
             "one-result palette height")
    assert request("layoutAudit", width=1180, height=780)["issues"] == []

    # Keyboard flow: type "save", press Enter, palette opens the Save dialog.
    request("setText", node="palette-search", text="save", notify=True)
    wait_for(lambda: "Enter runs Save File" in texts().get("palette-status", ""),
             "save top match")
    request("key", node="palette-search", key="enter", kind="down")
    wait_for(
        lambda: is_dialog_open()
        and dialog_state().get("open")
        and dialog_state().get("title") == "Save File",
        "Save dialog opened from palette",
    )
    wait_closed()
    click_dialog_control("accept")
    wait_for(
        lambda: "Saved notes.txt" in texts().get("notepad-file-status", "")
        and not is_dialog_open()
        or dialog_state().get("overwritePending"),
        "Save dialog accepted or requested overwrite",
    )
    if dialog_state().get("overwritePending"):
        assert dialog_state().get("acceptButton") == "Overwrite"
        click_dialog_control("accept")
    wait_for(
        lambda: "Saved notes.txt" in texts().get("notepad-file-status", "")
        and not is_dialog_open(),
        "Save dialog confirmed",
    )
    wait_dialog_closed()
    state = json.loads((BASE / "state.json").read_text(encoding="utf-8"))
    assert state.get("recent_commands", [""])[0] == "file.save", state

    # Reopen: recents are shown first; no-results state collapses cleanly.
    open_palette()
    wait_for(lambda: "Recent: Save File" in texts().get("palette-status", ""),
             "recent Save File shown")
    request("setText", node="palette-search", text="zzzz", notify=True)
    wait_for(lambda: "No matching commands" in texts().get("palette-status", ""),
             "no-results state")
    wait_for(lambda: int(bounds("palette-panel")["height"]) == 132,
             "compact no-results palette height")
    assert request("layoutAudit", width=900, height=600)["issues"] == []
    snap("palette-empty")

    # Mouse flow: click the Open File result and verify the file loads/closes.
    request("setText", node="palette-search", text="open", notify=True)
    wait_for(
        lambda: "Open File" in texts().get("palette-result-0", "")
        and int(bounds("palette-panel")["height"]) == 178
        and int(bounds("palette-result-0")["height"]) > 0,
        "open top result laid out",
    )
    x, y = center("palette-result-0")
    request("uiClick", x=x, y=y)
    wait_for(
        lambda: is_dialog_open()
        and dialog_state().get("open")
        and dialog_state().get("title") == "Open File",
        "Open dialog opened from palette",
    )
    wait_closed()
    request("fileDialogSetText", field="name", text="notes.txt")
    click_dialog_control("accept")
    wait_for(
        lambda: "Opened notes.txt" in texts().get("notepad-file-status", "")
        and not is_dialog_open(),
        "Open dialog confirmed",
    )
    wait_dialog_closed()
    state = json.loads((BASE / "state.json").read_text(encoding="utf-8"))
    assert state.get("recent_commands", [])[:2] == ["file.open", "file.save"], state

    # Reopen and close with the real Close button; editor focus/layout restored.
    open_palette()
    wait_for(lambda: "Recent: Open File" in texts().get("palette-status", ""),
             "recent Open File shown")
    x, y = center("palette-close")
    request("uiClick", x=x, y=y)
    wait_closed()
    assert request("layoutAudit", width=1180, height=780)["issues"] == []
    snap("focus-editor")
    print("PASS Live Notepad command palette: click open/close, compact audit, fuzzy sv, Enter save, recents persistence, no-results, mouse open, recents order")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
