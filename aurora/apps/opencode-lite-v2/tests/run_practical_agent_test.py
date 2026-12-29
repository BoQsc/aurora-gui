#!/usr/bin/env python3
"""Exercise Lite's practical agent features against a mock provider.

Covers approved run_command (approve/deny/timeout), edit_file (unique match),
read-only Plan mode, provider compatibility (reasoning alias, SSE error,
non-streaming JSON), and the bounded tool-round status.
"""
from __future__ import annotations

import json
import os
import socket
import struct
import subprocess
import tempfile
import threading
import time
import zlib
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

APP = Path(__file__).resolve().parents[1]
HOST = Path(os.environ.get("AURORA_LITE_TEST_HOST",
                          str(APP / "build" / "aurora-opencode-lite-v2-host.exe")))
SCENE = APP / "assets" / "lite.scene.json"


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def tool_call_frame(name: str, arguments: dict, call_id: str = "call_1") -> dict:
    return {
        "choices": [{
            "delta": {
                "tool_calls": [{
                    "index": 0,
                    "id": call_id,
                    "type": "function",
                    "function": {
                        "name": name,
                        "arguments": json.dumps(arguments),
                    },
                }],
            },
        }],
    }


class MockProvider(BaseHTTPRequestHandler):
    lock = threading.Lock()
    requests: list[dict] = []
    rounds: dict[str, int] = {}

    def log_message(self, *args):
        pass

    def _send_sse(self, frames: list[dict]) -> None:
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        for frame in frames:
            self.wfile.write(
                ("data: " + json.dumps(frame) + "\n\n").encode())
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()

    def _send_json(self) -> None:
        body = json.dumps({
            "choices": [{
                "message": {
                    "role": "assistant",
                    "content": "JSON fallback answer",
                    "reasoning": "json-thought",
                },
            }],
            "usage": {"prompt_tokens": 4, "completion_tokens": 2,
                      "total_tokens": 6},
        }).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        payload = json.loads(body)
        prompt = ""
        for message in reversed(payload.get("messages", [])):
            if message.get("role") == "user":
                prompt = message.get("content", "")
                break
        tools = [item.get("function", {}).get("name")
                 for item in payload.get("tools", [])]
        with MockProvider.lock:
            MockProvider.requests.append({
                "prompt": prompt,
                "tools": tools,
            })
            round_no = MockProvider.rounds.get(prompt, 0) + 1
            MockProvider.rounds[prompt] = round_no

        if prompt == "command test":
            if round_no == 1:
                self._send_sse([tool_call_frame(
                    "run_command", {"command": "echo command-ok"})])
            else:
                self._send_sse([{"choices": [{
                    "delta": {"content": "Command finished"}}]}])
            return
        if prompt == "command deny":
            if round_no == 1:
                self._send_sse([tool_call_frame(
                    "run_command", {"command": "echo nope>denied.txt"})])
            else:
                self._send_sse([{"choices": [{
                    "delta": {"content": "Command denied handled"}}]}])
            return
        if prompt == "command timeout":
            if round_no == 1:
                self._send_sse([tool_call_frame(
                    "run_command",
                    {"command": "ping -n 8 127.0.0.1 > nul",
                     "timeout_seconds": 1})])
            else:
                self._send_sse([{"choices": [{
                    "delta": {"content": "Timeout handled"}}]}])
            return
        if prompt == "edit test":
            if round_no == 1:
                self._send_sse([tool_call_frame(
                    "edit_file",
                    {"path": "note.txt", "old_text": "beta",
                     "new_text": "gamma"})])
            else:
                self._send_sse([{"choices": [{
                    "delta": {"content": "Edit complete"}}]}])
            return
        if prompt == "edit ambiguous":
            if round_no == 1:
                self._send_sse([tool_call_frame(
                    "edit_file",
                    {"path": "multi.txt", "old_text": "dup",
                     "new_text": "x"})])
            else:
                self._send_sse([{"choices": [{
                    "delta": {"content": "Ambiguous handled"}}]}])
            return
        if prompt == "reasoning alias":
            self._send_sse([
                {"choices": [{"delta": {"reasoning": "alias-thought"}}]},
                {"choices": [{"delta": {"content": "Alias answer"}}]},
            ])
            return
        if prompt == "stream error":
            self._send_sse([{"error": {"message": "rate limited by mock"}}])
            return
        if prompt == "json fallback":
            self._send_json()
            return
        if prompt == "plan blocked write":
            if round_no == 1:
                self._send_sse([tool_call_frame(
                    "write_file",
                    {"path": "blocked.txt", "content": "nope"})])
            else:
                self._send_sse([{"choices": [{
                    "delta": {"content": "Plan blocked handled"}}]}])
            return
        if prompt == "step cap":
            self._send_sse([tool_call_frame(
                "read_file", {"path": "note.txt"})])
            return
        self.send_response(500)
        self.end_headers()
        self.wfile.write(b'{"error":"mock failure"}')


def wait_for_port(port: int, timeout: float = 20.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                return
        except OSError:
            time.sleep(0.02)
    raise RuntimeError("host control port did not open")


def exchange(sock, buffer, ids, command, **fields):
    ids[0] += 1
    payload = {"id": ids[0], "command": command}
    payload.update(fields)
    sock.sendall((json.dumps(payload) + "\n").encode())
    deadline = time.monotonic() + 10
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


def wait_for_text(sock, buffer, ids, node_id, wanted, timeout=15.0):
    deadline = time.monotonic() + timeout
    last = ""
    while time.monotonic() < deadline:
        texts, buffer = node_texts(sock, buffer, ids)
        last = texts.get(node_id, "")
        if last == wanted:
            return texts, buffer
        time.sleep(0.05)
    raise RuntimeError(f"{node_id} did not reach {wanted!r}; last={last!r}")


def sessions_document(state: Path):
    return json.loads((state / "sessions.json").read_text(encoding="utf-8"))


def active_last_message(state: Path):
    document = sessions_document(state)
    active = next(session for session in document["sessions"]
                  if session["id"] == document["activeId"])
    return active["messages"][-1]


def tool_result(message, name, failed=False):
    activities = message.get("activity", [])
    assert len(activities) == 1, activities
    item = activities[0]
    assert item["name"] == name and bool(item.get("failed")) == failed, item
    assert item["result"] and item["result"] not in message["content"]
    return item["result"]


def ppm_to_png(ppm_path: Path, png_path: Path) -> None:
    data = ppm_path.read_bytes()
    if not data.startswith(b"P6"):
        raise RuntimeError("screenshot is not a P6 PPM")
    pos = 2
    tokens: list[int] = []
    while len(tokens) < 3:
        while pos < len(data) and data[pos:pos + 1].isspace():
            pos += 1
        if data[pos:pos + 1] == b"#":
            while pos < len(data) and data[pos:pos + 1] != b"\n":
                pos += 1
            continue
        start = pos
        while pos < len(data) and not data[pos:pos + 1].isspace():
            pos += 1
        tokens.append(int(data[start:pos]))
    if data[pos:pos + 2] == b"\r\n":
        pos += 2
    else:
        pos += 1
    width, height, maxval = tokens
    if maxval != 255:
        raise RuntimeError("unexpected PPM maxval")
    pixels = data[pos:pos + width * height * 3]
    stride = width * 3
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        raw.extend(pixels[y * stride:(y + 1) * stride])

    def chunk(kind: bytes, payload: bytes) -> bytes:
        return (struct.pack(">I", len(payload)) + kind + payload +
                struct.pack(">I", zlib.crc32(kind + payload) & 0xFFFFFFFF))

    png = (b"\x89PNG\r\n\x1a\n" +
           chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2,
                                      0, 0, 0)) +
           chunk(b"IDAT", zlib.compress(bytes(raw), 6)) +
           chunk(b"IEND", b""))
    png_path.write_bytes(png)


def main() -> int:
    for path in (HOST, SCENE):
        if not path.is_file():
            raise RuntimeError(f"missing executable/asset: {path}")
    control_port = free_port()
    http_port = free_port()
    temp = Path(tempfile.mkdtemp(prefix="aurora-practical-agent-"))
    state = temp / "state"
    state.mkdir()
    workspace = temp / "workspace"
    workspace.mkdir()
    (workspace / "note.txt").write_text("alpha beta\n", encoding="utf-8")
    (workspace / "multi.txt").write_text("dup one dup two\n",
                                         encoding="utf-8")
    settings_file = state / "settings.json"
    settings_file.write_text(json.dumps({
        "baseUrl": f"http://127.0.0.1:{http_port}/v1",
        "model": "mock",
        "apiKey": "test-key",
        "workspace": str(workspace),
        "toolsOn": True,
        "allowWrites": True,
        "commandsOn": True,
        "thinkingOn": True,
        "planOn": False,
    }), encoding="utf-8")
    scene = json.loads(SCENE.read_text(encoding="utf-8"))
    scene["window"]["title"] = "Aurora Lite Practical Test"
    scene_path = temp / "test.scene.json"
    scene_path.write_text(json.dumps(scene), encoding="utf-8")
    httpd = HTTPServer(("127.0.0.1", http_port), MockProvider)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    host = subprocess.Popen(
        [str(HOST), "--state-dir", str(state), "--scene", str(scene_path),
         "--no-single-instance", "--instance-group", "practical-agent",
         "--start-minimized", "--no-activate", "--embedded-controller",
         "--no-plugin", "--control-port", str(control_port),
         "--allow-termination"],
        cwd=str(APP), env=dict(os.environ, AURORA_WEBSEARCH="on"), stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL)
    try:
        wait_for_port(control_port)
        sock = socket.create_connection(("127.0.0.1", control_port),
                                        timeout=10)
        buffer = b""
        ids = [0]
        try:
            exchange(sock, buffer, ids, "trigger", node="settings-button",
                     action="settings-changed")
            texts, buffer = wait_for_text(sock, buffer, ids, "app-status",
                                          "Settings saved")
            for required in ("commands-toggle", "write-toggle",
                             "plan-toggle", "tools-toggle", "approve-write",
                             "deny-write", "approval-text"):
                if required not in texts:
                    raise RuntimeError(f"missing control {required}")
            if texts.get("commands-toggle") != "Commands: On":
                raise RuntimeError("commands toggle did not reflect the "
                                   "persisted settings")

            # Approved command execution.
            exchange(sock, buffer, ids, "setText", node="lite-input",
                     text="command test")
            exchange(sock, buffer, ids, "trigger", node="lite-send",
                     action="send")
            texts, buffer = wait_for_text(sock, buffer, ids, "app-status",
                                          "Approval required")
            if "echo command-ok" not in texts.get("approval-text", ""):
                raise RuntimeError("approval did not preview the command")
            exchange(sock, buffer, ids, "trigger", node="approve-write",
                     action="approve-write")
            wait_for_text(sock, buffer, ids, "app-status", "Complete")
            message = active_last_message(state)
            output = tool_result(message, "run_command")
            assert message["content"] == "Command finished"
            assert "command-ok" in output and "Exit code: 0" in output, output
            assert "echo command-ok" in message["activity"][0]["detail"]

            # Denied command execution never runs.
            exchange(sock, buffer, ids, "setText", node="lite-input",
                     text="command deny")
            exchange(sock, buffer, ids, "trigger", node="lite-send",
                     action="send")
            wait_for_text(sock, buffer, ids, "app-status", "Approval required")
            exchange(sock, buffer, ids, "trigger", node="deny-write",
                     action="deny-write")
            wait_for_text(sock, buffer, ids, "app-status", "Complete")
            if (workspace / "denied.txt").exists():
                raise RuntimeError("denied command executed anyway")
            message = active_last_message(state)
            if "Command denied by user." not in tool_result(message, "run_command", True) or \
                    "Command denied handled" not in message["content"]:
                raise RuntimeError("denied command result was not reported")

            # Timed-out command is terminated and reported.
            exchange(sock, buffer, ids, "setText", node="lite-input",
                     text="command timeout")
            exchange(sock, buffer, ids, "trigger", node="lite-send",
                     action="send")
            wait_for_text(sock, buffer, ids, "app-status", "Approval required")
            exchange(sock, buffer, ids, "trigger", node="approve-write",
                     action="approve-write")
            wait_for_text(sock, buffer, ids, "app-status", "Complete",
                          timeout=20)
            message = active_last_message(state)
            if "Command timed out after 1s." not in tool_result(message, "run_command", True) or \
                    "Timeout handled" not in message["content"]:
                raise RuntimeError(
                    f"timeout result not reported: {message['content']!r}")

            # Targeted edit with approval.
            exchange(sock, buffer, ids, "setText", node="lite-input",
                     text="edit test")
            exchange(sock, buffer, ids, "trigger", node="lite-send",
                     action="send")
            texts, buffer = wait_for_text(sock, buffer, ids, "app-status",
                                          "Approval required")
            if "Edit note.txt" not in texts.get("approval-text", ""):
                raise RuntimeError("edit approval did not show the target")
            exchange(sock, buffer, ids, "trigger", node="approve-write",
                     action="approve-write")
            wait_for_text(sock, buffer, ids, "app-status", "Complete")
            if (workspace / "note.txt").read_text(
                    encoding="utf-8") != "alpha gamma\n":
                raise RuntimeError("edit_file did not replace the text")
            message = active_last_message(state)
            if "Edited note.txt (1 replacement)" not in tool_result(message, "edit_file"):
                raise RuntimeError("edit result was not reported")

            # Ambiguous edit refuses without approval and leaves file intact.
            exchange(sock, buffer, ids, "setText", node="lite-input",
                     text="edit ambiguous")
            exchange(sock, buffer, ids, "trigger", node="lite-send",
                     action="send")
            wait_for_text(sock, buffer, ids, "app-status", "Complete")
            if (workspace / "multi.txt").read_text(
                    encoding="utf-8") != "dup one dup two\n":
                raise RuntimeError("ambiguous edit modified the file")
            message = active_last_message(state)
            if "old_text matched 2 times" not in tool_result(message, "edit_file", True):
                raise RuntimeError("ambiguous edit was not refused")

            # Provider compatibility: reasoning alias and non-streaming JSON.
            exchange(sock, buffer, ids, "setText", node="lite-input",
                     text="reasoning alias")
            exchange(sock, buffer, ids, "trigger", node="lite-send",
                     action="send")
            wait_for_text(sock, buffer, ids, "app-status", "Complete")
            message = active_last_message(state)
            if "alias-thought" not in message.get("reasoning", "") or \
                    "Alias answer" not in message["content"]:
                raise RuntimeError("reasoning alias was not streamed")
            exchange(sock, buffer, ids, "setText", node="lite-input",
                     text="stream error")
            exchange(sock, buffer, ids, "trigger", node="lite-send",
                     action="send")
            wait_for_text(sock, buffer, ids, "app-status", "Request failed")
            message = active_last_message(state)
            if message.get("status") != "failed" or \
                    "rate limited by mock" not in message.get("error", ""):
                raise RuntimeError("stream error payload was not surfaced")
            exchange(sock, buffer, ids, "setText", node="lite-input",
                     text="json fallback")
            exchange(sock, buffer, ids, "trigger", node="lite-send",
                     action="send")
            wait_for_text(sock, buffer, ids, "app-status", "Complete")
            message = active_last_message(state)
            if "JSON fallback answer" not in message["content"] or \
                    "json-thought" not in message.get("reasoning", ""):
                raise RuntimeError("non-streaming JSON response was not used")

            # Plan mode is read-only: toggles blocked, only read tools
            # advertised, and write attempts refused.
            exchange(sock, buffer, ids, "trigger", node="plan-toggle",
                     action="toggle-plan")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Plan mode enabled")
            exchange(sock, buffer, ids, "trigger", node="write-toggle",
                     action="toggle-writes")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Plan mode is read-only; turn Plan off first")
            exchange(sock, buffer, ids, "trigger", node="commands-toggle",
                     action="toggle-commands")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Plan mode is read-only; turn Plan off first")
            texts, buffer = wait_for_text(sock, buffer, ids, "tools-hint",
                                          "Plan mode — read-only planning")
            settings_doc = json.loads(
                settings_file.read_text(encoding="utf-8"))
            if settings_doc.get("allowWrites") is not True or \
                    settings_doc.get("commandsOn") is not True:
                raise RuntimeError("plan mode did not block toggle changes")
            request_mark = len(MockProvider.requests)
            exchange(sock, buffer, ids, "setText", node="lite-input",
                     text="plan blocked write")
            exchange(sock, buffer, ids, "trigger", node="lite-send",
                     action="send")
            wait_for_text(sock, buffer, ids, "app-status", "Complete")
            if (workspace / "blocked.txt").exists():
                raise RuntimeError("plan mode allowed a workspace write")
            message = active_last_message(state)
            if "Plan mode is read-only" not in tool_result(message, "write_file", True) or \
                    "Plan blocked handled" not in message["content"]:
                raise RuntimeError("plan mode refusal was not reported")
            plan_requests = [item for item in MockProvider.requests[request_mark:]
                             if item["prompt"] == "plan blocked write"]
            if len(plan_requests) != 2 or \
                    set(plan_requests[0]["tools"]) != {
                        "list_files", "read_file", "search_files", "read_plan",
                        "read_history", "update_plan", "view_image", "websearch", "webfetch"}:
                raise RuntimeError(
                    f"plan mode advertised unexpected tools: {plan_requests}")

            shot_ppm = APP / "build" / "practical-plan.ppm"
            exchange(sock, buffer, ids, "screenshot", path=str(shot_ppm))
            ppm_to_png(shot_ppm, APP / "build" / "practical-plan.png")

            exchange(sock, buffer, ids, "trigger", node="plan-toggle",
                     action="toggle-plan")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Plan mode disabled")
            exchange(sock, buffer, ids, "trigger", node="commands-toggle",
                     action="toggle-commands")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Commands disabled")
            settings_doc = json.loads(
                settings_file.read_text(encoding="utf-8"))
            if settings_doc.get("commandsOn") is not False:
                raise RuntimeError("commands toggle did not persist")
            exchange(sock, buffer, ids, "trigger", node="commands-toggle",
                     action="toggle-commands")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Commands enabled — each command needs approval")

            # Bounded rounds report a visible step-limit status.
            request_mark = len(MockProvider.requests)
            exchange(sock, buffer, ids, "setText", node="lite-input",
                     text="step cap")
            exchange(sock, buffer, ids, "trigger", node="lite-send",
                     action="send")
            wait_for_text(sock, buffer, ids, "app-status",
                          "Step limit reached", timeout=30)
            cap_requests = [item for item in MockProvider.requests[request_mark:]
                            if item["prompt"] == "step cap"]
            if len(cap_requests) != 12:
                raise RuntimeError(
                    f"expected 12 tool rounds, saw {len(cap_requests)}")

            shot_ppm = APP / "build" / "practical-commands.ppm"
            exchange(sock, buffer, ids, "screenshot", path=str(shot_ppm))
            ppm_to_png(shot_ppm, APP / "build" / "practical-commands.png")
            print("practical agent test passed: approved/denied/timeout "
                  "commands, edit_file, plan-mode read-only gate, reasoning "
                  "alias, SSE error, JSON fallback, visible step cap, "
                  "screenshots")
            return 0
        finally:
            try:
                exchange(sock, buffer, ids, "close")
            except Exception:
                pass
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
