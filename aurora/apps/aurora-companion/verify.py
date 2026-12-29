#!/usr/bin/env python3
"""Verify Aurora Companion on the shared Aurora Host.

A local streaming stub drives deterministic end-to-end tests: real SSE
streaming UI updates, tool calls (remember, calculate, workspace files,
recall), growing memory/context across turns, Stop, New chat, persistence,
scene/app.py reload recovery, and pixel/layout evidence. A second disposable
fixture uses an unreachable settings override for the provider error path.
"""
from __future__ import annotations

import argparse
import importlib.util
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

PROJECT = Path(__file__).resolve().parent
AURORA = PROJECT.parents[1]
sys.path.insert(0, str(AURORA / "aurora-host/tools"))
from live_scene_app import LiveWorkflowViolation, build_host, refuse_if_live_host_running


# --------------------------------------------------------------------------
# Unit checks (pure functions of the controller)
# --------------------------------------------------------------------------

def load_app_module():
    spec = importlib.util.spec_from_file_location("companion_app_under_test", PROJECT / "app.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def unit_checks(app) -> None:
    call = app._parse_tool_call('{"tool":"remember","args":{"fact":"x"}}')
    assert call == ("remember", {"fact": "x"}), call
    call = app._parse_tool_call('```json\n{"tool":"calculate","args":{"expression":"1+1"}}\n```')
    assert call == ("calculate", {"expression": "1+1"}), call
    assert app._parse_tool_call("Hello there, just chatting.") is None
    assert app._parse_tool_call('{"not":"a tool"}') is None
    assert app._parse_tool_call("{broken") is None

    assert app._safe_eval("6*7") == 42
    assert app._safe_eval("(12+8)*3") == 60
    assert app._safe_eval("2^10") == 1024
    assert app._safe_eval("sqrt(81)") == 9
    assert app._safe_eval("round(pi, 2)") == 3.14
    for bad in ("__import__('os').system('echo x')", "2**10000", "1/0", "open('x')", "x", ""):
        try:
            app._safe_eval(bad)
            raise AssertionError(f"unsafe/invalid expression accepted: {bad!r}")
        except ValueError:
            pass

    target = app._safe_workspace_path("notes/plan.md")
    assert target.name == "plan.md" and target.parent.name == "notes", target
    for bad in ("../escape.txt", "C:/Windows/x", "/etc/passwd", "a/../../b", "", "."):
        try:
            app._safe_workspace_path(bad)
            raise AssertionError(f"unsafe workspace path accepted: {bad!r}")
        except ValueError:
            pass

    state = {"messages": [
        {"role": "user", "content": "Hello"},
        {"role": "assistant", "content": "Hi there"},
    ]}
    text = app._transcript_text(state)
    assert text.index("Companion:\nHi there") < text.index("You:\nHello"), text
    assert app._transcript_text(state, "streaming part").startswith("Companion:\nstreaming part")
    assert app._looks_like_tool('  {"tool":') and app._looks_like_tool("```json")
    assert not app._looks_like_tool("Plain reply")

    assert app._model_for_endpoint("https://opencode.ai/zen/go/v1", "deepseek/deepseek-v4.1-flash") == "deepseek-v4.1-flash"
    assert app._model_for_endpoint("https://api.commandcode.ai/provider/v1", "deepseek-v4.1-flash") == "deepseek/deepseek-v4.1-flash"
    old = os.environ.get("AURORA_COMPANION_SETTINGS")
    os.environ["AURORA_COMPANION_SETTINGS"] = str(PROJECT / "build" / "definitely-missing-settings.json")
    try:
        try:
            app._provider_candidates()
            raise AssertionError("missing settings should raise")
        except app.CompanionError as error:
            assert "settings weren't found" in str(error), str(error)
    finally:
        if old is None:
            os.environ.pop("AURORA_COMPANION_SETTINGS", None)
        else:
            os.environ["AURORA_COMPANION_SETTINGS"] = old


# --------------------------------------------------------------------------
# Local streaming stub (OpenAI-compatible chat/completions with SSE)
# --------------------------------------------------------------------------

class Stub:
    def __init__(self):
        self.lock = threading.Lock()
        self.script: list[dict] = []
        self.requests: list[dict] = []
        stub = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def _emit(self, piece: str):
                payload = json.dumps(
                    {"choices": [{"delta": {"content": piece}, "index": 0}]},
                    ensure_ascii=False,
                )
                self.wfile.write(("data: " + payload + "\n\n").encode("utf-8"))
                self.wfile.flush()

            def _done(self):
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0") or 0)
                raw = self.rfile.read(length)
                try:
                    body = json.loads(raw.decode("utf-8"))
                except Exception:
                    body = {}
                with stub.lock:
                    stub.requests.append({
                        "messages": json.loads(json.dumps(body.get("messages", []))),
                        "model": body.get("model"),
                        "stream": body.get("stream"),
                        "auth": self.headers.get("Authorization"),
                        "session": (self.headers.get("CommandCode-Session-Id")
                                    or self.headers.get("x-opencode-session")),
                    })
                    entry = stub.script.pop(0) if stub.script else {
                        "kind": "stream", "chunks": ["Okay."], "gap": 0.0, "hold": 0.0, "after": [],
                    }
                try:
                    if entry.get("kind") == "error":
                        payload = json.dumps({"error": {"message": "stub error"}}).encode("utf-8")
                        self.send_response(int(entry.get("code", 500)))
                        self.send_header("Content-Type", "application/json")
                        self.send_header("Content-Length", str(len(payload)))
                        self.end_headers()
                        self.wfile.write(payload)
                        return
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.end_headers()
                    gap = float(entry.get("gap", 0.0))
                    for piece in entry.get("chunks", []):
                        self._emit(piece)
                        if gap > 0:
                            time.sleep(gap)
                    hold = float(entry.get("hold", 0.0))
                    if hold > 0:
                        time.sleep(hold)
                        for piece in entry.get("after", []):
                            self._emit(piece)
                    self._done()
                except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, OSError):
                    pass

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.httpd.daemon_threads = True
        self.httpd.stub = self
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    def push(self, *entries: dict) -> None:
        with self.lock:
            self.script.extend(entries)

    def snapshot(self) -> list[dict]:
        with self.lock:
            return json.loads(json.dumps(self.requests))

    def stop(self) -> None:
        try:
            self.httpd.shutdown()
            self.httpd.server_close()
        except Exception:
            pass


def stub_tool(name: str, args: dict, chunks: int = 2, gap: float = 0.02) -> dict:
    raw = json.dumps({"tool": name, "args": args}, ensure_ascii=False)
    if chunks > 1 and len(raw) > 2:
        mid = max(1, len(raw) // 2)
        parts = [raw[:mid], raw[mid:]]
    else:
        parts = [raw]
    return {"kind": "stream", "chunks": parts, "gap": gap, "hold": 0.0, "after": []}


def stub_text(parts: list[str], gap: float = 0.12) -> dict:
    return {"kind": "stream", "chunks": parts, "gap": gap, "hold": 0.0, "after": []}


def stub_hold(first: str, after: list[str], hold: float = 2.5) -> dict:
    return {"kind": "stream", "chunks": [first], "gap": 0.0, "hold": hold, "after": after}


# --------------------------------------------------------------------------
# Host control helpers
# --------------------------------------------------------------------------

def request(port, command, **fields):
    request_id = int.from_bytes(os.urandom(6), "big")
    with socket.create_connection(("127.0.0.1", port), timeout=10) as client:
        client.sendall((json.dumps(dict(id=request_id, command=command, **fields)) + "\n").encode())
        for line in client.makefile("r", encoding="utf-8"):
            if line.startswith("RESPONSE "):
                result = json.loads(line[9:])
                if result.get("id") != request_id:
                    continue
                if not result.get("ok"):
                    raise RuntimeError(result)
                return result
    raise RuntimeError("host closed its control connection")


def until(predicate, timeout=15, interval=0.05, what="condition"):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        try:
            result = predicate()
            if result:
                return result
        except (OSError, ValueError, KeyError) as error:
            last = error
        time.sleep(interval)
    raise RuntimeError(f"timed out waiting for {what}" + (f": {last}" if last else ""))


def tree_text(port, node):
    for entry in request(port, "tree")["nodes"]:
        if entry.get("id") == node:
            return entry.get("text", "")
    raise KeyError(node)


def get_text(port, node):
    return request(port, "getText", node=node)["text"]


def node_center(port, node):
    rect = request(port, "getBounds", node=node)["rect"]
    return rect["x"] + rect["width"] / 2, rect["y"] + rect["height"] / 2


def click_node(port, node):
    x, y = node_center(port, node)
    request(port, "uiClick", x=round(x), y=round(y))


def press_key(port, key):
    request(port, "key", key=key, kind="down")
    request(port, "key", key=key, kind="up")


def contrast(a, b):
    def luminance(rgb):
        values = [value / 255 for value in rgb]
        values = [value / 12.92 if value <= .04045 else ((value + .055) / 1.055) ** 2.4 for value in values]
        return sum(x * weight for x, weight in zip(values, (.2126, .7152, .0722)))
    low, high = sorted((luminance(a), luminance(b)))
    return (high + .05) / (low + .05)


def find_node(node, node_id):
    if isinstance(node, dict):
        if node.get("id") == node_id:
            return node
        for child in node.get("children", []) or []:
            found = find_node(child, node_id)
            if found is not None:
                return found
    return None


def wait_tooltip(port, node, timeout=4):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        state = request(port, "tooltipState")["tooltip"]
        last = state
        if state.get("visible") is True and state.get("node") == node:
            return state
        time.sleep(.05)
    raise RuntimeError(f"tooltip did not appear for {node}: {last}")


# --------------------------------------------------------------------------
# Fixture lifecycle
# --------------------------------------------------------------------------

def launch_fixture(exe, output, env_extra=None, label="companion-check"):
    fixture = Path(tempfile.mkdtemp(prefix=f".{label}-", dir=AURORA / "apps")).resolve()
    log = (output / f"{label}.log").open("w", encoding="utf-8")
    for name in ("run.py", "app.py", "scene.json"):
        shutil.copy2(PROJECT / name, fixture / name)
    scene_path = fixture / "scene.json"
    scene = json.loads(scene_path.read_text(encoding="utf-8"))
    window = scene.get("window")
    if isinstance(window, dict):
        window["title"] = str(window.get("title", "Aurora app")) + " (verification fixture)"
        titlebar = find_node(scene.get("root", {}), "app-titlebar")
        if titlebar is not None:
            titlebar["text"] = window["title"]
    scene_path.write_text(json.dumps(scene), encoding="utf-8")
    env = os.environ.copy()
    env.pop("AURORA_COMPANION_SETTINGS", None)
    if env_extra:
        env.update(env_extra)
    process = subprocess.Popen(
        [sys.executable, "-B", str(fixture / "run.py"), "--host", str(exe), "--minimized"],
        stdout=log, stderr=subprocess.STDOUT, env=env,
        creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0,
    )
    meta_path = fixture / "build/live.json"
    meta = until(lambda: json.loads(meta_path.read_text()) if meta_path.exists() else None,
                 20, .05, "fixture host metadata")
    port, pid = meta["port"], meta["hostPid"]
    until(lambda: json.loads(meta_path.read_text()).get("generation") == 1,
          20, .05, "initial restore")
    return {
        "fixture": fixture, "process": process, "log": log, "port": port, "pid": pid,
        "meta_path": meta_path, "state_path": fixture / "build/state.json",
        "scene_path": scene_path, "output": output,
        "workspace": fixture / "build/workspace",
        "knowledge": fixture / "build/knowledge.json",
    }


def close_fixture(ctx):
    port = ctx.get("port")
    if port:
        try:
            request(port, "close")
        except OSError:
            pass
    process = ctx["process"]
    try:
        process.wait(timeout=10)
    except subprocess.TimeoutExpired:
        process.terminate()
        process.wait(timeout=5)
    ctx["log"].close()
    fixture = ctx["fixture"]
    if fixture.parent != (AURORA / "apps").resolve() or not fixture.name.startswith(
        (".companion-check-", ".companion-error-")
    ):
        raise RuntimeError("refusing cleanup outside the owned fixture")
    shutil.rmtree(fixture, ignore_errors=True)


def read_state(ctx):
    return json.loads(ctx["state_path"].read_text(encoding="utf-8"))


def wait_turn(ctx, turns, timeout=25):
    def ready():
        data = read_state(ctx)
        messages = data.get("messages", [])
        if (data.get("turns") == turns and messages
                and messages[-1].get("role") == "assistant"
                and str(data.get("statusText", "")).startswith("Ready")):
            return data
        if data.get("error"):
            raise AssertionError(f"companion error during verification: {data['error']}")
        return None
    return until(ready, timeout, .06, f"completed turn {turns}")


def set_composer(port, ctx, text):
    request(port, "setText", node="composer", text=text, notify=True)
    until(lambda: read_state(ctx).get("draft") == text, 5, .05, "composer draft sync")


def send_message(port, ctx, text, via_enter=False):
    set_composer(port, ctx, text)
    if via_enter:
        request(port, "setSelection", node="composer", start=len(text), end=len(text))
        press_key(port, "enter")
    else:
        click_node(port, "send-button")


def changed_pixels(empty_img, final_img, rect, logical, step=3):
    sx, sy = final_img.width / logical["width"], final_img.height / logical["height"]
    x0 = max(0, round((rect["x"] + 8) * sx))
    y0 = max(0, round((rect["y"] + 8) * sy))
    x1 = min(final_img.width, round((rect["x"] + rect["width"] - 8) * sx))
    y1 = min(final_img.height, round((rect["y"] + rect["height"] - 8) * sy))
    changed = 0
    colors = set()
    for x in range(x0, x1, step):
        for y in range(y0, y1, step):
            a = empty_img.getpixel((x, y))
            b = final_img.getpixel((x, y))
            colors.add(b)
            if a != b:
                changed += 1
    return changed, len(colors)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", type=Path)
    args = parser.parse_args()
    app = load_app_module()
    unit_checks(app)
    refuse_if_live_host_running(PROJECT / "build", "verification fixture")
    exe = args.host or build_host()
    output = PROJECT / "build"
    output.mkdir(exist_ok=True)
    stub = Stub()
    stub_settings = output / "companion-stub-settings.json"
    stub_settings.write_text(json.dumps({
        "baseUrl": f"http://127.0.0.1:{stub.port}/v1",
        "apiKey": "test-key",
        "model": "deepseek/deepseek-v4.1-flash",
    }), encoding="utf-8")
    ctx = None
    error_ctx = None
    try:
        ctx = launch_fixture(exe, output, {"AURORA_COMPANION_SETTINGS": str(stub_settings)})
        port, pid = ctx["port"], ctx["pid"]
        meta_path, state_path = ctx["meta_path"], ctx["state_path"]
        assert request(port, "status")["renderer"] == "Vulkan"
        request(port, "restoreWindow")

        for width, height in ((1000, 660), (1240, 820), (1920, 1040)):
            issues = request(port, "layoutAudit", width=width, height=height)["issues"]
            assert not issues, (width, height, issues)

        # Empty state.
        assert get_text(port, "transcript") == "" and get_text(port, "composer") == ""
        assert get_text(port, "memory-view") == "" and get_text(port, "activity-view") == ""
        assert tree_text(port, "memory-count") == "0 memories"
        assert tree_text(port, "activity-count") == "0 actions"
        assert tree_text(port, "turn-count") == "Turn 0"
        assert tree_text(port, "status").startswith("Say hello")
        assert "0 files" in tree_text(port, "workspace-label")
        request(port, "screenshot", path=str(output / "companion-empty.ppm"))

        click_node(port, "send-button")
        until(lambda: "Type a message first" in tree_text(port, "status"), 5, .05, "empty send status")
        assert get_text(port, "composer") == "" and get_text(port, "transcript") == ""

        # Tooltip overlay on a real control.
        x, y = node_center(port, "send-button")
        request(port, "uiMove", x=round(x), y=round(y))
        tip = wait_tooltip(port, "send-button")
        assert "Send your message to the companion" in tip.get("text", ""), tip
        request(port, "uiMove", x=round(node_center(port, "composer")[0]),
                y=round(node_center(port, "composer")[1]))
        until(lambda: request(port, "tooltipState")["tooltip"].get("visible") is False,
              4, .05, "tooltip dismissal")

        # Turn 1: Enter submits; streaming prose; remember + calculate tools.
        stub.push(
            stub_tool("remember", {"fact": "The user loves oolong tea."}),
            stub_tool("calculate", {"expression": "6*7"}),
            stub_text(["Got it — I'll remember ", "you love ", "oolong tea. ", "And 6 × 7 = 42."], gap=0.35),
        )
        user1 = "Remember that I love oolong tea and calculate 6*7."
        send_message(port, ctx, user1, via_enter=True)
        until(lambda: ("You:\n" + user1) in get_text(port, "transcript"), 5, .05, "user message in transcript")
        partials: list[str] = []
        statuses: list[str] = []
        deadline = time.monotonic() + 25
        while time.monotonic() < deadline:
            data = read_state(ctx)
            if (data.get("turns") == 1 and data.get("messages")
                    and data["messages"][-1].get("role") == "assistant"):
                break
            text_now = get_text(port, "transcript")
            status_now = tree_text(port, "status")
            if not partials or partials[-1] != text_now:
                partials.append(text_now)
            if not statuses or statuses[-1] != status_now:
                statuses.append(status_now)
            time.sleep(.04)
        state = wait_turn(ctx, 1)
        reply1 = "Got it — I'll remember you love oolong tea. And 6 × 7 = 42."
        assert state["messages"][-1]["content"] == reply1, state["messages"][-1]
        assert state["memory"] == ["The user loves oolong tea."], state["memory"]
        assert len(state["activity"]) == 2 and "remember" in state["activity"][0] \
            and "calculate" in state["activity"][1], state["activity"]
        assert any("Got it" in p and "6 × 7 = 42" not in p for p in partials), \
            "no incremental streaming snapshot captured"
        assert any(s == "Streaming…" for s in statuses), (statuses, statuses[-6:])
        transcript = get_text(port, "transcript")
        assert transcript.startswith("Companion:\nGot it — I'll remember"), transcript[:120]
        assert '"tool"' not in transcript
        assert tree_text(port, "memory-count") == "1 memory"
        assert "oolong tea" in get_text(port, "memory-view")
        assert tree_text(port, "activity-count") == "2 actions"
        assert tree_text(port, "turn-count") == "Turn 1"
        assert "ms" in tree_text(port, "meta"), tree_text(port, "meta")
        assert ctx["knowledge"].exists()
        knowledge = json.loads(ctx["knowledge"].read_text(encoding="utf-8"))
        assert knowledge.get("memories") == ["The user loves oolong tea."], knowledge
        reqs = stub.snapshot()
        assert len(reqs) == 3, len(reqs)
        assert reqs[0]["auth"] == "Bearer test-key" and reqs[0]["model"] == "deepseek/deepseek-v4.1-flash"
        assert reqs[0]["stream"] is True and reqs[0]["session"] is None
        assert "(nothing learned yet)" in reqs[0]["messages"][0]["content"]
        assert "The user loves oolong tea." in reqs[1]["messages"][0]["content"]
        assert "TOOL RESULT (remember)" in reqs[1]["messages"][-1]["content"]
        assert "Result: 42" in reqs[2]["messages"][-1]["content"]

        # Turn 2: memory + history are in context (growth).
        stub.push(stub_text(["You told me you love ", "oolong tea."], gap=0.12))
        send_message(port, ctx, "What do you remember about me?")
        state = wait_turn(ctx, 2)
        assert state["messages"][-1]["content"] == "You told me you love oolong tea."
        reqs = stub.snapshot()
        assert len(reqs) == 4, len(reqs)
        req = reqs[3]
        assert "The user loves oolong tea." in req["messages"][0]["content"]
        contents = [(m.get("role"), m.get("content")) for m in req["messages"][1:]]
        assert ("user", user1) in contents, contents
        assert ("assistant", reply1) in contents, contents
        assert contents[-1] == ("user", "What do you remember about me?"), contents[-1]
        assert tree_text(port, "memory-count") == "1 memory"
        assert tree_text(port, "turn-count") == "Turn 2"

        # Turn 3: workspace tool execution and real-time workspace context.
        stub.push(
            stub_tool("write_file", {"path": "notes/plan.md", "content": "Step 1: brew tea\nStep 2: enjoy\n"}),
            stub_tool("read_file", {"path": "notes/plan.md"}),
            stub_tool("list_files", {}),
            stub_text(["Saved ", "notes/plan.md", " and read it back."], gap=0.12),
        )
        send_message(port, ctx, "Please write a plan file, read it back, and list the workspace.")
        state = wait_turn(ctx, 3)
        assert state["messages"][-1]["content"] == "Saved notes/plan.md and read it back."
        plan_file = ctx["workspace"] / "notes" / "plan.md"
        assert plan_file.is_file()
        assert plan_file.read_text(encoding="utf-8") == "Step 1: brew tea\nStep 2: enjoy\n"
        assert len(state["activity"]) == 5, state["activity"]
        joined = "\n".join(state["activity"])
        assert "write_file" in joined and "read_file" in joined and "list_files" in joined, joined
        assert "1 file" in tree_text(port, "workspace-label")
        assert "notes/plan.md" in tree_text(port, "workspace-label")
        reqs = stub.snapshot()
        assert len(reqs) == 8, len(reqs)
        assert "notes/plan.md" in reqs[5]["messages"][0]["content"]
        assert "Step 1: brew tea" in reqs[6]["messages"][-1]["content"]
        assert "notes/plan.md" in reqs[7]["messages"][-1]["content"] and "bytes" in reqs[7]["messages"][-1]["content"]
        assert tree_text(port, "memory-count") == "1 memory"

        # Turn 4: recall searches long-term memory.
        stub.push(
            stub_tool("recall", {"query": "tea"}),
            stub_text(["You told me you love oolong tea."], gap=0.08),
        )
        send_message(port, ctx, "What did I say about tea?")
        state = wait_turn(ctx, 4)
        assert state["messages"][-1]["content"] == "You told me you love oolong tea."
        assert len(state["activity"]) == 6, state["activity"]
        assert "recall" in state["activity"][-1]
        reqs = stub.snapshot()
        assert len(reqs) == 10, len(reqs)
        assert "Long-term memory: The user loves oolong tea." in reqs[9]["messages"][-1]["content"]

        # Stop an in-flight streamed reply; late chunks must not appear.
        stub.push(stub_hold("Partial answer that is still going ", ["and more text."], hold=2.5))
        send_message(port, ctx, "Tell me a long story.")
        until(lambda: "Partial answer" in get_text(port, "transcript"), 6, .05, "streamed partial")
        click_node(port, "stop-button")
        until(lambda: read_state(ctx).get("turns") == 5
              and str(read_state(ctx).get("statusText", "")).startswith("Stopped"),
              6, .05, "stopped state")
        stopped = read_state(ctx)
        assert stopped["messages"][-1]["content"].endswith("[stopped]"), stopped["messages"][-1]
        assert "[stopped]" in get_text(port, "transcript")
        time.sleep(0.45)
        assert "and more text." not in get_text(port, "transcript")

        # Draft persistence across a live scene edit.
        draft = "draft that survives"
        set_composer(port, ctx, draft)
        scene = json.loads(ctx["scene_path"].read_text(encoding="utf-8"))
        find_node(scene["root"], "heading")["text"] = "Updated companion workspace"
        ctx["scene_path"].write_text(json.dumps(scene), encoding="utf-8")
        until(lambda: tree_text(port, "heading") == "Updated companion workspace", 8, .05, "scene reload")
        assert get_text(port, "composer") == draft
        assert "[stopped]" in get_text(port, "transcript")
        assert tree_text(port, "memory-count") == "1 memory"
        assert tree_text(port, "activity-count") == "6 actions"
        assert "1 file" in tree_text(port, "workspace-label")

        # App controller reloads: syntax error, restore failure, handler failure, recovery.
        original = (PROJECT / "app.py").read_text(encoding="utf-8")
        app_path = ctx["fixture"] / "app.py"
        changed = original + (
            "\n_original_restore = restore\n"
            "def restore(host, state):\n"
            "    _original_restore(host, state)\n"
            "    host.request('setText', node='status', text='Reloaded ' + str(state.get('turns', 0)))\n"
        )
        app_path.write_text(changed, encoding="utf-8")
        until(lambda: json.loads(meta_path.read_text()).get("generation") == 2, 10, .05, "controller generation 2")
        until(lambda: tree_text(port, "status") == "Reloaded 5", 5, .05, "reloaded projection")
        assert get_text(port, "composer") == draft
        assert tree_text(port, "memory-count") == "1 memory"
        assert ctx["knowledge"].exists()
        app_path.write_text(changed + "\ndef broken(:\n", encoding="utf-8")
        until(lambda: json.loads(meta_path.read_text()).get("reloadError"), 8, .05, "syntax reload error")
        assert json.loads(meta_path.read_text())["generation"] == 2
        assert tree_text(port, "memory-count") == "1 memory"
        app_path.write_text(changed + (
            "\ndef restore(host, state):\n"
            "    state['memory'] = ['corrupted']\n"
            "    host.request('setText', node='memory-count', text='partial change')\n"
            "    raise RuntimeError('restore failed')\n"
        ), encoding="utf-8")
        until(lambda: json.loads(meta_path.read_text()).get("reloadError") == "restore failed", 8, .05, "restore failure")
        assert tree_text(port, "memory-count") == "1 memory"
        assert read_state(ctx)["memory"] == ["The user loves oolong tea."]
        app_path.write_text(original + (
            "\ndef handle(host, state, event):\n"
            "    state['memory'] = ['corrupted']\n"
            "    raise RuntimeError('handler failed')\n"
        ), encoding="utf-8")
        until(lambda: json.loads(meta_path.read_text()).get("generation") == 3, 10, .05, "controller generation 3")
        until(lambda: json.loads(meta_path.read_text()).get("controllerError") == "handler failed",
              8, .05, "handler failure")
        assert read_state(ctx)["memory"] == ["The user loves oolong tea."]
        assert tree_text(port, "memory-count") == "1 memory"
        assert get_text(port, "composer") == draft
        app_path.write_text(original, encoding="utf-8")
        until(lambda: json.loads(meta_path.read_text()).get("generation") == 4, 10, .05, "controller generation 4")
        until(lambda: json.loads(meta_path.read_text()).get("controllerError") == "", 8, .05, "controller recovery")
        assert json.loads(meta_path.read_text())["hostPid"] == pid
        assert get_text(port, "composer") == draft
        assert tree_text(port, "memory-count") == "1 memory"
        assert "1 file" in tree_text(port, "workspace-label")

        # New chat keeps learned memory/activity/workspace but clears the thread.
        click_node(port, "new-chat")
        until(lambda: read_state(ctx).get("messages") == [] and read_state(ctx).get("turns") == 0
              and str(read_state(ctx).get("statusText", "")).startswith("Fresh conversation"),
              6, .05, "new chat state")
        assert get_text(port, "transcript") == ""
        assert get_text(port, "composer") == ""
        assert tree_text(port, "turn-count") == "Turn 0"
        assert tree_text(port, "memory-count") == "1 memory"
        assert "oolong tea" in get_text(port, "memory-view")
        assert tree_text(port, "activity-count") == "6 actions"
        assert "1 file" in tree_text(port, "workspace-label")

        # Final turn: learning grows memory inside the turn, then feeds back into context.
        before_final = len(stub.snapshot())
        stub.push(
            stub_tool("remember", {"fact": "The user is learning to play the piano."}),
            stub_text(["Noted — piano practice! ", "And your favourite drink is oolong tea."], gap=0.12),
        )
        user_final = "Remember that I am learning to play the piano. What's my favourite drink?"
        send_message(port, ctx, user_final)
        state = wait_turn(ctx, 1)
        assert state["messages"][-1]["content"] == "Noted — piano practice! And your favourite drink is oolong tea."
        assert len(state["memory"]) == 2 and "piano" in state["memory"][1], state["memory"]
        assert tree_text(port, "memory-count") == "2 memories"
        memory_view = get_text(port, "memory-view")
        assert "oolong tea" in memory_view and "piano" in memory_view, memory_view
        assert tree_text(port, "activity-count") == "7 actions"
        assert get_text(port, "transcript").startswith("Companion:\nNoted — piano practice!")
        knowledge = json.loads(ctx["knowledge"].read_text(encoding="utf-8"))
        assert len(knowledge.get("memories", [])) == 2, knowledge
        reqs = stub.snapshot()
        assert len(reqs) == before_final + 2, (len(reqs), before_final)
        first = reqs[before_final]
        assert "oolong tea" in first["messages"][0]["content"]
        assert "piano" not in first["messages"][0]["content"]
        assert len([m for m in first["messages"][1:] if m.get("role") == "user"]) == 1
        second = reqs[before_final + 1]
        assert "oolong tea" in second["messages"][0]["content"]
        assert "The user is learning to play the piano." in second["messages"][0]["content"]
        assert "TOOL RESULT (remember)" in second["messages"][-1]["content"]
        assert "ms" in tree_text(port, "meta")

        # Pixel evidence and contrast at final state.
        from PIL import Image
        request(port, "uiMove", x=round(node_center(port, "composer")[0]),
                y=round(node_center(port, "composer")[1]))
        until(lambda: request(port, "tooltipState")["tooltip"].get("visible") is False,
              4, .05, "final tooltip dismissal")
        screenshot = output / "companion-check.ppm"
        request(port, "screenshot", path=str(screenshot))
        image = Image.open(screenshot).convert("RGB")
        empty_img = Image.open(output / "companion-empty.ppm").convert("RGB")
        logical = request(port, "status")["window"]
        for node_name in ("transcript", "memory-view", "activity-view"):
            rect = request(port, "getBounds", node=node_name)["rect"]
            changed, colors = changed_pixels(empty_img, image, rect, logical)
            assert changed > 20, (node_name, changed)
            assert colors > 6, (node_name, colors)
        sx, sy = image.width / logical["width"], image.height / logical["height"]
        for node_name in ("composer", "transcript", "send-button", "stop-button", "new-chat",
                          "memory-view", "activity-view"):
            rect = request(port, "getBounds", node=node_name)["rect"]
            x = round((rect["x"] + rect["width"] / 2) * sx)
            fill = image.getpixel((x, min(image.height - 1, round((rect["y"] + 8) * sy))))
            best = 1.0
            best_border = None
            top = max(0, int(rect["y"] * sy) - 2)
            bottom = min(image.height - 1, round((rect["y"] + 4) * sy) + 2)
            for probe_y in range(top, bottom + 1):
                for probe_x in (x - 1, x, x + 1):
                    if 0 <= probe_x < image.width:
                        candidate = image.getpixel((probe_x, probe_y))
                        value = contrast(candidate, fill)
                        if value > best:
                            best, best_border = value, candidate
            assert best >= 3, (node_name, best_border, fill, best)
        image.save(output / "companion-check.png")
        screenshot.unlink()
        for width, height, name in ((1000, 660, "companion-min.ppm"), (1920, 1040, "companion-large.ppm")):
            path = output / name
            request(port, "screenshot", path=str(path), width=width, height=height)
            shot = Image.open(path).convert("RGB")
            assert abs((shot.width / shot.height) - (width / height)) < 0.02, (shot.size, width, height)
            assert len(shot.resize((64, 48)).getcolors(64 * 48)) > 8
            shot.save(path.with_suffix(".png"))
            path.unlink()
        (output / "companion-empty.ppm").unlink(missing_ok=True)
        close_fixture(ctx)
        ctx = None

        # Provider error path against an unreachable endpoint.
        bad_settings = output / "companion-unreachable-settings.json"
        bad_settings.write_text(json.dumps({
            "baseUrl": "http://127.0.0.1:1/v1",
            "apiKey": "test-key",
            "model": "deepseek/deepseek-v4.1-flash",
        }), encoding="utf-8")
        error_ctx = launch_fixture(exe, output, {"AURORA_COMPANION_SETTINGS": str(bad_settings)}, "companion-error")
        error_port = error_ctx["port"]
        assert request(error_port, "status")["renderer"] == "Vulkan"
        request(error_port, "restoreWindow")
        send_message(error_port, error_ctx, "Hello companion")
        until(lambda: read_state(error_ctx).get("error"), 15, .08, "unreachable provider error")
        error_state = read_state(error_ctx)
        assert "Can't reach DeepSeek" in error_state["error"], error_state["error"]
        until(lambda: "Can't reach DeepSeek" in tree_text(error_port, "status"), 5, .05, "error status")
        assert tree_text(error_port, "meta") == "DeepSeek unavailable"
        assert "You:\nHello companion" in get_text(error_port, "transcript")
        assert get_text(error_port, "composer") == ""
        set_composer(error_port, error_ctx, "Retry message")
        assert get_text(error_port, "composer") == "Retry message"
        close_fixture(error_ctx)
        error_ctx = None
        bad_settings.unlink(missing_ok=True)
    finally:
        if error_ctx is not None:
            close_fixture(error_ctx)
        if ctx is not None:
            close_fixture(ctx)
        stub.stop()
        stub_settings.unlink(missing_ok=True)
    print(
        "PASS Aurora Companion: Vulkan host, layout audit min/default/large, empty state, tooltip overlay, "
        "real-time streaming prose, remember/calculate/write_file/read_file/list_files/recall tools executed, "
        "memory + workspace + history context growth, Stop + New chat, persistence across scene/app reload "
        "and broken-edit recovery, provider error path, pixel contrast/content evidence, clean exit; one host PID"
    )
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except LiveWorkflowViolation as error:
        print(f"verify refused: {error}", file=sys.stderr)
        raise SystemExit(2)
