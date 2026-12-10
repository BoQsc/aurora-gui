"""Application state and actions. Windowing and UI rendering belong to the host."""


def restore(host, state):
    for node in ("workspace-name", "workspace-notes"):
        if node in state:
            if host.request("getText", node=node)["text"] != state[node]:
                host.request("setText", node=node, text=state[node], notify=False)
    count = state.get("items", 0)
    host.request("setText", node="item-count", text=f"{count} item" + ("s" if count != 1 else ""))


def handle(host, state, event):
    node = event.get("node")
    if node in ("workspace-name", "workspace-notes") and event.get("event") in ("change", "editor"):
        state[node] = host.request("getText", node=node)["text"]
    if event.get("event") == "action" and event.get("action") == "add-item":
        state["items"] = state.get("items", 0) + 1
        count = state["items"]
        host.request("setText", node="item-count", text=f"{count} item" + ("s" if count != 1 else ""))
