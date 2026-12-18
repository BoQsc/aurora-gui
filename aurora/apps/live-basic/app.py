"""Application state and actions. Windowing and UI rendering belong to the host."""


def _set_count(host, state):
    count = state.get("items", 0)
    host.request("setText", node="item-count", text=f"{count} item" + ("s" if count != 1 else ""))


def restore(host, state):
    for node in ("workspace-name", "workspace-notes"):
        if node in state:
            if host.request("getText", node=node)["text"] != state[node]:
                host.request("setText", node=node, text=state[node], notify=False)
    _set_count(host, state)


def handle(host, state, event):
    node = event.get("node")
    if node in ("workspace-name", "workspace-notes") and event.get("event") in ("change", "editor"):
        state[node] = host.request("getText", node=node)["text"]
    if event.get("event") == "action":
        action = event.get("action")
        if action == "add-item":
            state["items"] = state.get("items", 0) + 1
            _set_count(host, state)
        elif action == "clear-notes":
            state["workspace-notes"] = ""
            host.request("setText", node="workspace-notes", text="", notify=False)
        elif action == "new-workspace":
            state["workspace-name"] = "Untitled workspace"
            state["workspace-notes"] = ""
            state["items"] = 0
            host.request("setText", node="workspace-name", text=state["workspace-name"], notify=False)
            host.request("setText", node="workspace-notes", text="", notify=False)
            _set_count(host, state)
