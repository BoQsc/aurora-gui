"""Application state and actions. Windowing and UI rendering belong to the host."""


def item_label(count):
    suffix = "s" if count != 1 else ""
    ready = " · ready" if count > 1 else ""
    return f"{count} item{suffix}{ready}"


def item_names(state):
    count = max(0, int(state.get("items", 0)))
    names = state.get("item-names")
    if not isinstance(names, list) or len(names) != count:
        return [f"Item {i + 1}" for i in range(count)]
    return [str(name) for name in names]


def set_items(state, names):
    names = [str(name) for name in names]
    state["items"] = len(names)
    if names == [f"Item {i + 1}" for i in range(len(names))]:
        state.pop("item-names", None)
    else:
        state["item-names"] = names


def status_text(state, message=None):
    if message:
        return message
    count = max(0, int(state.get("items", 0)))
    chars = len(str(state.get("workspace-notes", "")))
    items = "item" if count == 1 else "items"
    return f"Autosaved · {count} {items} · {chars} note characters"


def sync_controls(host, state, message=None, include_heading=False):
    count = max(0, int(state.get("items", 0)))
    undo = max(0, int(state.get("undo-items", 0)))
    if include_heading and "workspace-name" in state:
        name = str(state.get("workspace-name", "")).strip() or "Untitled workspace"
        host.request("setText", node="heading", text=name)
    host.request("setText", node="item-count", text=item_label(count))
    host.request("setEnabled", node="remove-item", enabled=count > 0)
    host.request("setEnabled", node="clear-items", enabled=count > 0)
    host.request("setEnabled", node="undo-clear", enabled=undo > 0)
    names = item_names(state)
    host.request("setText", node="item-list", text="\n".join(names) if names else "No items yet.")
    host.request("setText", node="status", text=status_text(state, message))


def restore(host, state, include_heading=True):
    for node in ("workspace-name", "workspace-notes"):
        if node in state:
            if host.request("getText", node=node)["text"] != state[node]:
                host.request("setText", node=node, text=state[node], notify=False)
    sync_controls(host, state, include_heading=include_heading)


def on_scene_reloaded(host, state):
    restore(host, state, include_heading=False)


def handle(host, state, event):
    node = event.get("node")
    if node in ("workspace-name", "workspace-notes") and event.get("event") in ("change", "editor"):
        state[node] = host.request("getText", node=node)["text"]
        sync_controls(host, state, include_heading=(node == "workspace-name"))
    if event.get("event") == "action" and event.get("action") == "add-item":
        names = item_names(state)
        entered = host.request("getText", node="item-entry")["text"].strip()
        names.append(entered or f"Item {len(names) + 1}")
        set_items(state, names)
        state.pop("undo-items", None)
        state.pop("undo-item-names", None)
        host.request("setText", node="item-entry", text="", notify=False)
        sync_controls(host, state)
    if event.get("event") == "action" and event.get("action") == "remove-item":
        names = item_names(state)
        if names:
            names.pop()
        set_items(state, names)
        state.pop("undo-items", None)
        state.pop("undo-item-names", None)
        sync_controls(host, state)
    if event.get("event") == "action" and event.get("action") == "clear-items":
        names = item_names(state)
        if names:
            state["undo-items"] = len(names)
            defaults = [f"Item {i + 1}" for i in range(len(names))]
            if names != defaults:
                state["undo-item-names"] = names
            else:
                state.pop("undo-item-names", None)
        state["items"] = 0
        state.pop("item-names", None)
        sync_controls(host, state, f"Cleared {len(names)} items · Undo clear available" if names else "No items to clear")
    if event.get("event") == "action" and event.get("action") == "undo-clear":
        count = max(0, int(state.get("undo-items", 0)))
        if count > 0:
            names = state.pop("undo-item-names", None)
            if not isinstance(names, list) or len(names) != count:
                names = [f"Item {i + 1}" for i in range(count)]
            set_items(state, names)
            state.pop("undo-items", None)
            sync_controls(host, state, f"Restored {count} items · autosaved")
