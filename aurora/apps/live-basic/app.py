"""Live Notepad controller. The host owns the window, widgets and editor."""
from __future__ import annotations

from pathlib import Path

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


def _default_path(state):
    path = str(state.get("path") or "notes.txt").strip() or "notes.txt"
    state["path"] = path
    return path


def _resolve_path(state):
    raw = _default_path(state)
    path = Path(raw)
    return path if path.is_absolute() else BUILD_DIR / path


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
    state["palette_open"] = True
    state["palette_query"] = ""
    _apply_palette(host, state, focus_search=True)


def _close_palette(host, state, focus_editor=True):
    state["palette_open"] = False
    state["palette_query"] = ""
    _apply_palette(host, state)
    if focus_editor:
        _focus_editor(host)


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
        _close_palette(host, state)
    if command_id == "file.new":
        state["text"] = ""
        state["path"] = "untitled.txt"
        state["message"] = "New document"
        _sync_path(host, state)
        _set_editor_text(host, "")
        _update_status(host, state)
    elif command_id == "file.save":
        try:
            path = _resolve_path(state)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(state.get("text", ""), encoding="utf-8")
            state["message"] = f"Saved {_default_path(state)}"
        except Exception as error:
            state["message"] = f"Save failed: {error}"
        _update_status(host, state)
    elif command_id == "file.open":
        try:
            path = _resolve_path(state)
            state["text"] = path.read_text(encoding="utf-8")
            state["message"] = f"Opened {_default_path(state)}"
            _set_editor_text(host, state["text"])
        except Exception as error:
            state["message"] = f"Open failed: {error}"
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
    _apply_palette(host, state)


def handle(host, state, event):
    kind = event.get("event")
    node = event.get("node")
    if kind in ("editor", "change"):
        if node == "palette-search":
            try:
                state["palette_query"] = host.request("getText", node=node)["text"]
            except Exception:
                state["palette_query"] = ""
            if state.get("palette_open"):
                _refresh_palette(host, state)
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
    if action in {command["id"] for command in COMMANDS}:
        _execute_command(host, state, action)
