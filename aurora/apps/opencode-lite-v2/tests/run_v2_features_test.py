#!/usr/bin/env python3
"""Exercise the real Lite v2 session, failure, persistence, and paint paths."""
from __future__ import annotations

import json
import os
import socket
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

APP = Path(__file__).resolve().parents[1]
HOST = Path(os.environ.get("AURORA_LITE_TEST_HOST",
                          str(APP / "build" / "aurora-opencode-lite-v2-host.exe")))
SCENE = APP / "assets" / "lite.scene.json"
TITLE = "Aurora Lite Features Test"
PORT = 18824
HTTP_PORT = 18826


class FailHandler(BaseHTTPRequestHandler):
    tool_round = 0
    write_round = 0
    last_body = b""

    def do_GET(self):
        body = b'{"data":[{"id":"mock-model"}]}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        type(self).last_body = body
        prompt = ""
        try:
            payload = json.loads(body)
            for message in reversed(payload.get("messages", [])):
                if message.get("role") == "user":
                    prompt = message.get("content", "")
                    break
        except (ValueError, AttributeError):
            pass
        if "restore test" in prompt:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(
                b'data: {"choices":[{"delta":{"content":"Restored"}}]}\n\n')
            self.wfile.write(
                b'data: {"usage":{"prompt_tokens":7,"completion_tokens":3,'
                b'"total_tokens":10}}\n\n')
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
            return
        if "write test" in prompt:
            type(self).write_round += 1
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            if type(self).write_round == 1:
                self.wfile.write(
                    b'data: {"choices":[{"delta":{"tool_calls":'
                    b'[{"index":0,"id":"call_w","function":{"name":"write_file",'
                    b'"arguments":"{\\"path\\":\\"written.txt\\",'
                    b'\\"content\\":\\"hello-from-write\\"}"}}]}}]}\n\n')
                self.wfile.write(
                    b'data: {"choices":[{"delta":{},"finish_reason":'
                    b'"tool_calls"}]}\n\n')
            else:
                self.wfile.write(
                    b'data: {"choices":[{"delta":{"content":'
                    b'"Write complete"}}]}\n\n')
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
            return
        if "tool test" in prompt:
            type(self).tool_round += 1
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            if type(self).tool_round == 1:
                self.wfile.write(
                    b'data: {"choices":[{"delta":{"tool_calls":'
                    b'[{"index":0,"id":"call_1","function":{"name":"read_file",'
                    b'"arguments":"{\\"path\\":\\"hello.txt\\"}"}}]}}]}\n\n')
                self.wfile.write(
                    b'data: {"choices":[{"delta":{},"finish_reason":'
                    b'"tool_calls"}]}\n\n')
            else:
                self.wfile.write(
                    b'data: {"choices":[{"delta":{"content":'
                    b'"Tool says: hello-from-tool"}}]}\n\n')
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
            return
        if b'"model":"slow"' in body or b'"model": "slow"' in body:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                self.wfile.write(
                    b'data: {"choices":[{"delta":{"content":"partial"}}]}\n\n')
                self.wfile.flush()
                time.sleep(1.5)
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        self.send_response(500)
        self.end_headers()
        self.wfile.write(b'{"error":"mock failure"}')

    def log_message(self, *args):
        pass


def wait_for_port(timeout: float = 20.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", PORT), timeout=0.2):
                return
        except OSError:
            time.sleep(0.02)
    raise RuntimeError("host control port did not open")


def exchange(sock, buffer, ids, command, **fields):
    ids[0] += 1
    payload = {"id": ids[0], "command": command}
    payload.update(fields)
    sock.sendall((json.dumps(payload) + "\n").encode())
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        chunk = sock.recv(65536)
        if not chunk:
            raise RuntimeError("host closed the control socket")
        buffer += chunk
        while b"\n" in buffer:
            line, buffer = buffer.split(b"\n", 1)
            text = line.decode(errors="replace")
            if text.startswith("RESPONSE "):
                response = json.loads(text[9:])
                if response.get("id") == ids[0]:
                    return response, buffer
    raise RuntimeError(f"no response to {command}")


def node_texts(sock, buffer, ids):
    tree, buffer = exchange(sock, buffer, ids, "tree")
    return {node["id"]: node.get("text", "") for node in tree["nodes"]}, buffer


def wait_for_text(sock, buffer, ids, node_id, wanted, timeout=12.0):
    deadline = time.monotonic() + timeout
    last = ""
    while time.monotonic() < deadline:
        texts, buffer = node_texts(sock, buffer, ids)
        last = texts.get(node_id, "")
        if last == wanted:
            return texts, buffer
        time.sleep(0.1)
    raise RuntimeError(f"{node_id} did not reach {wanted!r}; last={last!r}")


def wait_for_contains(sock, buffer, ids, node_id, wanted, timeout=12.0):
    deadline = time.monotonic() + timeout
    last = ""
    while time.monotonic() < deadline:
        texts, buffer = node_texts(sock, buffer, ids)
        last = texts.get(node_id, "")
        if wanted in last:
            return texts, buffer
        time.sleep(0.05)
    raise RuntimeError(
        f"{node_id} did not contain {wanted!r}; last={last!r}")


def sessions_document(state: Path):
    return json.loads((state / "sessions.json").read_text(encoding="utf-8"))


def wait_for_message_status(state: Path, wanted: str, timeout=12.0):
    deadline = time.monotonic() + timeout
    last = ""
    while time.monotonic() < deadline:
        if (state / "sessions.json").is_file():
            document = sessions_document(state)
            active = document.get("activeId")
            for session in document.get("sessions", []):
                if session.get("id") == active and session.get("messages"):
                    last = session["messages"][-1].get("status", "")
                    if last == wanted:
                        return document
        time.sleep(0.1)
    raise RuntimeError(f"message status did not reach {wanted!r}; last={last!r}")


def main() -> int:
    for path in (HOST, SCENE):
        if not path.is_file():
            raise RuntimeError(f"missing executable/asset: {path}")
    temp = Path(tempfile.mkdtemp(prefix="aurora-v2-features-"))
    state = temp / "state"
    state.mkdir()
    (state / "settings.json").write_text(json.dumps({
        "baseUrl": f"http://127.0.0.1:{HTTP_PORT}/v1",
        "model": "mock",
        "apiKey": "test-key",
    }), encoding="utf-8")
    scene = json.loads(SCENE.read_text(encoding="utf-8"))
    scene["window"]["title"] = TITLE
    scene_path = temp / "test.scene.json"
    scene_path.write_text(json.dumps(scene), encoding="utf-8")
    httpd = HTTPServer(("127.0.0.1", HTTP_PORT), FailHandler)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    host = subprocess.Popen(
        [str(HOST), "--state-dir", str(state), "--scene", str(scene_path),
         "--no-single-instance", "--instance-group", "v2-features",
         "--start-minimized", "--no-activate", "--embedded-controller",
         "--no-plugin",
         "--control-port", str(PORT),
         "--allow-termination"],
        cwd=str(APP), stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL)
    try:
        wait_for_port()
        sock = socket.create_connection(("127.0.0.1", PORT), timeout=5)
        buffer = b""
        ids = [0]
        try:
            texts, buffer = node_texts(sock, buffer, ids)
            for required in ("session-list", "session-title", "session-meta",
                             "conversation-widget", "lite-input", "lite-send",
                             "app-status", "settings-button", "live-status"):
                if required not in texts:
                    raise RuntimeError(f"missing control {required}")
            exchange(sock, buffer, ids, "setText",
                     node="lite-input", text="persist this prompt")
            exchange(sock, buffer, ids, "trigger",
                     node="lite-send", action="send")
            texts, buffer = wait_for_text(sock, buffer, ids,
                                          "app-status", "Request failed")
            if "persist this prompt" not in texts.get("session-title", ""):
                raise RuntimeError("prompt did not become the session title")
            if "2 messages" not in texts.get("session-meta", ""):
                raise RuntimeError("session did not record user + assistant")
            sessions = json.loads((state / "sessions.json").read_text(
                encoding="utf-8"))
            if len(sessions.get("sessions", [])) != 1:
                raise RuntimeError("expected one persisted session")
            messages = sessions["sessions"][0]["messages"]
            if messages[0]["content"] != "persist this prompt":
                raise RuntimeError("user turn was not persisted")
            if messages[1]["status"] != "failed" or not messages[1]["error"]:
                raise RuntimeError("failed turn did not persist its error")

            exchange(sock, buffer, ids, "setText",
                     node="lite-input", text="draft for failed")
            exchange(sock, buffer, ids, "trigger",
                     node="new-session", action="session-new")
            texts, buffer = wait_for_text(sock, buffer, ids,
                                          "session-title", "New chat")
            if "2 project chats" not in texts.get("session-count", ""):
                raise RuntimeError("new session was not added")
            exchange(sock, buffer, ids, "setText",
                     node="lite-input", text="draft for new")
            sessions = json.loads((state / "sessions.json").read_text(
                encoding="utf-8"))
            first_id = next(
                session["id"] for session in sessions["sessions"]
                if any(message["content"] == "persist this prompt"
                       for message in session["messages"]))
            exchange(sock, buffer, ids, "trigger", node="session-list",
                     action="session-select:" + first_id)
            texts, buffer = wait_for_text(sock, buffer, ids,
                                          "session-title",
                                          "persist this prompt")
            value, buffer = exchange(sock, buffer, ids, "getText",
                                     node="lite-input")
            if value.get("text") != "draft for failed":
                raise RuntimeError("session draft was not restored")
            exchange(sock, buffer, ids, "trigger", node="session-list",
                     action="session-select:" + sessions["activeId"])
            value, buffer = exchange(sock, buffer, ids, "getText",
                                     node="lite-input")
            if value.get("text") != "draft for new":
                raise RuntimeError("new-session draft was not restored")
            exchange(sock, buffer, ids, "setText", node="lite-input", text="")
            exchange(sock, buffer, ids, "trigger", node="session-list",
                     action="session-select:" + first_id)
            wait_for_text(sock, buffer, ids, "session-title",
                          "persist this prompt")
            exchange(sock, buffer, ids, "setText", node="lite-input", text="")

            exchange(sock, buffer, ids, "trigger", node="session-list",
                     action="session-rename:Renamed smoke")
            wait_for_text(sock, buffer, ids, "session-title", "Renamed smoke")

            exchange(sock, buffer, ids, "trigger", node="composer-more",
                     action="export")
            exported = state / "exports" / ("session-" + first_id + ".md")
            if not exported.is_file() or "persist this prompt" not in \
                    exported.read_text(encoding="utf-8"):
                raise RuntimeError("export did not write the active transcript")

            exchange(sock, buffer, ids, "trigger", node="composer-more",
                     action="retry")
            wait_for_text(sock, buffer, ids, "app-status", "Request failed")
            sessions = sessions_document(state)
            active = next(session for session in sessions["sessions"]
                          if session["id"] == sessions["activeId"])
            if len(active["messages"]) != 2 or \
                    active["messages"][-1]["status"] != "failed":
                raise RuntimeError("retry did not replace the failed turn")

            settings_file = state / "settings.json"
            settings = json.loads(settings_file.read_text(encoding="utf-8"))
            settings["model"] = "slow"
            settings_file.write_text(json.dumps(settings), encoding="utf-8")
            exchange(sock, buffer, ids, "trigger",
                     node="settings-button", action="settings-changed")
            wait_for_text(sock, buffer, ids, "app-status", "Settings saved")
            exchange(sock, buffer, ids, "setText",
                     node="lite-input", text="slow stop test")
            exchange(sock, buffer, ids, "trigger",
                     node="lite-send", action="send")
            wait_for_message_status(state, "streaming")
            exchange(sock, buffer, ids, "trigger",
                     node="lite-send", action="stop")
            wait_for_text(sock, buffer, ids, "app-status", "Stopped")
            sessions = sessions_document(state)
            active = next(session for session in sessions["sessions"]
                          if session["id"] == sessions["activeId"])
            if active["messages"][-1]["status"] != "stopped":
                raise RuntimeError("stop did not persist a stopped turn")

            settings["model"] = "mock"
            settings["apiKey"] = ""
            settings_file.write_text(json.dumps(settings), encoding="utf-8")
            exchange(sock, buffer, ids, "trigger",
                     node="settings-button", action="settings-changed")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Add an API key in Settings")
            settings["apiKey"] = "test-key"
            settings_file.write_text(json.dumps(settings), encoding="utf-8")
            exchange(sock, buffer, ids, "trigger",
                     node="settings-button", action="settings-changed")
            wait_for_text(sock, buffer, ids, "app-status", "Settings saved")

            exchange(sock, buffer, ids, "trigger",
                     node="thinking-toggle", action="toggle-thinking")
            texts, buffer = wait_for_text(sock, buffer, ids, "app-status",
                                          "Thinking disabled")
            if texts.get("thinking-toggle") != "Thinking: Off":
                raise RuntimeError("thinking toggle did not update its label")
            exchange(sock, buffer, ids, "trigger",
                     node="thinking-toggle", action="toggle-thinking")
            wait_for_text(sock, buffer, ids, "app-status", "Thinking enabled")
            exchange(sock, buffer, ids, "trigger",
                     node="plan-toggle", action="toggle-plan")
            texts, buffer = wait_for_text(sock, buffer, ids, "app-status",
                                          "Plan mode enabled")
            if texts.get("plan-toggle") != "Plan: On":
                raise RuntimeError("plan toggle did not update its label")
            exchange(sock, buffer, ids, "trigger",
                     node="plan-toggle", action="toggle-plan")
            wait_for_text(sock, buffer, ids, "app-status", "Plan mode disabled")

            # Per-session preferences: set a different model and Thinking state
            # on conversation A, create B, and confirm B keeps its own values
            # when switching back and forth.
            exchange(sock, buffer, ids, "trigger",
                     node="thinking-toggle", action="toggle-thinking")
            wait_for_text(sock, buffer, ids, "app-status", "Thinking disabled")
            exchange(sock, buffer, ids, "trigger", node="model-menu",
                     action="model-select:alternate-model")
            texts, buffer = wait_for_text(sock, buffer, ids, "app-status",
                                          "Model: alternate-model")
            if texts.get("footer-model", "") != "":
                raise RuntimeError("footer still duplicates the selected model")
            if "alternate-model" not in texts.get("session-meta", ""):
                raise RuntimeError("session metadata did not show the selected model")
            exchange(sock, buffer, ids, "trigger",
                     node="new-session", action="session-new")
            wait_for_text(sock, buffer, ids, "session-title", "New chat")
            # A scanner can briefly deny a Windows rename. Wait for the
            # controller's pending save before reading the new ID off disk.
            deadline = time.monotonic() + 4
            b_id = first_id
            while b_id == first_id and time.monotonic() < deadline:
                b_id = sessions_document(state)["activeId"]
                if b_id == first_id:
                    time.sleep(.05)
            assert b_id != first_id, "New chat did not reach the active session store"
            exchange(sock, buffer, ids, "trigger",
                     node="thinking-toggle", action="toggle-thinking")
            wait_for_text(sock, buffer, ids, "app-status", "Thinking enabled")
            exchange(sock, buffer, ids, "trigger", node="session-list",
                     action="session-select:" + b_id)
            wait_for_text(sock, buffer, ids, "session-title", "New chat")
            exchange(sock, buffer, ids, "trigger",
                     node="new-session", action="session-delete")
            wait_for_text(sock, buffer, ids, "session-count", "2 project chats")
            exchange(sock, buffer, ids, "trigger", node="session-list",
                     action="session-select:" + first_id)
            texts, buffer = wait_for_text(sock, buffer, ids, "thinking-toggle",
                                          "Thinking: Off")
            if texts.get("footer-model", "") != "":
                raise RuntimeError("session A model leaked into the footer")
            if texts.get("thinking-toggle") != "Thinking: Off" or \
                    "alternate-model" not in texts.get("session-meta", ""):
                raise RuntimeError("session A preferences were not restored")
            exchange(sock, buffer, ids, "trigger", node="model-menu",
                     action="model-select:mock")
            wait_for_text(sock, buffer, ids, "app-status", "Model: mock")
            exchange(sock, buffer, ids, "trigger",
                     node="thinking-toggle", action="toggle-thinking")
            wait_for_text(sock, buffer, ids, "app-status", "Thinking enabled")

            settings["model"] = "slow"
            settings_file.write_text(json.dumps(settings), encoding="utf-8")
            exchange(sock, buffer, ids, "trigger",
                     node="settings-button", action="settings-changed")
            wait_for_text(sock, buffer, ids, "app-status", "Settings saved")
            exchange(sock, buffer, ids, "setText",
                     node="lite-input", text="queue base")
            exchange(sock, buffer, ids, "trigger",
                     node="lite-send", action="send")
            wait_for_message_status(state, "streaming")
            exchange(sock, buffer, ids, "setText",
                     node="lite-input", text="queued follow-up")
            exchange(sock, buffer, ids, "trigger",
                     node="queue", action="queue-prompt")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Follow-up queued")
            wait_for_text(sock, buffer, ids, "queue", "Queue (1)")
            exchange(sock, buffer, ids, "trigger",
                     node="queue-clear", action="clear-queue")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Queued follow-up cleared")
            wait_for_text(sock, buffer, ids, "queue", "Queue")
            exchange(sock, buffer, ids, "setText",
                     node="lite-input", text="queued follow-up")
            exchange(sock, buffer, ids, "trigger",
                     node="queue", action="queue-prompt")
            wait_for_text(sock, buffer, ids, "queue", "Queue (1)")
            wait_for_text(sock, buffer, ids, "app-status", "Generating…",
                          timeout=8)
            exchange(sock, buffer, ids, "trigger",
                     node="lite-send", action="stop")
            wait_for_text(sock, buffer, ids, "app-status", "Stopped")
            settings["model"] = "mock"
            settings_file.write_text(json.dumps(settings), encoding="utf-8")
            exchange(sock, buffer, ids, "trigger",
                     node="settings-button", action="settings-changed")
            wait_for_text(sock, buffer, ids, "app-status", "Settings saved")

            exchange(sock, buffer, ids, "setText",
                     node="lite-search", text="persist")
            exchange(sock, buffer, ids, "trigger",
                     node="lite-search", action="session-search")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Search: persist")
            exchange(sock, buffer, ids, "setText",
                     node="lite-search", text="no-such-session")
            exchange(sock, buffer, ids, "trigger",
                     node="lite-search", action="session-search")
            wait_for_text(sock, buffer, ids, "app-status",
                          'No conversations match "no-such-session"')
            exchange(sock, buffer, ids, "trigger",
                     node="search-clear", action="clear-search")
            wait_for_text(sock, buffer, ids, "app-status", "Search cleared")
            value, buffer = exchange(sock, buffer, ids, "getText",
                                     node="lite-search")
            if value.get("text") != "":
                raise RuntimeError("clear-search did not clear the field")

            exchange(sock, buffer, ids, "trigger",
                     node="edit-menu", action="copy-last")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Copied last reply")
            exchange(sock, buffer, ids, "trigger",
                     node="edit-menu", action="copy-transcript")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Copied transcript")

            exchange(sock, buffer, ids, "trigger",
                     node="view-menu", action="refresh-models")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Loaded 1 models")
            exchange(sock, buffer, ids, "setText",
                     node="model-filter", text="zzz")
            exchange(sock, buffer, ids, "trigger",
                     node="model-filter", action="model-filter")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Filtering models: zzz")
            exchange(sock, buffer, ids, "setText",
                     node="model-filter", text="mock")
            exchange(sock, buffer, ids, "trigger",
                     node="model-filter", action="model-filter")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Filtering models: mock")
            exchange(sock, buffer, ids, "setText",
                     node="model-filter", text="")
            exchange(sock, buffer, ids, "trigger",
                     node="model-filter", action="model-filter")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Model filter cleared")
            exchange(sock, buffer, ids, "trigger",
                     node="view-menu", action="test-connection")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Connected · 1 models")
            texts, buffer = node_texts(sock, buffer, ids)
            if not texts.get("connection-latency", "").startswith("Connected in"):
                raise RuntimeError("connection latency was not reported")

            exchange(sock, buffer, ids, "trigger",
                     node="new-session", action="session-delete")
            wait_for_text(sock, buffer, ids, "session-count", "1 project chat")
            if len(sessions_document(state)["sessions"]) != 1:
                raise RuntimeError("delete did not remove the active session")

            empty_import = temp / "empty.md"
            empty_import.write_text("", encoding="utf-8")
            exchange(sock, buffer, ids, "trigger", node="file-menu",
                     action="import-path:" + str(empty_import))
            wait_for_text(sock, buffer, ids, "app-status",
                          "Import found no messages")
            if len(sessions_document(state)["sessions"]) != 1:
                raise RuntimeError("empty import changed the session count")

            imported_file = temp / "imported.md"
            imported_file.write_text(
                "## You\n\nImported question\n\n"
                "## Aurora\n\nImported answer\n",
                encoding="utf-8")
            exchange(sock, buffer, ids, "trigger", node="file-menu",
                     action="import-path:" + str(imported_file))
            wait_for_text(sock, buffer, ids, "session-title", "imported")
            wait_for_text(sock, buffer, ids, "session-count", "2 project chats")
            if len(sessions_document(state)["sessions"]) != 2:
                raise RuntimeError("import did not create a session")
            exchange(sock, buffer, ids, "trigger",
                     node="new-session", action="session-delete")
            wait_for_text(sock, buffer, ids, "session-count", "1 project chat")

            exchange(sock, buffer, ids, "trigger",
                     node="file-menu", action="session-delete")
            wait_for_text(sock, buffer, ids, "session-count", "1 project chat")
            wait_for_text(sock, buffer, ids, "session-title", "New chat")
            if len(sessions_document(state)["sessions"]) != 1:
                raise RuntimeError("deleting the last session did not replace it")

            workspace = temp / "workspace"
            workspace.mkdir()
            (workspace / "hello.txt").write_text("hello-from-tool\n",
                encoding="utf-8")
            settings["model"] = "tooltest"
            settings["toolsOn"] = True
            settings["workspace"] = str(workspace)
            settings_file.write_text(json.dumps(settings), encoding="utf-8")
            exchange(sock, buffer, ids, "trigger",
                     node="settings-button", action="settings-changed")
            wait_for_text(sock, buffer, ids, "app-status", "Settings saved")
            exchange(sock, buffer, ids, "setText",
                     node="lite-input", text="tool test")
            exchange(sock, buffer, ids, "trigger",
                     node="lite-send", action="send")
            wait_for_text(sock, buffer, ids, "app-status", "Complete",
                          timeout=20)
            sessions = sessions_document(state)
            active = next(session for session in sessions["sessions"]
                          if session["id"] == sessions["activeId"])
            content = active["messages"][-1]["content"]
            trace = active["messages"][-1].get("activity", [])
            if len(trace) != 1 or trace[0]["name"] != "read_file" or \
                    "hello-from-tool" not in trace[0]["result"] or \
                    content != "Tool says: hello-from-tool" or \
                    "Tool · read_file" in active["messages"][-1].get("reasoning", ""):
                raise RuntimeError(
                    "tool round trip did not render a tool trace and answer")
            persisted = active.get("providerHistory", "")
            if "toolCallsJson" not in persisted or "read_file" not in persisted:
                raise RuntimeError("structured read tool history was not persisted")
            original_id = active["id"]
            exchange(sock, buffer, ids, "trigger",
                     node="new-session", action="session-new")
            wait_for_text(sock, buffer, ids, "session-count", "2 project chats")
            exchange(sock, buffer, ids, "trigger", node="session-list",
                     action="session-select:" + original_id)
            wait_for_text(sock, buffer, ids, "session-title", "tool test")
            exchange(sock, buffer, ids, "setText",
                     node="lite-input", text="restore test")
            exchange(sock, buffer, ids, "trigger",
                     node="lite-send", action="send")
            texts, buffer = wait_for_contains(
                sock, buffer, ids, "session-meta", "10 tokens", timeout=20)
            if b"tool_calls" not in FailHandler.last_body or \
                    b"read_file" not in FailHandler.last_body:
                raise RuntimeError(
                    "provider history did not restore across session switch")

            settings["model"] = "writetest"
            settings["toolsOn"] = True
            settings["allowWrites"] = True
            settings["workspace"] = str(workspace)
            settings_file.write_text(json.dumps(settings), encoding="utf-8")
            exchange(sock, buffer, ids, "trigger",
                     node="settings-button", action="settings-changed")
            texts, buffer = wait_for_text(sock, buffer, ids, "app-status",
                                          "Settings saved")
            if texts.get("write-toggle") != "Writes: On":
                raise RuntimeError("Writes toggle did not reflect approval")
            FailHandler.write_round = 0
            exchange(sock, buffer, ids, "setText",
                     node="lite-input", text="write test")
            exchange(sock, buffer, ids, "trigger",
                     node="lite-send", action="send")
            texts, buffer = wait_for_text(sock, buffer, ids, "app-status",
                                          "Approval required", timeout=20)
            if "written.txt" not in texts.get("approval-text", ""):
                raise RuntimeError("write approval did not show the target")
            exchange(sock, buffer, ids, "trigger",
                     node="approve-write", action="approve-write")
            wait_for_text(sock, buffer, ids, "app-status", "Complete",
                          timeout=20)
            written = workspace / "written.txt"
            if not written.is_file() or \
                    written.read_text(encoding="utf-8") != "hello-from-write":
                raise RuntimeError("approved write tool did not write the file")
            sessions = sessions_document(state)
            active = next(session for session in sessions["sessions"]
                          if session["id"] == sessions["activeId"])
            persisted = active.get("providerHistory", "")
            if "write_file" not in persisted:
                raise RuntimeError("structured write tool history was not persisted")

            settings["workspace"] = str(temp / "missing-workspace")
            settings_file.write_text(json.dumps(settings), encoding="utf-8")
            exchange(sock, buffer, ids, "trigger",
                     node="settings-button", action="settings-changed")
            wait_for_text(sock, buffer, ids, "workspace-label",
                          "Workspace missing")

            exchange(sock, buffer, ids, "click", node="settings-button")
            shot = temp / "settings.ppm"
            response, buffer = exchange(sock, buffer, ids, "screenshot",
                                        path=str(shot))
            if not response.get("ok") or not shot.is_file():
                raise RuntimeError("settings screenshot failed")
            if shot.read_bytes()[:2] != b"P6":
                raise RuntimeError("screenshot was not a PPM surface")
            print("v2 features passed: sessions, rename, export, retry, stop, "
                  "fresh-key, drafts, thinking, queue, search, copy, models, "
                  "import, empty-import, last-session, paint")
            return 0
        finally:
            sock.close()
    finally:
        httpd.shutdown()
        if host.poll() is None:
            host.terminate()
            try:
                host.wait(timeout=5)
            except subprocess.TimeoutExpired:
                host.kill()


if __name__ == "__main__":
    raise SystemExit(main())
