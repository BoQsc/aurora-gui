#!/usr/bin/env python3
"""Validate the already-running v2 host without launching any window or process."""
from __future__ import annotations

import argparse
import ctypes
import json
import socket
import sys
from ctypes import wintypes

PORT = 8792
TITLE = "Aurora OpenCode Lite"
user32 = ctypes.WinDLL("user32", use_last_error=True)


def windows() -> list[tuple[int, str]]:
    result: list[tuple[int, str]] = []
    callback_type = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND,
                                        wintypes.LPARAM)

    def visit(hwnd, _):
        if not user32.IsWindowVisible(hwnd):
            return True
        length = user32.GetWindowTextLengthW(hwnd)
        if length:
            buffer = ctypes.create_unicode_buffer(length + 1)
            user32.GetWindowTextW(hwnd, buffer, length + 1)
            result.append((hwnd, buffer.value))
        return True

    user32.EnumWindows(callback_type(visit), 0)
    return result


def request(sock, buffer, request_id, command):
    sock.sendall((json.dumps({"id": request_id, "command": command}) +
                  "\n").encode())
    while True:
        while b"\n" not in buffer:
            buffer += sock.recv(65536)
        line, buffer = buffer.split(b"\n", 1)
        text = line.decode(errors="replace")
        if text.startswith("RESPONSE "):
            response = json.loads(text[9:])
            if response.get("id") == request_id:
                return response, buffer


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=PORT,
                        help="host control port (default 8792)")
    args = parser.parse_args()
    port = args.port if args.port > 0 else PORT
    visible = windows()
    found = [hwnd for hwnd, title in visible if title == TITLE]
    if len(found) == 0:
        raise RuntimeError(
            "no live Aurora OpenCode Lite host window is running; start one "
            "with `python -B tools/run_live.py --watch` and keep it open")
    if port == PORT and len(found) != 1:
        raise RuntimeError(f"expected exactly one v2 window, found {len(found)}")
    console_windows = [title for _, title in visible
                       if "aurora-opencode-lite-v2-controller" in
                       title.lower()]
    if console_windows:
        raise RuntimeError(
            f"visible controller console window(s): {console_windows}")
    try:
        sock = socket.create_connection(("127.0.0.1", port), timeout=5)
    except OSError as error:
        raise RuntimeError(
            f"live window found but control port {port} is not reachable "
            f"({error}); start the canonical live session with "
            "`python -B tools/run_live.py --watch`") from error
    try:
        tree, buffer = request(sock, b"", 1, "tree")
    finally:
        sock.close()
    nodes = {node["id"]: node for node in tree["nodes"]}
    required = ["file-menu", "model-menu", "thinking-toggle", "tools-toggle",
                "write-toggle", "commands-toggle", "plan-toggle", "tools-hint",
                "commands-button", "model-filter", "model-meta",
                "connection-latency", "live-status",
                "workspace-label", "session-list", "lite-search",
                "session-title", "session-meta", "connection-title",
                "conversation-widget", "lite-input", "lite-send",
                "app-status", "status-kind", "queue-clear", "approval-text",
                "approve-write", "deny-write", "projects-panel", "rail-divider",
                "workspace-menu", "new-session", "project-archive", "goal-bar",
                "profile-menu", "checkpoint-menu", "update-menu", "rebuild-menu",
                "find-row", "find-input", "find-count", "find-next", "find-previous", "find-close"]
    missing = [node for node in required if node not in nodes]
    if missing:
        raise RuntimeError(f"missing v2 nodes: {missing}")
    if not nodes["session-title"].get("text"):
        raise RuntimeError("session title is empty")
    print(f"live v2 passed: one window, {len(nodes)} nodes, no helper window")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except RuntimeError as error:
        print(f"live v2 check failed: {error}", file=sys.stderr)
        raise SystemExit(1)
