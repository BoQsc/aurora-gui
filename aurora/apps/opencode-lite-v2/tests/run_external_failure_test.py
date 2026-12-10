#!/usr/bin/env python3
"""Prove a failed send cannot terminate the process-isolated host."""
from __future__ import annotations

import json
import os
from pathlib import Path
import queue
import socket
import subprocess
import sys
import tempfile
import threading
import time

APP = Path(__file__).resolve().parents[1]
HOST = APP / "build" / "aurora-opencode-lite-v2-host.exe"
CONTROLLER = APP / "build" / "aurora-opencode-lite-v2-controller.exe"
SCENE = APP / "assets" / "lite.scene.json"
PORT = 18797


def wait_for_port(timeout: float = 15.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", PORT), timeout=0.2):
                return
        except OSError:
            time.sleep(0.02)
    raise RuntimeError("host control port did not open")


def exchange(client: socket.socket, next_id: list[int], command: str,
             **fields) -> dict:
    next_id[0] += 1
    request_id = next_id[0]
    payload = {"id": request_id, "command": command}
    payload.update(fields)
    client.sendall((json.dumps(payload) + "\n").encode())
    buffer = ""
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        chunk = client.recv(65536).decode(errors="replace")
        if not chunk:
            raise RuntimeError("host closed the control socket")
        buffer += chunk
        while "\n" in buffer:
            line, buffer = buffer.split("\n", 1)
            if not line.startswith("RESPONSE "):
                continue
            response = json.loads(line[9:])
            if response.get("id") == request_id:
                return response
    raise RuntimeError(f"no response to {command}")


def read_text_retry(path: Path, attempts: int = 40) -> str:
    for attempt in range(attempts):
        try:
            return path.read_text(encoding="utf-8")
        except PermissionError:
            if attempt + 1 == attempts:
                raise
            time.sleep(0.05)
    raise RuntimeError(f"could not read {path}")


def main() -> int:
    for path in (HOST, CONTROLLER, SCENE):
        if not path.is_file():
            raise RuntimeError(f"missing executable/asset: {path}")
    temp = Path(tempfile.mkdtemp(prefix="aurora-send-failure-"))
    settings_dir = temp / "state"
    settings_dir.mkdir()
    (settings_dir / "settings.json").write_text(
        json.dumps({
            "baseUrl": "http://127.0.0.1:1/v1",
            "model": "mock",
            "apiKey": "test-key",
        }),
        encoding="utf-8")
    environment = os.environ.copy()
    environment["APPDATA"] = str(temp)
    environment["LOCALAPPDATA"] = str(temp)
    environment["AURORA_LITE_STATE_DIR"] = str(settings_dir)
    host = subprocess.Popen(
        [str(HOST), "--external-controller", "--start-minimized", "--no-activate",
         "--instance-group", "external-failure",
         "--listen", str(PORT),
         "--state-dir", str(settings_dir),
         "--scene", str(SCENE)],
        cwd=str(APP), env=environment, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, text=True)
    controller = None
    lines: queue.Queue[str] = queue.Queue()
    threading.Thread(
        target=lambda: [lines.put(line.rstrip()) for line in host.stdout],
        daemon=True).start()
    try:
        wait_for_port()
        controller = subprocess.Popen(
            [str(CONTROLLER), "--port", str(PORT)], cwd=str(APP),
            env=environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True)
        # The host loads four UI-module generations lazily; give the external
        # controller time to connect and settle before driving it.
        time.sleep(5.0)
        client = socket.create_connection(("127.0.0.1", PORT), timeout=5)
        next_id = [0]
        try:
            exchange(client, next_id, "setText", node="lite-input", text="fail")
            exchange(client, next_id, "trigger",
                     node="lite-send", action="send")
            status = ""
            error = ""
            deadline = time.monotonic() + 12
            while time.monotonic() < deadline:
                time.sleep(0.3)
                tree = exchange(client, next_id, "tree")
                nodes = {node["id"]: node.get("text", "")
                         for node in tree["nodes"]}
                status = nodes.get("app-status", "")
                history = settings_dir / "sessions.json"
                if history.is_file():
                    sessions = json.loads(read_text_retry(history))
                    for session in sessions.get("sessions", []):
                        for message in session.get("messages", []):
                            if message.get("error"):
                                error = message["error"]
                if status == "Request failed" and error:
                    break
            if host.poll() is not None:
                raise RuntimeError("host exited after the failed send")
            if status != "Request failed" or not error:
                raise RuntimeError(
                    f"failed send was not surfaced: status={status!r} "
                    f"error={error!r}")
            tree = exchange(client, next_id, "tree")
            retry_node = next(
                (node for node in tree["nodes"]
                 if node.get("id") == "composer-retry"), None)
            if retry_node is None or retry_node.get("visible") is False:
                raise RuntimeError("failed send did not expose the Retry action")
            exchange(client, next_id, "trigger",
                     node="composer-retry", action="retry")
            retry_started = False
            deadline = time.monotonic() + 12
            while time.monotonic() < deadline:
                time.sleep(0.05)
                tree = exchange(client, next_id, "tree")
                nodes = {node["id"]: node.get("text", "")
                         for node in tree["nodes"]}
                if nodes.get("app-status") in ("Retrying…", "Generating…"):
                    retry_started = True
                if retry_started and nodes.get("app-status") == "Request failed":
                    break
            history = settings_dir / "sessions.json"
            deadline = time.monotonic() + 5
            while not history.is_file() and time.monotonic() < deadline:
                time.sleep(0.05)
            sessions = json.loads(read_text_retry(history))
            user_prompts = []
            failures = []
            for session in sessions.get("sessions", []):
                for message in session.get("messages", []):
                    if message.get("role") == "user":
                        user_prompts.append(message.get("content", ""))
                    if message.get("error"):
                        failures.append(message)
            if not retry_started:
                raise RuntimeError("Retry action did not start a request")
            if user_prompts != ["fail"]:
                raise RuntimeError(
                    f"retry duplicated or lost the prompt: {user_prompts!r}")
            deadline = time.monotonic() + 10
            while not failures and time.monotonic() < deadline:
                time.sleep(0.05)
                sessions = json.loads(
                    read_text_retry(settings_dir / "sessions.json"))
                failures = []
                for session in sessions.get("sessions", []):
                    for message in session.get("messages", []):
                        if message.get("error"):
                            failures.append(message)
            if not failures:
                raise RuntimeError("retry did not restore a surfaced failure")
            print("failed-send recovery passed: retry surfaced, prompt preserved")
            return 0
        finally:
            client.close()
    finally:
        for process in (controller, host):
            if process is not None and process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
        errors = host.stderr.read() if host.stderr is not None else ""
        if errors:
            print(errors, file=sys.stderr)


if __name__ == "__main__":
    raise SystemExit(main())
