"""Live Notepad controller. The host owns the window, widgets and editor."""
from __future__ import annotations

import json
import os
from pathlib import Path
import tempfile

APP_DIR = Path(__file__).resolve().parent
BUILD_DIR = APP_DIR / "build"

COMMANDS = (
    {
        "id": "file.new",
        "label": "New Document",
        "hint": "Ctrl+N",
        "keywords": "new blank untitled clear document",
    },
    {
        "id": "file.open",
        "label": "Open File",
        "hint": "Ctrl+O",
        "keywords": "open load read file",
    },
    {
        "id": "file.save",
        "label": "Save File",
        "hint": "Ctrl+S",
        "keywords": "save write store file",
    },
    {
        "id": "edit.clear",
        "label": "Clear All",
        "hint": "",
        "keywords": "clear empty delete reset all text",
    },
)
RESULT_COUNT = len(COMMANDS)
MAX_RECENTS = 8
FILE_DIALOG_ROWS = 4
FILE_DIALOG_BASE_HEIGHT = 180
FILE_DIALOG_ROW_HEIGHT = 46
OWNED_DIALOG_NODE = "owned-dialog-service"


def _default_path(state):
    path = str(state.get("path") or "notes.txt").strip() or "notes.txt"
    state["path"] = path
    return path


def _resolve_path(state):
    raw = _default_path(state)
    path = Path(raw)
    return path if path.is_absolute() else BUILD_DIR / path


def _owned_dialog_request_path(host):
    pid = getattr(getattr(host, "process", None), "pid", 0)
    return Path(tempfile.gettempdir()) / f"aurora-owned-dialog-{pid}.request.json"


def _write_json_atomic(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_name(path.name + ".tmp")
    temp.write_text(json.dumps(value), encoding="utf-8")
    os.replace(temp, path)


def _owned_dialog_module(host):
    try:
        response = host.request("moduleState", node=OWNED_DIALOG_NODE)
        raw = response.get("state") or "{}"
        parsed = json.loads(raw)
        return parsed if isinstance(parsed, dict) else {}
    except Exception:
        return {}


def _owned_dialog_serial(state):
    try:
        return int(state.get("owned_dialog_serial", 0) or 0)
    except (TypeError, ValueError):
        return 0


def _normalize_recents(state):
    valid = {command["id"] for command in COMMANDS}
    raw = state.get("recent_commands", [])
    recents = []
    if isinstance(raw, list):
        for value in raw:
            if isinstance(value, str) and value in valid and value not in recents:
                recents.append(value)
    state["recent_commands"] = recents[:MAX_RECENTS]


def _get_editor_text(host):
    try:
        return host.request("getText", node="notepad-text")["text"]
    except Exception:
        return ""


def _set_editor_text(host, text):
    try:
        if host.request("getText", node="notepad-text")["text"] != text:
            host.request("setText", node="notepad-text", text=text, notify=False)
    except Exception:
        pass


def _sync_path(host, state):
    path = _default_path(state)
    try:
        if host.request("getText", node="notepad-path")["text"] != path:
            host.request("setText", node="notepad-path", text=path, notify=False)
    except Exception:
        pass


def _set_node_text(host, node, text):
    try:
        host.request("setText", node=node, text=str(text), notify=False)
    except Exception:
        pass


def _set_visible(host, node, visible):
    try:
        host.request("setVisible", node=node, visible=bool(visible))
    except Exception:
        pass


def _set_enabled(host, node, enabled):
    try:
        host.request("setEnabled", node=node, enabled=bool(enabled))
    except Exception:
        pass


def _set_height(host, node, height):
    try:
        host.request("setHeight", node=node, height=int(height))
    except Exception:
        pass


def _update_status(host, state):
    text = state.get("text", "")
    path = _default_path(state)
    message = state.get("message", "Ready")
    try:
        editor_state = host.request("getEditorState", node="notepad-text")
        cursor = int(editor_state.get("cursor", 0))
    except Exception:
        cursor = 0
    cursor = max(0, min(cursor, len(text)))
    before = text[:cursor]
    line = before.count("\n") + 1
    column = cursor - (before.rfind("\n") + 1) + 1
    values = {
        "notepad-file-status": f"{path} - {message}",
        "notepad-title": Path(path).name or "notes.txt",
        "notepad-position": f"Ln {line}, Col {column}",
        "notepad-counts": f"{len(text)} chars · {len(text.split())} words",
    }
    for node, value in values.items():
        _set_node_text(host, node, value)


def _fuzzy_score(query, candidate):
    q = "".join(str(query).lower().split())
    text = str(candidate).lower()
    if not q:
        return 0
    found = text.find(q)
    if found >= 0:
        return 1000 - found * 4 - (len(text) - len(q))
    position = -1
    gaps = 0
    for char in q:
        next_position = text.find(char, position + 1)
        if next_position < 0:
            return None
        if position >= 0:
            gaps += next_position - position - 1
        position = next_position
    return 500 - gaps * 5 - (len(text) - len(q))


def _matching_commands(state, query):
    recents = list(state.get("recent_commands", []))
    if not str(query).strip():
        recent_commands = [c for c in COMMANDS if c["id"] in recents]
        recent_commands.sort(key=lambda c: recents.index(c["id"]))
        return recent_commands + [c for c in COMMANDS if c["id"] not in recents]
    ranked = []
    for index, command in enumerate(COMMANDS):
        haystack = " ".join(
            [
                command["id"],
                command["label"],
                command.get("hint", ""),
                command.get("keywords", ""),
            ]
        )
        score = _fuzzy_score(query, haystack)
        if score is None:
            continue
        recent_position = (
            recents.index(command["id"]) if command["id"] in recents else len(recents) + index
        )
        bonus = 25 if command["id"] in recents else 0
        ranked.append((score + bonus, recent_position, index, command))
    ranked.sort(key=lambda entry: (-entry[0], entry[1], entry[2]))
    return [entry[3] for entry in ranked]


def _refresh_palette(host, state):
    query = str(state.get("palette_query", ""))
    matches = _matching_commands(state, query)
    for index in range(RESULT_COUNT):
        node = f"palette-result-{index}"
        if index < len(matches):
            command = matches[index]
            hint = command.get("hint", "")
            label = command["label"] + (f"   [{hint}]" if hint else "")
            _set_node_text(host, node, label)
            _set_visible(host, node, True)
            _set_enabled(host, node, True)
        else:
            _set_visible(host, node, False)
            _set_enabled(host, node, False)
    if not query.strip():
        recent_ids = [cid for cid in state.get("recent_commands", []) if cid in {c["id"] for c in COMMANDS}]
        recent_labels = [next(c["label"] for c in COMMANDS if c["id"] == cid) for cid in recent_ids[:2]]
        status = (
            "Recent: " + " -> ".join(recent_labels) + " · type to filter"
            if recent_labels
            else f"{len(COMMANDS)} commands · type to filter · Enter runs top match"
        )
    elif not matches:
        status = "No matching commands — try 'new', 'save', 'open' or 'clear'"
    else:
        status = f"{len(matches)} match(es) · Enter runs {matches[0]['label']}"
    _set_node_text(host, "palette-status", status)
    visible_count = min(len(matches), RESULT_COUNT)
    _set_height(host, "palette-panel", 132 + 46 * visible_count)


def _apply_palette(host, state, focus_search=False):
    is_open = bool(state.get("palette_open", False))
    _set_visible(host, "palette-panel", is_open)
    if not is_open:
        for index in range(RESULT_COUNT):
            _set_visible(host, f"palette-result-{index}", False)
        return
    query = str(state.get("palette_query", ""))
    try:
        if host.request("getText", node="palette-search")["text"] != query:
            host.request("setText", node="palette-search", text=query, notify=False)
    except Exception:
        pass
    _refresh_palette(host, state)
    if focus_search:
        try:
            host.request("setSelection", node="palette-search", start=len(query), end=len(query))
        except Exception:
            pass


def _focus_editor(host):
    try:
        editor_state = host.request("getEditorState", node="notepad-text")
        anchor = int(editor_state.get("anchor", 0))
        cursor = int(editor_state.get("cursor", 0))
        host.request("setSelection", node="notepad-text", start=anchor, end=cursor)
    except Exception:
        pass


def _open_palette(host, state):
    if state.get("file_dialog_open"):
        _dismiss_file_dialog(host, state, focus_editor=False)
    state["palette_open"] = True
    state["palette_query"] = ""
    _apply_palette(host, state, focus_search=True)


def _close_palette(host, state, focus_editor=True):
    state["palette_open"] = False
    state["palette_query"] = ""
    _apply_palette(host, state)
    if focus_editor:
        _focus_editor(host)


def _display_path(path):
    target = Path(path)
    try:
        return target.resolve().relative_to(BUILD_DIR.resolve()).as_posix()
    except Exception:
        return str(target)


def _dialog_cwd(state):
    raw = str(state.get("file_dialog_cwd") or "").strip()
    cwd = Path(raw) if raw else BUILD_DIR
    if not cwd.is_absolute():
        cwd = BUILD_DIR / cwd
    try:
        return cwd.resolve()
    except Exception:
        return cwd


def _dialog_target(state):
    raw = str(state.get("file_dialog_path") or "").strip()
    if not raw:
        return None
    target = Path(raw)
    if not target.is_absolute():
        target = _dialog_cwd(state) / target
    try:
        return target.resolve()
    except Exception:
        return target


def _dialog_page_count(state):
    entries = state.get("file_dialog_entries", [])
    return max(1, (len(entries) + FILE_DIALOG_ROWS - 1) // FILE_DIALOG_ROWS)


def _read_dialog_entries(state):
    cwd = _dialog_cwd(state)
    entries = []
    error = ""
    try:
        if not cwd.exists() or not cwd.is_dir():
            raise FileNotFoundError(f"Folder not found: {_display_path(cwd)}")
        for item in cwd.iterdir():
            try:
                is_dir = item.is_dir()
            except OSError:
                is_dir = False
            entries.append({"name": item.name, "path": str(item), "is_dir": is_dir})
    except Exception as exc:
        error = f"Folder unavailable: {exc}"
    entries.sort(key=lambda item: (not item["is_dir"], item["name"].casefold(), item["name"]))
    state["file_dialog_entries"] = entries
    if error:
        state["file_dialog_error"] = error


def _refresh_file_dialog(host, state):
    mode = str(state.get("file_dialog_mode", "open"))
    _set_node_text(host, "file-dialog-title",
        "SAVE FILE" if mode == "save" else "OPEN FILE")
    _set_node_text(host, "file-dialog-cwd", _display_path(_dialog_cwd(state)))
    path_text = str(state.get("file_dialog_path", ""))
    try:
        if host.request("getText", node="file-dialog-path")["text"] != path_text:
            host.request("setText", node="file-dialog-path", text=path_text, notify=False)
    except Exception:
        pass
    entries = state.get("file_dialog_entries", [])
    pages = _dialog_page_count(state)
    page = max(0, min(int(state.get("file_dialog_page", 0)), pages - 1))
    state["file_dialog_page"] = page
    visible = entries[page * FILE_DIALOG_ROWS:(page + 1) * FILE_DIALOG_ROWS]
    for index in range(FILE_DIALOG_ROWS):
        node = f"file-dialog-entry-{index}"
        if index < len(visible):
            entry = visible[index]
            label = ("DIR   " if entry.get("is_dir") else "FILE  ") + entry["name"]
            _set_node_text(host, node, label)
            _set_visible(host, node, True)
            _set_enabled(host, node, True)
        else:
            _set_visible(host, node, False)
            _set_enabled(host, node, False)
    cwd = _dialog_cwd(state)
    try:
        at_root = cwd == cwd.parent
    except Exception:
        at_root = True
    _set_enabled(host, "file-dialog-up", not at_root)
    _set_enabled(host, "file-dialog-prev", page > 0)
    _set_enabled(host, "file-dialog-next", page + 1 < pages)
    overwrite = bool(state.get("file_dialog_overwrite"))
    confirm = "Overwrite" if overwrite else ("Save" if mode == "save" else "Open")
    _set_node_text(host, "file-dialog-confirm", confirm)
    error = str(state.get("file_dialog_error", "")).strip()
    if error:
        status = error
    elif overwrite:
        target = _dialog_target(state)
        status = f"File exists: {target.name if target else ''} — Overwrite or Cancel"
    elif not entries:
        status = "This folder is empty — type a path or go Up"
    elif mode == "save":
        status = f"{len(entries)} item(s) · enter a file name and press Save"
    else:
        status = f"{len(entries)} item(s) · press Enter or choose a file"
    if not error and not overwrite and len(entries) > FILE_DIALOG_ROWS:
        status += f" · page {page + 1}/{pages}"
    _set_node_text(host, "file-dialog-status", status)
    _set_height(host, "file-dialog-panel",
        FILE_DIALOG_BASE_HEIGHT + FILE_DIALOG_ROW_HEIGHT * len(visible))


def _apply_file_dialog(host, state, focus_path=False):
    is_open = bool(state.get("file_dialog_open", False))
    _set_visible(host, "file-dialog-panel", is_open)
    if not is_open:
        for index in range(FILE_DIALOG_ROWS):
            _set_visible(host, f"file-dialog-entry-{index}", False)
        return
    _refresh_file_dialog(host, state)
    if focus_path:
        length = len(str(state.get("file_dialog_path", "")))
        try:
            host.request("setSelection", node="file-dialog-path", start=0, end=length)
        except Exception:
            pass


def _navigate_file_dialog(host, state, cwd):
    target = Path(cwd)
    try:
        target = target.resolve()
    except Exception:
        pass
    if not target.exists() or not target.is_dir():
        state["file_dialog_error"] = f"Folder not found: {_display_path(target)}"
        _apply_file_dialog(host, state)
        return
    state["file_dialog_cwd"] = str(target)
    state["file_dialog_page"] = 0
    state["file_dialog_path"] = ""
    state["file_dialog_error"] = ""
    state["file_dialog_overwrite"] = False
    _read_dialog_entries(state)
    _apply_file_dialog(host, state, focus_path=True)


def _open_file_dialog(host, state, mode):
    if state.get("palette_open"):
        _close_palette(host, state, focus_editor=False)
    if state.get("file_dialog_open"):
        _dismiss_file_dialog(host, state)
        return
    path = _resolve_path(state)
    try:
        initial = str(path.resolve())
    except Exception:
        initial = str(path)
    name = path.name or _default_path(state)
    request = {
        "mode": mode,
        "title": "Save File" if mode == "save" else "Open File",
        "initialPath": initial,
        "defaultFileName": name,
        "acceptLabel": "Save" if mode == "save" else "Open",
        "width": 760,
        "height": 540,
    }
    try:
        _write_json_atomic(_owned_dialog_request_path(host), request)
        host.request("click", node=OWNED_DIALOG_NODE)
        info = _owned_dialog_module(host)
    except Exception as error:
        state["file_dialog_open"] = False
        state["file_dialog_mode"] = ""
        state["file_dialog_error"] = str(error)
        state["message"] = f"File dialog failed: {error}"
        _update_status(host, state)
        return
    if not info.get("open"):
        state["file_dialog_open"] = False
        state["file_dialog_mode"] = ""
        detail = str(info.get("error") or "dialog did not open")
        state["file_dialog_error"] = detail
        state["message"] = f"File dialog failed: {detail}"
        _update_status(host, state)
        return
    state["file_dialog_open"] = True
    state["file_dialog_mode"] = str(info.get("mode") or mode)
    state["file_dialog_kind"] = "owned"
    state["file_dialog_error"] = str(info.get("error") or "")
    state["file_dialog_overwrite"] = False


def _close_file_dialog(host, state, focus_editor=True):
    state["file_dialog_open"] = False
    state["file_dialog_error"] = ""
    state["file_dialog_overwrite"] = False
    _apply_file_dialog(host, state)
    if focus_editor:
        _focus_editor(host)


def _dismiss_file_dialog(host, state, focus_editor=False):
    was_open = bool(state.get("file_dialog_open", False))
    if was_open:
        try:
            if state.get("file_dialog_kind") == "owned":
                info = _owned_dialog_module(host)
                if info.get("open"):
                    host.request("click", node=OWNED_DIALOG_NODE)
            else:
                host.request("dismissFileDialog")
        except Exception:
            pass
    state["file_dialog_open"] = False
    state["file_dialog_mode"] = ""
    state["file_dialog_error"] = ""
    state["file_dialog_overwrite"] = False
    if focus_editor:
        _focus_editor(host)


def _handle_file_dialog_result(host, state, event):
    accepted = bool(event.get("accepted", False))
    mode = str(state.get("file_dialog_mode") or "open")
    state["file_dialog_open"] = False
    state["file_dialog_mode"] = ""
    state["file_dialog_kind"] = ""
    state["file_dialog_error"] = ""
    state["file_dialog_overwrite"] = False
    if not accepted:
        _focus_editor(host)
        return
    raw = str(event.get("path") or "").strip()
    if not raw:
        state["message"] = "File dialog failed: no path selected"
        _update_status(host, state)
        _focus_editor(host)
        return
    target = Path(raw)
    display = _display_path(target)
    if mode == "open":
        try:
            text = target.read_text(encoding="utf-8")
        except Exception as error:
            detail = getattr(error, "strerror", None) or str(error)
            state["message"] = f"Open failed: {detail}"
            _update_status(host, state)
            _focus_editor(host)
            return
        state["path"] = display
        state["text"] = text
        state["message"] = f"Opened {display}"
        _sync_path(host, state)
        _set_editor_text(host, text)
        _update_status(host, state)
        _focus_editor(host)
        return
    try:
        target.write_text(state.get("text", ""), encoding="utf-8")
    except Exception as error:
        detail = getattr(error, "strerror", None) or str(error)
        state["message"] = f"Save failed: {detail}"
        _update_status(host, state)
        _focus_editor(host)
        return
    state["path"] = display
    state["message"] = f"Saved {display}"
    _sync_path(host, state)
    _update_status(host, state)
    _focus_editor(host)


def _handle_owned_dialog_result(host, state):
    info = _owned_dialog_module(host)
    if not info:
        return
    try:
        serial = int(info.get("resultSerial", 0) or 0)
    except (TypeError, ValueError):
        serial = 0
    if serial <= _owned_dialog_serial(state):
        return
    state["owned_dialog_serial"] = serial
    state["file_dialog_kind"] = "owned"
    if not state.get("file_dialog_mode"):
        state["file_dialog_mode"] = str(info.get("mode") or "open")
    _handle_file_dialog_result(host, state, {
        "accepted": bool(info.get("accepted")),
        "path": str(info.get("resultPath") or ""),
    })


def _reconcile_owned_dialog(host, state):
    info = _owned_dialog_module(host)
    if not info:
        return
    try:
        serial = int(info.get("resultSerial", 0) or 0)
    except (TypeError, ValueError):
        serial = 0
    if serial > _owned_dialog_serial(state):
        state["owned_dialog_serial"] = serial
        state["file_dialog_kind"] = "owned"
        if not state.get("file_dialog_mode"):
            state["file_dialog_mode"] = str(info.get("mode") or "open")
        _handle_file_dialog_result(host, state, {
            "accepted": bool(info.get("accepted")),
            "path": str(info.get("resultPath") or ""),
        })
        return
    if info.get("open"):
        state["file_dialog_open"] = True
        state["file_dialog_kind"] = "owned"
        state["file_dialog_mode"] = str(info.get("mode") or
            state.get("file_dialog_mode") or "open")
        state["file_dialog_error"] = str(info.get("error") or "")
        return
    if state.get("file_dialog_kind") == "owned" or state.get("file_dialog_open"):
        state["file_dialog_open"] = False
        state["file_dialog_mode"] = ""
        state["file_dialog_kind"] = ""
        state["file_dialog_error"] = str(info.get("error") or "")
        state["file_dialog_overwrite"] = False
        return


def _confirm_file_dialog(host, state):
    mode = str(state.get("file_dialog_mode", "open"))
    raw = str(state.get("file_dialog_path", "")).strip()
    state["file_dialog_error"] = ""
    if not raw:
        state["file_dialog_error"] = "Enter a file name or path"
        _apply_file_dialog(host, state)
        return
    target = _dialog_target(state)
    if target is None:
        state["file_dialog_error"] = "Enter a file name or path"
        _apply_file_dialog(host, state)
        return
    try:
        if target.exists() and target.is_dir():
            _navigate_file_dialog(host, state, target)
            return
    except Exception:
        pass
    if mode == "open":
        try:
            text = target.read_text(encoding="utf-8")
        except FileNotFoundError:
            state["file_dialog_error"] = f"Open failed: {_display_path(target)} not found"
            _apply_file_dialog(host, state)
            return
        except Exception as exc:
            detail = getattr(exc, "strerror", None) or str(exc)
            state["file_dialog_error"] = f"Open failed: {detail}"
            _apply_file_dialog(host, state)
            return
        display = _display_path(target)
        state["path"] = display
        state["text"] = text
        state["message"] = f"Opened {display}"
        state["file_dialog_open"] = False
        state["file_dialog_error"] = ""
        state["file_dialog_overwrite"] = False
        _sync_path(host, state)
        _set_editor_text(host, text)
        _apply_file_dialog(host, state)
        _update_status(host, state)
        _focus_editor(host)
        return
    try:
        if not target.parent.exists() or not target.parent.is_dir():
            state["file_dialog_overwrite"] = False
            state["file_dialog_error"] = (
                f"Save failed: folder not found: {_display_path(target.parent)}"
            )
            _apply_file_dialog(host, state)
            return
        if target.exists() and not state.get("file_dialog_overwrite"):
            state["file_dialog_overwrite"] = True
            _apply_file_dialog(host, state)
            return
        target.write_text(state.get("text", ""), encoding="utf-8")
        display = _display_path(target)
        state["path"] = display
        state["message"] = f"Saved {display}"
        state["file_dialog_open"] = False
        state["file_dialog_error"] = ""
        state["file_dialog_overwrite"] = False
        _sync_path(host, state)
        _apply_file_dialog(host, state)
        _update_status(host, state)
        _focus_editor(host)
    except Exception as exc:
        detail = getattr(exc, "strerror", None) or str(exc)
        state["file_dialog_overwrite"] = False
        state["file_dialog_error"] = f"Save failed: {detail}"
        _apply_file_dialog(host, state)


def _select_file_dialog_entry(host, state, index):
    entries = state.get("file_dialog_entries", [])
    page = int(state.get("file_dialog_page", 0))
    position = page * FILE_DIALOG_ROWS + index
    if position < 0 or position >= len(entries):
        return
    entry = entries[position]
    if entry.get("is_dir"):
        _navigate_file_dialog(host, state, Path(entry["path"]))
        return
    state["file_dialog_error"] = ""
    state["file_dialog_overwrite"] = False
    if str(state.get("file_dialog_mode", "open")) == "save":
        state["file_dialog_path"] = entry["name"]
        _apply_file_dialog(host, state, focus_path=True)
        return
    state["file_dialog_path"] = entry["name"]
    _confirm_file_dialog(host, state)


def _change_file_dialog_page(host, state, delta):
    pages = _dialog_page_count(state)
    page = max(0, min(int(state.get("file_dialog_page", 0)) + delta, pages - 1))
    state["file_dialog_page"] = page
    state["file_dialog_error"] = ""
    state["file_dialog_overwrite"] = False
    _apply_file_dialog(host, state)


def _record_recent(state, command_id):
    recents = [value for value in state.get("recent_commands", []) if value != command_id]
    recents.insert(0, command_id)
    state["recent_commands"] = recents[:MAX_RECENTS]


def _execute_command(host, state, command_id):
    valid_ids = {command["id"] for command in COMMANDS}
    if command_id not in valid_ids:
        return
    _record_recent(state, command_id)
    if state.get("palette_open"):
        _close_palette(host, state, focus_editor=False)
    if command_id == "file.open":
        _open_file_dialog(host, state, "open")
        return
    if command_id == "file.save":
        _open_file_dialog(host, state, "save")
        return
    if state.get("file_dialog_open"):
        _dismiss_file_dialog(host, state, focus_editor=False)
    if command_id == "file.new":
        state["text"] = ""
        state["path"] = "untitled.txt"
        state["message"] = "New document"
        _sync_path(host, state)
        _set_editor_text(host, "")
        _update_status(host, state)
    elif command_id == "edit.clear":
        state["text"] = ""
        state["message"] = "Cleared"
        _set_editor_text(host, "")
        _update_status(host, state)


def restore(host, state):
    _default_path(state)
    _normalize_recents(state)
    if "text" not in state:
        state["text"] = _get_editor_text(host)
    _sync_path(host, state)
    _set_editor_text(host, state.get("text", ""))
    _update_status(host, state)
    state["palette_open"] = False
    state["palette_query"] = ""
    state["file_dialog_page"] = 0
    state["file_dialog_entries"] = []
    state["owned_dialog_serial"] = _owned_dialog_serial(state)
    _apply_palette(host, state)
    _apply_file_dialog(host, state)
    _reconcile_owned_dialog(host, state)


def handle(host, state, event):
    kind = event.get("event")
    node = event.get("node")
    if kind == "fileDialogResult":
        _handle_file_dialog_result(host, state, event)
        return
    if kind in ("editor", "change"):
        if node == "palette-search":
            try:
                state["palette_query"] = host.request("getText", node=node)["text"]
            except Exception:
                state["palette_query"] = ""
            if state.get("palette_open"):
                _refresh_palette(host, state)
            return
        if node == "file-dialog-path":
            try:
                state["file_dialog_path"] = host.request("getText", node=node)["text"]
            except Exception:
                state["file_dialog_path"] = ""
            state["file_dialog_error"] = ""
            state["file_dialog_overwrite"] = False
            if state.get("file_dialog_open"):
                _apply_file_dialog(host, state)
            return
        if node == "notepad-text" and event.get("kind", "change") in ("change", "editor"):
            state["text"] = _get_editor_text(host)
            state["message"] = "Edited"
            _update_status(host, state)
        elif node == "notepad-path":
            state["path"] = host.request("getText", node=node)["text"]
            state["message"] = "Ready"
            _update_status(host, state)
        return

    if kind != "action":
        return
    action = event.get("action")
    if action == "owned.dialog.result":
        _handle_owned_dialog_result(host, state)
        return
    if action == "palette.open":
        _open_palette(host, state)
        return
    if action == "palette.close":
        _close_palette(host, state)
        return
    if action == "palette.submit":
        matches = _matching_commands(state, state.get("palette_query", ""))
        if matches:
            _execute_command(host, state, matches[0]["id"])
        return
    if isinstance(action, str) and action.startswith("palette.result."):
        try:
            index = int(action.rsplit(".", 1)[1])
        except (TypeError, ValueError):
            return
        matches = _matching_commands(state, state.get("palette_query", ""))
        if 0 <= index < len(matches):
            _execute_command(host, state, matches[index]["id"])
        return
    if action == "file.dialog.cancel":
        _dismiss_file_dialog(host, state)
        return
    if action == "file.dialog.up":
        cwd = _dialog_cwd(state)
        try:
            parent = cwd.parent
        except Exception:
            parent = cwd
        if parent != cwd:
            _navigate_file_dialog(host, state, parent)
        return
    if action == "file.dialog.prev":
        _change_file_dialog_page(host, state, -1)
        return
    if action == "file.dialog.next":
        _change_file_dialog_page(host, state, 1)
        return
    if action == "file.dialog.confirm":
        _confirm_file_dialog(host, state)
        return
    if isinstance(action, str) and action.startswith("file.dialog.entry."):
        try:
            index = int(action.rsplit(".", 1)[1])
        except (TypeError, ValueError):
            return
        _select_file_dialog_entry(host, state, index)
        return
    if action in {command["id"] for command in COMMANDS}:
        _execute_command(host, state, action)
