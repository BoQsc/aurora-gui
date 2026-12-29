#!/usr/bin/env python3
"""Exercise the compact workspace in a real disposable host and loopback provider."""
from __future__ import annotations

import base64
import json
import os
import queue
import shutil
import socket
import subprocess
import tempfile
import threading
import time
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from run_practical_agent_test import (APP, HOST, exchange, free_port, ppm_to_png,
                                      tool_call_frame, wait_for_port)

PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8A"
    "AQUBAScY42YAAAAASUVORK5CYII=")
MODEL = "local/deepseek-v4.1-flash"
MODULES = ("conversation", "commands", "settings", "sessions")


def wait(check, description, timeout=8):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if result := check():
            return result
        time.sleep(.025)
    raise AssertionError(f"Timed out waiting for {description}")


def answer(text, *, finish="stop", usage=True):
    frame = {"choices": [{"delta": {"content": text}, "finish_reason": finish}]}
    if usage:
        frame["usage"] = {"prompt_tokens": 987, "completion_tokens": 13, "total_tokens": 1000}
    return frame


def call(name, **args):
    frame = tool_call_frame(name, args, "call_" + name)
    frame["choices"][0]["finish_reason"] = "tool_calls"
    return frame


def text(message):
    content = message["content"]
    return content if isinstance(content, str) else content[0]["text"]


class Provider(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        assert self.path == "/v1/models"
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        catalog = [{"id": MODEL, "context_length": 10000}]
        catalog += [{"id": f"model-{i}"} for i in range(32)]
        self.wfile.write(json.dumps({"data": catalog}).encode())

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.requests.append((request, self.headers, self.path))
        try:
            frames = self.server.replies.get_nowait()
        except queue.Empty:
            self.server.unexpected.append(request)
            self.send_error(500, "Unexpected request")
            return
        if isinstance(frames[0], int):
            self.send_response(frames[0])
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(json.dumps({"error": {"message": frames[1]}}).encode())
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        try:
            for frame in frames:
                if frame is None:
                    return  # Simulate an interrupted stream without a finish marker.
                if isinstance(frame, bytes):
                    self.wfile.write(frame)
                    return
                if isinstance(frame, threading.Event):
                    frame.wait(25)
                    continue
                payload = json.dumps(frame, ensure_ascii=False)
                self.wfile.write(f"data: {payload}\n\n".encode())
                self.wfile.flush()
            self.wfile.write(b"data: [DONE]\n\n")
        except ConnectionError:
            pass  # Stop and switch tests deliberately interrupt a response.


class Fixture(ThreadingHTTPServer):
    def __init__(self):
        super().__init__(("127.0.0.1", 0), Provider)
        self.requests = []
        self.replies = queue.Queue()
        self.unexpected = []
        threading.Thread(target=self.serve_forever, daemon=True).start()

    def __exit__(self, *args):
        self.shutdown()
        return super().__exit__(*args)

    def reply(self, *frames):
        self.replies.put(frames)

    def hold(self):
        gate = threading.Event()
        self.reply(answer("Working on the next change…", finish=None, usage=False),
                   gate, answer(" Done."))
        return gate

    def last(self, index=-1):
        request, headers, path = self.requests[index]
        assert path == "/v1/chat/completions"
        assert not headers.get("Authorization"), "keyless loopback sent credentials"
        assert request["stream"] and request["stream_options"]["include_usage"]
        return request


class Lite:
    def __init__(self, state, port):
        self.state = state
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=12)
        self.buffer = b""
        self.ids = [0]

    def ask(self, command, **fields):
        result, self.buffer = exchange(self.sock, self.buffer, self.ids, command, **fields)
        assert result.get("ok"), (command, result)
        return result

    def trigger(self, action, node="composer-more"):
        self.ask("trigger", action=action, node=node)

    def press(self, key, ctrl=False):
        for kind in ("down", "up"):
            self.ask("key", key=key, kind=kind, modifiers=2 if ctrl else 0)

    def set(self, value, node="lite-input"):
        self.ask("setText", node=node, text=value)

    def get(self, node="lite-input"):
        if node not in ("lite-input", "goal-input", "lite-search", "model-filter", "approval-text"):
            return next(row.get("text", "") for row in self.ask("tree")["nodes"] if row["id"] == node)
        return self.ask("getText", node=node)["text"]

    def until(self, value, node="app-status", timeout=10):
        last = None

        def ready():
            nonlocal last
            last = self.get(node)
            return last == value

        try:
            wait(ready, value, timeout)
        except AssertionError:
            raise AssertionError((node, value, last, self.get("app-status"))) from None

    def send(self, value):
        self.set(value)
        self.trigger("send", "lite-input")

    def read(self):
        return json.loads((self.state / "sessions.json").read_text(encoding="utf-8"))

    def chat(self, chat_id=None):
        data = self.read()
        return next(s for s in data["sessions"] if s["id"] == (chat_id or data["activeId"]))

    def message(self):
        return self.chat()["messages"][-1]

    def complete(self):
        self.until("Complete")
        assert self.message()["status"] == "done", self.message()

    def bounds(self, node):
        return self.ask("getBounds", node=node)["rect"]

    def click(self, node):
        rect = self.bounds(node)
        self.ask("uiClick", x=rect["x"] + rect["width"] // 2, y=rect["y"] + rect["height"] // 2)

    def audit(self, name, extra=False, workspace=True):
        # Check actual nested bounds too. An outer audit can miss a child
        # pushed past the right or bottom edge of a toolbar.
        issues = self.ask("layoutAudit", width=980, height=680)["issues"]
        assert not issues, (name, issues[:8])

        def inside(parent, *children):
            p = self.bounds(parent)
            for child in children:
                b = self.bounds(child)
                for pos, size in (("x", "width"), ("y", "height")):
                    assert b[size] > 0 and b[pos] >= p[pos] and \
                        b[pos] + b[size] <= p[pos] + p[size] + 1, (name, parent, p, child, b)

        inside("composer-area", "composer")
        inside("composer", "lite-input", "session-bar", "attach-file")
        inside("session-bar", "model-menu", "thinking-toggle", "tools-toggle",
               "plan-toggle", "context-meter", "composer-more", "lite-send")
        inside("chat-toolbar", "checkpoint-menu", "profile-menu", "commands-button",
               "settings-button", "connection-details")
        inside("status-bar", "session-title", "app-status")
        if extra:
            inside("composer", "composer-context")
        if name in ("plan steps", "review", "command"):
            inside("approval-row", "approval-text", "review-actions")
        if workspace:
            inside("body", "projects-panel", "sidebar", "chat-panel")
            inside("sidebar", "workspace-menu", "new-session", "session-list", "project-archive")
        assert self.bounds("composer-area")["height"] <= (149 if extra else 116)
        assert self.bounds("conversation-widget")["height"] >= 120, name

    def shot(self, name):
        time.sleep(.17)  # Allow the DLL store reader to take the current revision.
        path = self.state / "screen.ppm"
        self.ask("screenshot", path=str(path))
        ppm_to_png(path, APP / "build" / f"compact-{name}.png")


@contextmanager
def host(exe, state, plugin=None, *, simulated_home=None):
    port = free_port()
    scene = os.getenv("AURORA_LITE_TEST_SCENE")
    scene_args = ["--scene", scene] if scene else []
    controller = ["--plugin", str(plugin)] if plugin else ["--no-plugin", "--embedded-controller"]
    environment = dict(os.environ, AURORA_WEBSEARCH="on")
    state_args = ["--state-dir", str(state)]
    if simulated_home is not None:
        assert state == simulated_home / "AuroraOpenCodeLiteV2"
        assert simulated_home.resolve().is_relative_to(Path(tempfile.gettempdir()).resolve())
        for key in list(environment):
            if any(name in key.upper() for name in ("API_KEY", "AURORA_", "OPENCODE", "COMMANDCODE_")):
                del environment[key]
        environment.update({k: str(simulated_home) for k in ("APPDATA", "LOCALAPPDATA", "USERPROFILE", "HOME")})
        environment["AURORA_LITE_PRO_DIR"] = str(simulated_home / "Aurora OpenCode")
    else:
        environment.pop("AURORA_LITE_PRO_DIR", None)
    process = subprocess.Popen([str(exe), *controller,
                                *scene_args,
                                *state_args, "--instance-group", state.parent.name,
                                "--no-single-instance", "--start-minimized", "--no-activate",
                                "--allow-termination", "--control-port", str(port)],
                               cwd=exe.parent, env=environment,
                               stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    app = None
    try:
        wait_for_port(port)
        app = Lite(state, port)
        # A minimized HWND has no usable keyboard or mouse layout. Use the
        # isolated, non-activating window offscreen for real input dispatch.
        app.ask("restoreWindow")
        wait(lambda: app.ask("status")["window"]["width"] >= 980, "normal window size")
        window = app.ask("status")["window"]
        app.ask("moveWindow", dx=-window["x"] - window["outerWidth"] - 40, dy=0)
        wait(lambda: app.ask("moduleState", node="conversation-widget").get("generation"),
             "conversation module")
        wait(lambda: not app.ask("status").get("rendererPending"), "renderer startup")
        status = app.ask("status")
        assert status["renderer"] == "Vulkan" and not status.get("rendererFallbackReason"), status
        yield app
    finally:
        if app:
            try:
                app.ask("close")
            except (OSError, RuntimeError):
                pass
            app.sock.close()
        try:
            process.wait(6)
        except subprocess.TimeoutExpired:
            process.terminate()
            process.wait(5)
            raise AssertionError("disposable host did not close")
        output = process.stderr.read()
        if process.returncode or (plugin and b"plugin fallback" in output):
            raise AssertionError(output[-2000:])


def exercise(app, server, folder, other):
    initial = app.chat()["id"]
    source = folder / "main.txt"
    note = folder / "requirements.txt"
    note.write_text("Use a friendly greeting.", encoding="utf-8")
    app.trigger("toggle-plan", "plan-toggle")
    app.press("o", True)
    picker = app.ask("fileDialogState")
    assert picker["open"] and picker["title"] == "Attach text or image"
    assert picker["directory"] == str(folder) and note.name in picker["entries"]
    app.ask("fileDialogSetText", field="name", text=note.name)
    app.ask("fileDialogAccept")
    assert not app.ask("fileDialogState")["open"]
    app.trigger("attach-path:" + str(folder / "status.png"), "attach-file")
    app.trigger("attach-path:" + str(note), "attach-file")
    assert len(app.chat()["attachments"]) == 2
    app.audit("attachments", extra=True)
    note.write_text("Changed while composing", encoding="utf-8")
    steps = [{"step": "Read the greeting", "status": "completed"},
             {"step": "Make the greeting friendlier", "status": "in_progress"},
             {"step": "Verify the result", "status": "pending"}]
    plan_call = call("update_plan", plan=steps)
    plan_call["usage"] = {"prompt_tokens": 400, "completion_tokens": 20, "total_tokens": 420}
    server.reply(plan_call)
    server.reply(answer("I’ll edit **main.txt**, preserve its line endings, and check the greeting."))
    app.send("Plan the greeting update")
    app.complete()
    assert app.chat()["plan"] == steps and app.chat()["planReview"]
    assert app.get("plan-summary") == "1/3 steps"
    assert app.get("context-meter") == "10%", app.get("context-meter")
    assert app.message()["totalTokens"] == 1420 and app.message()["contextTokens"] == 1000
    app.trigger("profile-usage", "profile-menu")
    wait(lambda: "This month by provider" in app.get("approval-text"), "usage summary")
    report = app.get("approval-text")
    assert "This chat    1,420 tokens    1,387 in    33 out" in report and "Local    1,420" in report
    app.shot("profile")
    app.click("review-close")
    assert app.chat()["messages"][0]["attachments"][1]["name"] == "status.png"
    assert "base64" not in json.dumps(app.chat())
    first = server.last(-2)
    assert first["reasoning_effort"] == "high" and first["model"] == MODEL
    assert "Keep CRLF line endings" in text(first["messages"][0])
    assert not ({"run_command", "verify", "write_file", "edit_file", "apply_patch"} &
                {t["function"]["name"] for t in first["tools"]})
    request = first["messages"][-1]
    assert "Use a friendly greeting." in text(request) and "Changed while" not in text(request)
    image = request["content"][1]["image_url"]["url"]
    assert image.startswith("data:image/png;base64,") and base64.b64decode(image.split(",")[1]) == PNG
    assert server.last()["messages"][-1]["role"] == "tool"
    assert "Verify the result" in text(server.last()["messages"][-1])
    app.audit("plan")
    app.click("plan-summary")
    app.until("1/3 steps", "plan-summary")
    assert "Make the greeting friendlier" in app.get("approval-text")
    app.audit("plan steps")
    app.shot("plan")
    app.click("review-close")

    patch = ("*** Begin Patch\n*** Update File: main.txt\n@@\n-hello\n+Hello there,\n world\n"
             "*** Add File: result.txt\n+Checked\n*** End Patch")
    server.reply(call("apply_patch", patch=patch))
    server.reply(call("verify", command="findstr /c:\"Hello there\" main.txt"))
    server.reply(call("update_plan", plan=[dict(s, status="completed") for s in steps]))
    server.reply(answer("Updated **main.txt** and created **result.txt**. The greeting check passed."))
    app.set("Unsent idea for the next turn")
    app.trigger("checkpoint-save", "checkpoint-menu")
    app.until("Checkpoint saved · tracks Lite edits in this project")
    app.click("approve-plan")
    app.until("Approval required")
    assert "Proceed with the proposed plan" in text(server.last()["messages"][-1])
    assert "Earlier image:" in json.dumps(server.last()) and "base64," not in json.dumps(server.last())
    assert app.get() == "Unsent idea for the next turn"
    assert app.get("plan-toggle") == "Plan: Off"
    preview = app.get("approval-text")
    assert app.ask("getEditorState", node="approval-text")["cursor"] == 0
    assert "main.txt" in preview and "+Hello there," in preview and "result.txt" in preview, preview
    assert not (folder / "result.txt").exists()
    app.audit("review", extra=True)
    app.shot("review")
    app.click("approve-write")
    wait(lambda: "findstr" in app.get("approval-text"), "command approval")
    app.audit("command", extra=True)
    assert source.read_bytes() == b"Hello there,\r\nworld\r\n", source.read_bytes()
    app.click("approve-write")
    app.complete()
    assert app.get() == "Unsent idea for the next turn"
    assert app.get("plan-summary") == "3/3 steps"
    assert [a["name"] for a in app.message()["activity"]] == ["apply_patch", "verify", "update_plan"]
    verified = app.message()["activity"][1]
    assert "Verification passed" in verified["result"] and "Hello there" in verified["result"]
    app.audit("completed")
    app.shot("completed")
    # Find works on displayed message text without filtering the projects
    # or sending search phrases to the provider.
    before_find = len(server.requests)
    app.press("f", True)
    app.set("greeting", "find-input")
    app.until("1 / 3", "find-count")
    panel = app.bounds("find-bar")
    assert panel["height"] == 40 and panel["width"] == 430, panel
    assert panel["y"] + panel["height"] == app.bounds("conversation-widget")["y"]
    assert app.read()["highlight"][0] == app.chat()["messages"][0]["id"]
    app.press("enter")
    app.until("2 / 3", "find-count")
    app.click("find-next")
    app.until("3 / 3", "find-count")
    assert app.read()["highlight"][0] == app.message()["id"]
    app.click("find-next")
    app.until("1 / 3", "find-count")
    app.click("find-previous")
    app.until("3 / 3", "find-count")
    app.set("main.txt and created", "find-input")
    app.until("1 / 1", "find-count")
    app.shot("find")
    app.set("unmatched query", "find-input")
    app.until("No matches", "find-count")
    app.press("escape")
    assert "highlight" not in app.read() and not app.get("find-input")
    assert app.get() == "Unsent idea for the next turn" and not app.get("lite-search")
    assert len(server.requests) == before_find
    app.trigger("checkpoint-review:0", "checkpoint-menu")
    assert "Remove new file result.txt" in app.get("approval-text")
    assert app.get("undo-confirm") == "Restore files"
    app.click("review-close")
    app.trigger("review-undo")
    app.click("undo-confirm")
    app.until("Change undone")
    assert source.read_bytes() == b"hello\r\nworld\r\n" and not (folder / "result.txt").exists()
    app.trigger("checkpoint-review:0", "checkpoint-menu")
    app.until("No Lite file changes since this checkpoint.")
    app.trigger("checkpoint-clear", "checkpoint-menu")
    app.click("undo-confirm")
    app.until("Cleared file checkpoints")

    # Edits must still refer to the exact version the user reviewed.
    server.reply(call("edit_file", path="main.txt", old_text="hello", new_text="hi"))
    server.reply(answer("The file changed during review. I left it alone."))
    app.send("Try the shorter version")
    app.until("Approval required")
    source.write_text("A different version", encoding="utf-8")
    app.click("approve-write")
    app.complete()
    assert source.read_text(encoding="utf-8") == "A different version"
    assert app.message()["activity"][0]["failed"]
    server.reply(call("verify", command="exit /b 7"))
    server.reply(answer("The check failed."))
    app.send("Run the failing check")
    app.until("Approval required")
    app.click("approve-write")
    app.complete()
    check = app.message()["activity"][0]
    assert check["failed"] and "Verification failed" in check["result"] and "Exit code: 7" in check["result"], check
    saved = app.chat()["messages"]
    app.trigger("compact-context")
    assert app.chat()["messages"] == saved and app.chat()["compactFrom"] > 0
    server.reply(call("read_history", query="greeting update", role="user", max_results=1))
    server.reply(answer("The original task was a greeting update.", finish="length"))
    app.send("Recall the first request")
    app.until("Response limit reached")
    assert app.get("lite-send") == "Continue"
    assert app.message()["compacted"] and app.message()["status"] == "limited"
    assert "Plan the greeting update" in text(server.last()["messages"][-1])
    assert not any(m.get("tool_call_id") == "call_apply_patch" for m in server.last()["messages"])
    server.reply(answer("That covers the requested history."))
    app.click("lite-send")
    app.complete()
    assert text(server.last()["messages"][-1]).startswith("Continue from where")
    assert app.chat()["id"] == initial
    server.reply(call("run_command", command='echo Waiting on child\r\n'
                      'cmd /d /c "ping -n 4 127.0.0.1 > nul & echo late > delayed.txt"'))
    app.send("Run a cancellable foreground job")
    app.until("Approval required")
    assert "access outside" in app.get("approval-text")
    app.click("approve-write")
    app.until("Waiting on child", "composer-hint")
    app.click("lite-send")
    app.until("Stopped")
    wait(lambda: not list(app.state.glob("command-*.cmd")), "command tree teardown")
    exercise_queue(app, server, folder, other)


def exercise_queue(app, server, folder, other):
    initial = app.chat()["id"]
    gate = server.hold()
    server.reply(answer("Updated the tests."))
    server.reply(answer("Added a short example."))
    app.send("Summarize the changes")
    wait(lambda: app.message()["content"].startswith("Working"), "partial stream")
    current = (app.get("model-menu"), app.get("thinking-toggle"))
    for action in ("toggle-thinking", "effort:off", "model-select:some-other-model"):
        app.trigger(action, "commands-button")
        app.until("Wait for the reply before changing the model or Thinking")
    assert (app.get("model-menu"), app.get("thinking-toggle")) == current
    app.send("Add an example")
    app.send("Run the tests")
    app.send("Discard this request")
    ids = [row["id"] for row in app.chat()["queue"]]
    app.trigger("queue-remove:" + ids[2])
    app.trigger("queue-edit:" + ids[1])
    app.until("Run the tests", "lite-input")
    app.send("Run the tests first")
    app.set("An unsent note")
    app.audit("queue", extra=True)
    app.ask("uiMove", x=1, y=1)
    app.shot("queue")
    area = app.bounds("conversation-widget")
    for kind, dy in (("down", 18), ("move", 46), ("up", 46)):
        app.ask("pointer", kind=kind, x=area["x"] + 128, y=area["y"] + area["height"] - dy)
    wait(lambda: app.chat()["queue"][0]["text"] == "Run the tests first", "drag reorder")
    app.trigger("queue-edit:" + ids[0])
    assert len(app.chat()["queue"]) == 2 and app.get() == "An unsent note"
    gate.set()
    wait(lambda: app.message()["content"] == "Added a short example.", "ordered follow-ups")
    app.complete()
    assert [text(server.last(i)["messages"][-1]) for i in (-2, -1)] == [
        "Run the tests first", "Add an example"]
    assert app.get() == "An unsent note" and not app.chat().get("queue")

    gate = server.hold()
    app.send("Try another check")
    wait(lambda: app.message()["content"].startswith("Working"), "second partial stream")
    app.send("A paused follow-up")
    app.set("Personal draft")
    before = len(server.requests)
    app.press("escape")
    app.until("Stopped")
    gate.set()
    assert app.chat()["queue"][0]["text"] == "A paused follow-up"
    assert app.get() == "Personal draft" and app.get("queue") == "Resume (1)"
    server.reply(answer("Resumed when requested."))
    app.click("queue")
    app.complete()
    assert len(server.requests) == before + 1 and not app.chat().get("queue")
    assert app.get() == "Personal draft"
    assert text(server.last()["messages"][-1]) == "A paused follow-up"

    # Branch actions must never modify the original transcript or draft.
    original = app.chat()["messages"]
    app.trigger("edit-prompt:" + original[0]["id"])
    assert app.chat()["id"] != initial and not app.chat()["messages"]
    assert app.get() == "Plan the greeting update" and len(app.chat()["attachments"]) == 2
    app.trigger("session-select:" + initial, "session-list")
    app.until("Personal draft", "lite-input")
    server.reply(answer("Fresh answer in a branch."))
    app.trigger("regenerate:" + original[1]["id"])
    app.complete()
    assert len(app.chat()["messages"]) == 2 and app.chat()["id"] != initial
    assert len([m for m in server.last()["messages"] if m["role"] == "user"]) == 1
    assert app.chat(initial)["messages"] == original and app.chat(initial)["draft"] == "Personal draft"
    app.trigger("session-select:" + initial, "session-list")
    app.trigger("fork:" + original[1]["id"])
    assert app.chat()["messages"] == original[:2]
    app.trigger("session-select:" + initial, "session-list")
    app.trigger("workspace-switch:1", "workspace-menu")
    assert app.chat()["workspace"] == str(other)
    assert app.get() == "" and not app.chat().get("goal") and not app.chat()["messages"]
    assert app.get("write-toggle") == "Writes: Off" and app.get("commands-toggle") == "Commands: Off"
    server.reply(answer("No other project was included."))
    app.send("Check this project")
    app.complete()
    request = server.last()
    assert "greeting" not in json.dumps(request).lower()
    assert not ({"run_command", "verify", "write_file", "edit_file", "apply_patch"} &
                {t["function"]["name"] for t in request["tools"]})
    notes = app.chat()["id"]
    app.trigger("toggle-writes", "write-toggle")
    app.trigger("toggle-commands", "commands-toggle")
    assert app.get("write-toggle") == "Writes: On" and app.get("commands-toggle") == "Commands: On"
    app.trigger("session-select:" + initial, "session-list")
    assert app.chat()["workspace"] == str(folder) and app.get() == "Personal draft"
    assert app.get("write-toggle") == "Writes: Off" and app.get("commands-toggle") == "Commands: Off"
    saved = len(app.read()["sessions"])
    assert app.read()["projectOnly"], "each new project initially shows only its chats"
    assert app.get("session-count") == f"{saved - 1} project chats"
    app.trigger("clear-all-chats")
    app.trigger("clear-all-chats")
    assert len(app.read()["sessions"]) == saved
    app.click("lite-search")
    app.set("Check this project", "lite-search")
    app.until("No matches", "search-results")
    app.trigger("toggle-project-chats", "workspace-menu")
    app.until("1 match · Enter to open", "search-results")
    assert app.chat()["id"] == initial
    app.press("enter")
    wait(lambda: app.chat()["id"] == notes, "open a search result")
    app.press("escape")
    app.until("", "lite-search")
    settings_file = app.state / "settings.json"
    before = json.loads(settings_file.read_text(encoding="utf-8"))
    app.click("settings-button")
    panel = wait(lambda: app.ask("moduleState", node="settings-button").get("popupRect"),
                 "settings popup")
    def click(x, y):
        app.ask("uiClick", x=panel["x"] + x, y=panel["y"] + y)
    click(32, 371)  # Keep a pending Thinking change during folder selection.
    click(390, 255)
    assert app.ask("fileDialogState")["open"]
    app.ask("fileDialogSetText", field="path", text=str(folder))
    app.ask("fileDialogSubmit")
    app.ask("fileDialogAccept")
    assert not app.ask("fileDialogState")["open"]
    assert app.ask("moduleState", node="settings-button")["popupRect"] == panel
    assert json.loads(settings_file.read_text(encoding="utf-8")) == before
    click(382, 611)
    app.until("Settings saved")
    assert json.loads(settings_file.read_text(encoding="utf-8"))["thinkingOn"] != before["thinkingOn"]
    assert app.chat()["id"] != notes and app.chat()["workspace"] == str(folder)
    assert app.chat(notes)["workspace"] == str(other)
    app.trigger("session-select:" + initial, "session-list")
    assert app.get() == "Personal draft"
    app.audit("back to project")


def strict_provider(app, server):
    # A rejected optional field may be omitted before a stream starts.
    # Keep tool calling and the prompt intact across that negotiation.
    first = len(server.requests)
    server.reply(400, "Unsupported parameter: stream_options")
    server.reply(422, "Unknown field reasoning_effort")
    server.reply(call("read_plan"))
    server.reply(answer("Accepted compatible fields."))
    app.send("Check compatibility")
    app.complete()
    sent = [r[0] for r in server.requests[first:]]
    assert len(sent) == 4 and all(body.get("tools") for body in sent)
    initial = sent[0].copy()
    assert initial.pop("stream_options")["include_usage"] and initial == sent[1]
    assert initial.pop("reasoning_effort") and initial == sent[2]
    assert "stream_options" not in sent[3] and "reasoning_effort" not in sent[3]
    assert sent[3]["messages"][-1]["role"] == "tool"
    assert app.message()["content"] == "Accepted compatible fields."
    for code, error in ((401, "Unknown stream_options"), (400, "Unsupported model")):
        before = len(server.requests)
        server.reply(code, error)
        app.send("Display the server error")
        app.until("Request failed")
        assert len(server.requests) == before + 1 and error in app.message()["error"]


def interrupted_stream(app, server):
    # No external traffic. Both kinds of web lookup must pause at review.
    for name, args in [("websearch", {"query": "Public documentation"}),
                       ("webfetch", {"url": "https://example.com/docs"})]:
        server.reply(call(name, **args))
        server.reply(answer("Skipped the requested lookup."))
        app.send("Review a public reference")
        app.until("Approval required")
        preview = app.get("approval-text")
        assert app.get("review-title") == "Review web request"
        assert "https://mcp.exa.ai/mcp" in preview and preview.endswith(next(iter(args.values())))
        app.click("deny-write")
        app.complete()
        assert app.message()["activity"][0]["failed"]
        assert "denied by user" in text(server.last()["messages"][-1])

    gate = threading.Event()
    before = len(server.requests)
    server.reply(answer("Partial answer.", finish=None), gate,
                 tool_call_frame("read_file", {"path": "main.txt"}, "incomplete"), None)
    app.send("Test the interruption")
    wait(lambda: app.message()["content"] == "Partial answer.", "stream fragment")
    app.send("Keep me queued")
    gate.set()
    app.until("Request failed")
    assert app.message()["status"] == "failed" and not app.message().get("activity")
    assert len(server.requests) == before + 1 and app.get("queue") == "Resume (1)"
    assert app.get("lite-send") == "Continue"
    app.trigger("clear-queue")
    server.reply(b'data: {"choices":[{"delta":{"content":"Recovered"}}]}\n\ndata: [DONE]')
    app.click("lite-send")
    app.complete()
    messages = server.last()["messages"]
    assert text(messages[-2]) == "Partial answer." and "tool_calls" not in messages[-2]
    assert app.message()["content"] == "Recovered"


def restart_with_queue(exe, state, server):
    gate = server.hold()
    try:
        with host(exe, state) as app:
            app.send("A response interrupted by close")
            wait(lambda: app.message()["content"].startswith("Working"), "partial stream at close")
            app.send("An unsent follow-up")
            app.set("Final keystroke ✨")
            # Close before the first autosave interval.
    finally:
        gate.set()
    before = len(server.requests)
    with host(exe, state) as app:
        assert app.message()["status"] == "stopped"
        assert app.get() == "Final keystroke ✨" and app.get("queue") == "Resume (1)"
        assert app.chat()["queue"][0]["text"] == "An unsent follow-up"
        assert len(server.requests) == before
        server.reply(answer("Resumed after restart."))
        app.click("queue")
        app.complete()
        assert app.get() == "Final keystroke ✨"
        assert [text(m) for m in server.last()["messages"][-3:]] == [
            "A response interrupted by close", "Working on the next change…", "An unsent follow-up"]
        app.set("")
    with host(exe, state) as app:
        assert app.get() == "", "cleared draft reappeared"

    plugin = APP / "build" / "opencode-lite-v2-controller.dll"
    if plugin.exists():
        with host(exe, state, plugin) as app:
            app.set("Plug-in draft")
        with host(exe, state, plugin) as app:
            assert app.get() == "Plug-in draft"


def main():
    with tempfile.TemporaryDirectory(prefix="lite-workflows-") as root, Fixture() as server:
        temp = Path(root)
        state, folder, other = temp / "state", temp / "Aurora Studio", temp / "Notes"
        for directory in (state, folder, other):
            directory.mkdir()
        image = folder / "status.png"
        image.write_bytes(PNG)
        (folder / "main.txt").write_bytes(b"hello\r\nworld\r\n")
        settings = dict(baseUrl=f"http://127.0.0.1:{server.server_port}/v1", model=MODEL,
                        keylessLocal=True, toolsOn=True, commandsOn=True, allowWrites=True,
                        thinkingOn=True, workspace=str(folder), planOn=False,
                        recentWorkspaces=f"{folder}\n{other}")
        (state / "settings.json").write_text(json.dumps(settings), encoding="utf-8")
        (state / "window.json").write_text('{"width":980,"height":680}', encoding="utf-8")
        exe = temp / "workflow-lite.exe"
        shutil.copyfile(HOST, exe)
        for name in MODULES:
            module = f"{name}.dll"
            source = HOST.parent / module
            shutil.copyfile(source if source.exists() else APP / "build" / module, temp / module)
        with host(exe, state) as app:
            app.shot("start")
            assert app.bounds("app-titlebar")["width"] == 980, app.bounds("app-titlebar")
            app.audit("start")
            hint = "C:/Work/Current projects/Desktop application/Quick Start/Examples"
            original = app.get("project-path")
            app.set(hint, "project-path")
            status = app.bounds("project-path")
            app.ask("uiMove", x=status["x"] + status["width"] // 2, y=status["y"] + status["height"] // 2)
            wait(lambda: app.ask("tooltipState")["tooltip"].get("text") == hint,
                 "readable overflow hint")
            app.set("Ready", "project-path")
            wait(lambda: not app.ask("tooltipState")["tooltip"]["visible"], "short status hides hint")
            app.set(original, "project-path")
            app.ask("uiMove", x=1, y=1)
            app.set("Keep my draft when the list is hidden")
            first = app.chat()["id"]
            app.press("b", True)
            app.until("Chats hidden")
            app.audit("collapsed", workspace=False)
            app.press("n", True)
            app.until("New conversation")
            assert app.chat()["id"] != first and not app.get()
            assert app.chat(first)["draft"] == "Keep my draft when the list is hidden"
            app.press("f", True)
            app.until("Session search focused")
            app.press("l", True)
            app.until("Composer focused")
            app.press("f1")
            assert "Ctrl+O" in app.get("approval-text")
            app.audit("help")
            app.press("escape")
            assert app.get("approval-text") == ""
            app.trigger("workspace-browse", "workspace-menu")
            assert app.ask("fileDialogState")["acceptButton"] == "Choose folder"
            app.ask("fileDialogCancel")
            assert app.chat().get("workspace", str(folder)) == str(folder)
            app.trigger("test-connection")
            app.until("Connected · 33 models")
            assert app.chat()["contextLimit"] == 10_000
            app.trigger("effort:high", "thinking-toggle")
            app.until("Thinking: High", "thinking-toggle")
            app.trigger("toggle-goal")
            app.set("Keep CRLF line endings", "goal-input")
            app.click("goal-save")
            app.until("Goal saved for this chat")
            app.audit("goal")
            exercise(app, server, folder, other)
            interrupted_stream(app, server)
            strict_provider(app, server)
            assert not (folder / "delayed.txt").exists(), "a stopped child survived"
            assert not list(state.glob("command-*")), "command data left behind"
        restart_with_queue(exe, state, server)
        assert not server.unexpected and server.replies.empty(), "unexpected provider traffic"
    print("PASS compact workspace, keyboard, attachments, plan approval, patch review, checks, "
          "undo, context, queue, branches and project isolation")


if __name__ == "__main__":
    main()
