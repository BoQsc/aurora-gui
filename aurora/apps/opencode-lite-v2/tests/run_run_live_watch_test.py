#!/usr/bin/env python3
"""Verify run_live.py --watch launches, attaches, and cleans up the watcher."""
from __future__ import annotations

import json
import os
import queue
import socket
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

APP = Path(__file__).resolve().parents[1]
SCENE = APP / "assets" / "lite.scene.json"
STATUS = APP / "build" / "live-status.json"


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def request(port: int, payload: dict, timeout: float = 10.0) -> dict:
    with socket.create_connection(("127.0.0.1", port), timeout=timeout) as conn:
        conn.sendall((json.dumps(payload) + "\n").encode())
        buffer = b""
        for line in conn.makefile("rb"):
            buffer += line
            while b"\n" in buffer:
                raw, buffer = buffer.split(b"\n", 1)
                text = raw.decode(errors="replace")
                if text.startswith("EVENT "):
                    continue
                if text.startswith("RESPONSE "):
                    return json.loads(text[9:])
                if text:
                    return json.loads(text)
    raise RuntimeError("host closed the control connection")


def wait_ready(port: int, timeout: float = 20.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            if request(port, {"id": 0, "command": "ping"}).get("ok"):
                return
        except OSError:
            pass
        time.sleep(0.05)
    raise RuntimeError("host control port did not open")


def wait_generation(port: int, minimum: int, timeout: float = 30.0) -> dict:
    deadline = time.monotonic() + timeout
    last = {}
    while time.monotonic() < deadline:
        last = request(port, {"id": 5, "command": "moduleState",
                              "node": "conversation-widget"})
        if int(last.get("generation", 0)) >= minimum:
            return last
        time.sleep(0.1)
    raise RuntimeError(f"module did not reach generation {minimum}: {last}")


def find_node(value, node_id: str):
    if isinstance(value, dict):
        if value.get("id") == node_id:
            return value
        for item in value.values():
            found = find_node(item, node_id)
            if found is not None:
                return found
    elif isinstance(value, list):
        for item in value:
            found = find_node(item, node_id)
            if found is not None:
                return found
    return None


def node_text(port: int, node_id: str) -> str:
    tree = request(port, {"id": 6, "command": "tree"})
    for node in tree.get("nodes", []):
        if node.get("id") == node_id:
            return node.get("text", "")
    return ""


def wait_node_text(port: int, node_id: str, expected: str,
                   timeout: float = 15.0) -> None:
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        last = node_text(port, node_id)
        if last == expected:
            return
        time.sleep(0.1)
    raise RuntimeError(
        f"node {node_id} did not become {expected!r}: {last!r}")


def collect_lines(stream, lines: queue.Queue) -> None:
    for line in stream:
        lines.put(line.rstrip("\r\n"))


def collect_lines_with_log(stream, lines: queue.Queue,
                           log: list[str]) -> None:
    for line in stream:
        text = line.rstrip("\r\n")
        log.append(text)
        lines.put(text)


def wait_line(lines: queue.Queue, needle: str, timeout: float = 10.0) -> str:
    seen = []
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            line = lines.get(timeout=0.1)
        except queue.Empty:
            continue
        seen.append(line)
        if needle in line:
            return line
    raise RuntimeError(f"missing {needle!r} in output: {seen[-10:]}")


def wait_rebuilt(path: Path, stale_mtime: int,
                 timeout: float = 30.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            if path.stat().st_mtime_ns != stale_mtime:
                return
        except OSError:
            pass
        time.sleep(0.1)
    raise RuntimeError("stale artifact was not rebuilt")


def wait_status(state: str, targets: list[str],
                timeout: float = 30.0) -> dict:
    deadline = time.monotonic() + timeout
    last = {}
    while time.monotonic() < deadline:
        try:
            last = json.loads(STATUS.read_text(encoding="utf-8"))
            if last.get("state") == state and last.get("targets") == targets:
                return last
        except (OSError, ValueError):
            pass
        time.sleep(0.1)
    raise RuntimeError(
        f"live-status did not reach {state}/{targets}: {last}")


def main() -> int:
    port = free_port()
    state = Path(tempfile.mkdtemp(prefix="lite-run-live-watch-"))
    scene = state / "lite.scene.json"
    scene_text = SCENE.read_text(encoding="utf-8")
    scene.write_text(scene_text, encoding="utf-8")
    conversation = APP / "build" / "conversation.dll"
    if not conversation.is_file():
        raise RuntimeError(f"missing live artifact: {conversation}")
    sys.path.insert(0, str(APP / "tools"))
    import live_dev
    oldest = min(path.stat().st_mtime_ns
                 for path in live_dev.target_closures()["conversation"]) \
        - 1_000_000_000
    os.utime(conversation, ns=(oldest, oldest))
    aged = conversation.stat().st_mtime_ns
    launch = subprocess.Popen(
        [sys.executable, "-B", "-u", "tools/run_live.py",
         "--scene", str(scene), "--state-dir", str(state),
         "--control-port", str(port), "--watch", "--",
         "--no-single-instance", "--instance-group", "run-live-watch-test",
         "--no-activate", "--start-minimized"],
        cwd=APP, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    attach = None
    output_log: list[str] = []
    try:
        lines: queue.Queue = queue.Queue()
        threading.Thread(target=collect_lines_with_log,
                         args=(launch.stdout, lines, output_log),
                         daemon=True).start()
        wait_ready(port)
        wait_line(lines, "[run_live] source watcher attached")
        wait_line(lines, f"[live] attached to host on control port {port}")
        wait_line(lines, "rebuilding stale targets: conversation", 30.0)
        wait_rebuilt(conversation, aged)
        wait_status("live", ["conversation"])
        wait_generation(port, 1)
        if launch.poll() is not None:
            raise RuntimeError("host exited during stale startup rebuild")
        tree = request(port, {"id": 1, "command": "tree"})
        nodes = {node["id"] for node in tree.get("nodes", [])}
        if "session-title" not in nodes or "conversation-widget" not in nodes:
            raise RuntimeError("plugin-backed live tree is incomplete")

        def write_scene_text(text: str) -> None:
            document = json.loads(scene_text)
            node = find_node(document, "new-session")
            if node is None:
                raise RuntimeError("scene missing new-session")
            assert node["component"] == "opencode.control"
            node["props"]["label"] = text
            scene.write_text(json.dumps(document, indent=2), encoding="utf-8")

        write_scene_text("Scene live A")
        wait_node_text(port, "new-session", "Scene live A")
        wait_node_text(port, "live-status", "live · scene")
        document = json.loads(STATUS.read_text(encoding="utf-8"))
        if document["state"] != "scene":
            raise RuntimeError(f"unexpected scene status: {document}")

        scene.write_text("{ broken", encoding="utf-8")
        wait_node_text(port, "live-status", "live · scene error")
        document = json.loads(STATUS.read_text(encoding="utf-8"))
        if document["state"] != "scene-error" or not document["error"]:
            raise RuntimeError(f"missing scene error detail: {document}")
        if node_text(port, "new-session") != "Scene live A":
            raise RuntimeError("invalid scene replaced the previous tree")

        write_scene_text("Scene live B")
        wait_node_text(port, "new-session", "Scene live B")
        wait_node_text(port, "live-status", "live · scene")
        if not request(port, {"id": 7, "command": "ping"}).get("ok"):
            raise RuntimeError("host died during scene recovery")

        base_generation = int(wait_generation(port, 1)["generation"])
        os.utime(conversation, ns=(oldest, oldest))
        aged = conversation.stat().st_mtime_ns
        attach = subprocess.Popen(
            [sys.executable, "-B", "-u", "tools/run_live.py",
             "--scene", str(scene), "--control-port", str(port), "--watch"],
            cwd=APP, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True)
        attach_lines: queue.Queue = queue.Queue()
        threading.Thread(target=collect_lines,
                         args=(attach.stdout, attach_lines),
                         daemon=True).start()
        wait_line(attach_lines,
                  f"live host already running on control port {port}; "
                  "attaching the source watcher")
        wait_line(attach_lines,
                  f"[live] attached to host on control port {port}")
        wait_line(attach_lines, "rebuilding stale targets: conversation", 30.0)
        wait_rebuilt(conversation, aged)
        wait_generation(port, base_generation + 1)
        if launch.poll() is not None:
            raise RuntimeError("host exited during attached stale rebuild")
        attach.terminate()
        try:
            attach.wait(timeout=5)
        except subprocess.TimeoutExpired:
            attach.kill()
        attach = None
        if not request(port, {"id": 2, "command": "ping"}).get("ok"):
            raise RuntimeError("closing the attached watcher disturbed the host")

        request(port, {"id": 3, "command": "close"})
        if launch.wait(timeout=15) != 0:
            raise RuntimeError("run_live did not exit cleanly with its host")
        try:
            request(port, {"id": 4, "command": "ping"}, timeout=1)
            raise RuntimeError("control port stayed open after host close")
        except OSError:
            pass
        print("run_live watch passed: single-command launch, stale rebuild, "
              "scene edit/error/recovery reported live, attach without "
              "another window, deterministic live generation swap, host "
              "preserved, clean close")
        return 0
    except Exception:
        if output_log:
            print("launch output:", file=sys.stderr, flush=True)
            for line in output_log[-60:]:
                print("  " + line, file=sys.stderr, flush=True)
        raise
    finally:
        if attach is not None and attach.poll() is None:
            attach.terminate()
            try:
                attach.wait(timeout=5)
            except subprocess.TimeoutExpired:
                attach.kill()
        try:
            request(port, {"id": 99, "command": "close"}, timeout=5)
        except Exception:
            pass
        try:
            launch.wait(timeout=5)
        except subprocess.TimeoutExpired:
            launch.terminate()
            try:
                launch.wait(timeout=3)
            except subprocess.TimeoutExpired:
                launch.kill()


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"run_live watch failed: {error}", file=sys.stderr)
        raise SystemExit(1)
