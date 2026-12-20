#!/usr/bin/env python3
"""Exercise Live Notepad's floating Open and Save dialogs on the live host."""
from __future__ import annotations

from pathlib import Path
import shutil
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import palette_check as p

BASE = p.BASE
FIXTURE = BASE / "dialog-fixture"


def prepare_fixture():
    if FIXTURE.exists():
        shutil.rmtree(FIXTURE)
    (FIXTURE / "empty").mkdir(parents=True)
    (FIXTURE / "many" / "sub").mkdir(parents=True)
    for name in ("a.txt", "b.txt", "c.txt", "d.txt", "e.txt", "f.txt"):
        (FIXTURE / "many" / name).write_text(f"content of {name}\n", encoding="utf-8")
    (FIXTURE / "note.txt").write_text("Initial dialog note\nSecond line\n", encoding="utf-8")
    (FIXTURE / "overwrite.txt").write_text("Old overwrite content\n", encoding="utf-8")


def dialog_state():
    return p.request("fileDialogState")


def wait_dialog(predicate, label):
    p.wait_for(lambda: predicate(dialog_state()), label)


def wait_dialog_closed():
    p.wait_for(
        lambda: not dialog_state().get("open")
        and not p.live_state().get("file_dialog_open"),
        "floating dialog closed",
    )


def click_control(name):
    rect = dialog_state()["rects"][name]
    assert int(rect["width"]) > 0 and int(rect["height"]) > 0, rect
    p.request(
        "uiClick",
        x=int(rect["x"]) + int(rect["width"]) // 2,
        y=int(rect["y"]) + int(rect["height"]) // 2,
    )


def open_dialog(button, title):
    x, y = p.center(button)
    p.request("uiClick", x=x, y=y)
    wait_dialog(lambda s: s.get("open") and s.get("title") == title, f"{title} overlay opened")
    p.wait_for(lambda: p.is_dialog_open(), "controller recorded open dialog")


def set_field(field, text):
    p.request("fileDialogSetText", field=field, text=text)


def cwd_ends(state, suffix):
    value = str(state.get("directory", "")).replace("\\", "/").casefold()
    return value.endswith(suffix.casefold())


def panel_fits(state, width, height):
    panel = state.get("panel", {})
    x = int(panel.get("x", -1))
    y = int(panel.get("y", -1))
    w = int(panel.get("width", 0))
    h = int(panel.get("height", 0))
    return x >= 0 and y >= 0 and w > 0 and h > 0 and x + w <= width and y + h <= height


def main():
    prepare_fixture()
    p.ensure_window()
    p.wait_for(lambda: "palette-panel" in p.texts(), "live scene nodes")
    if p.is_open():
        p.request("dismissFileDialog") if p.is_dialog_open() else None
        x, y = p.center("palette-close")
        p.request("uiClick", x=x, y=y)
        p.wait_closed()
    if p.is_dialog_open() or dialog_state().get("open"):
        p.request("dismissFileDialog")
        wait_dialog_closed()
    p.request("setText", node="notepad-path", text="notes.txt", notify=True)
    p.wait_for(lambda: p.live_state().get("path") == "notes.txt", "normalized path")
    assert p.request("layoutAudit", width=1180, height=780)["issues"] == []

    # Real toolbar click launches centered floating overlay with files focused.
    open_dialog("toolbar-open", "Open File")
    state = dialog_state()
    assert state.get("focused") in ("files", ""), state.get("focused")
    assert state.get("focusTarget") == "files", state.get("focusTarget")
    assert int(state["panel"]["width"]) == 760 and int(state["panel"]["height"]) == 540
    assert panel_fits(state, 1180, 780)
    set_field("path", "dialog-fixture")
    p.request("fileDialogSubmit")
    wait_dialog(
        lambda s: cwd_ends(s, "dialog-fixture")
        and s.get("entries") == ["empty", "many", "note.txt", "overwrite.txt"]
        and s.get("entryCount") == 4
        and s.get("status") == "4 items",
        "fixture entries",
    )
    p.snap("floating-open")

    # File-list directory activation, empty folder, and real Up button.
    p.request("fileDialogActivate", index=1)
    wait_dialog(
        lambda s: cwd_ends(s, "dialog-fixture/many")
        and s.get("entries") == ["sub", "a.txt", "b.txt", "c.txt", "d.txt", "e.txt", "f.txt"],
        "many entries",
    )
    p.request("fileDialogActivate", index=0)
    wait_dialog(
        lambda s: cwd_ends(s, "dialog-fixture/many/sub")
        and s.get("entryCount") == 0
        and "0 items" in s.get("status", ""),
        "empty subfolder",
    )
    click_control("up")
    wait_dialog(
        lambda s: cwd_ends(s, "dialog-fixture/many") and s.get("entryCount") == 7,
        "Up returned to many",
    )
    click_control("up")
    wait_dialog(
        lambda s: cwd_ends(s, "dialog-fixture") and s.get("entryCount") == 4,
        "Up returned to fixture",
    )
    set_field("path", "empty")
    p.request("fileDialogSubmit")
    wait_dialog(
        lambda s: cwd_ends(s, "dialog-fixture/empty")
        and s.get("entryCount") == 0
        and "0 items" in s.get("status", ""),
        "empty folder state",
    )
    p.snap("floating-empty")
    click_control("up")
    wait_dialog(
        lambda s: cwd_ends(s, "dialog-fixture") and s.get("entryCount") == 4,
        "returned from empty folder",
    )

    # Compact window: floating panel stays within the viewport.
    p.request("resize", width=900, height=600)
    p.wait_for(
        lambda: int(p.request("status")["window"]["width"]) == 900
        and int(p.request("status")["window"]["height"]) == 600,
        "compact window size",
    )
    wait_dialog(
        lambda s: panel_fits(s, 900, 600)
        and int(s.get("panel", {}).get("x", -1)) == 70
        and int(s.get("panel", {}).get("y", -1)) == 30,
        "compact floating panel centered and fits",
    )
    p.snap("floating-compact", width=900, height=600)
    p.request("resize", width=1180, height=780)
    p.wait_for(
        lambda: int(p.request("status")["window"]["width"]) == 1180
        and int(p.request("status")["window"]["height"]) == 780,
        "restored window size",
    )
    p.ensure_window()

    # Open a file by entering its name and clicking the real Open button.
    set_field("name", "note.txt")
    click_control("accept")
    wait_dialog_closed()
    p.wait_for(
        lambda: "Opened dialog-fixture/note.txt" in p.texts().get("notepad-file-status", "")
        and "Initial dialog note" in p.request("getText", node="notepad-text")["text"],
        "opened note.txt",
    )
    assert p.live_state().get("path") == "dialog-fixture/note.txt"

    # Save As new file; Save mode focuses/selects the prefilled name field.
    fresh_text = "Fresh floating save\nLine two\n"
    p.request("setText", node="notepad-text", text=fresh_text, notify=True)
    p.wait_for(lambda: p.live_state().get("text") == fresh_text, "editor text for save")
    open_dialog("toolbar-save", "Save File")
    wait_dialog(
        lambda s: s.get("focused") in ("name", "")
        and s.get("focusTarget") == "name"
        and s.get("name") == "note.txt"
        and cwd_ends(s, "dialog-fixture"),
        "Save prefill and focus",
    )
    set_field("name", "newfile.txt")
    click_control("accept")
    wait_dialog_closed()
    p.wait_for(
        lambda: "Saved dialog-fixture/newfile.txt" in p.texts().get("notepad-file-status", ""),
        "Save As new file",
    )
    assert (FIXTURE / "newfile.txt").read_text(encoding="utf-8") == fresh_text
    assert p.live_state().get("path") == "dialog-fixture/newfile.txt"

    # Existing target requires explicit Overwrite, then writes on second accept.
    overwrite_text = "Overwritten floating content\n"
    p.request("setText", node="notepad-text", text=overwrite_text, notify=True)
    p.wait_for(lambda: p.live_state().get("text") == overwrite_text, "editor text for overwrite")
    open_dialog("toolbar-save", "Save File")
    wait_dialog(lambda s: s.get("name") == "newfile.txt", "overwrite target prefilled")
    click_control("accept")
    wait_dialog(
        lambda s: s.get("overwritePending") is True
        and s.get("acceptButton") == "Overwrite"
        and "File exists" in s.get("status", ""),
        "overwrite confirmation state",
    )
    p.wait_for(lambda: p.is_dialog_open(), "controller kept save dialog open")
    assert (FIXTURE / "newfile.txt").read_text(encoding="utf-8") == fresh_text, (
        "file was overwritten before confirmation"
    )
    p.snap("floating-overwrite")
    click_control("accept")
    wait_dialog_closed()
    p.wait_for(
        lambda: "Saved dialog-fixture/newfile.txt" in p.texts().get("notepad-file-status", ""),
        "overwrite confirmed",
    )
    assert (FIXTURE / "newfile.txt").read_text(encoding="utf-8") == overwrite_text

    # Cancel closes without writing or moving the document path.
    before_path = p.live_state().get("path")
    open_dialog("toolbar-save", "Save File")
    set_field("name", "cancelled.txt")
    click_control("cancel")
    wait_dialog_closed()
    assert not (FIXTURE / "cancelled.txt").exists()
    assert p.live_state().get("path") == before_path

    # Open error keeps the dialog open with status; close icon dismisses it.
    open_dialog("toolbar-open", "Open File")
    set_field("name", "missing-file.txt")
    click_control("accept")
    wait_dialog(
        lambda s: s.get("open")
        and "File does not exist" in s.get("status", "")
        and s.get("entryCount") == 5,
        "Open error state",
    )
    assert p.live_state().get("path") == before_path
    p.snap("floating-error")
    click_control("close")
    wait_dialog_closed()

    # Save error for missing parent stays open; Cancel dismisses.
    open_dialog("toolbar-save", "Save File")
    set_field("name", "missing-folder/nope.txt")
    click_control("accept")
    wait_dialog(
        lambda s: s.get("open") and "Folder does not exist" in s.get("status", ""),
        "Save error state",
    )
    assert p.live_state().get("path") == before_path
    click_control("cancel")
    wait_dialog_closed()

    # Clicking the same trigger again dismisses the floating overlay (toggle).
    open_dialog("toolbar-open", "Open File")
    x, y = p.center("toolbar-open")
    p.request("uiClick", x=x, y=y)
    wait_dialog_closed()
    p.wait_for(lambda: not p.is_dialog_open(), "controller closed toggled dialog")
    assert p.live_state().get("path") == before_path
    assert p.request("layoutAudit", width=1180, height=780)["issues"] == []

    print(
        "PASS Live Notepad floating dialogs: centered focus, list activation, Up, empty, "
        "Open, Save As, overwrite confirm, cancel, close, errors, compact resize, trigger toggle"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
