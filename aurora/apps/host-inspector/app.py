"""Live Aurora Host inspector controller.

The built-in host.inspector component owns its selection/details state and
persists it to build/inspector-state.json. This controller only records the
latest action event for the live application state file.
"""
def restore(host, state):
    return None


def handle(host, state, event):
    if event.get("event") == "action":
        state["lastAction"] = event.get("action", "")
