"""Small reusable stdin/stdout client for aurora-host."""
from __future__ import annotations

import json
import os
from pathlib import Path
import queue
import socket
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
EXE = Path(os.environ.get("AURORA_HOST_EXE", ROOT / "aurora-host.exe"))


class LiveWorkflowViolation(RuntimeError):
    """Raised when a live development host would be closed or relaunched."""


class Host:
    def __init__(self, scene: Path | None, exe: Path = EXE, watch: bool = False,
                 minimized: bool = True, extra_args: tuple[str, ...] = (),
                 disposable: bool = True, dev: bool = False) -> None:
        self.exe = exe
        self.disposable = bool(disposable)
        entry = ["--app"] if scene is None else ["--dev" if dev else "--run", str(scene)]
        arguments = [str(exe), *entry, "--control"]
        if disposable:
            arguments.append("--allow-termination")
        if watch:
            arguments.append("--watch")
        if minimized:
            arguments.extend(("--minimized", "--no-activate"))
        arguments.extend(extra_args)
        self.process = subprocess.Popen(
            arguments,
            cwd=str(ROOT),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            bufsize=1,
            creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0,
        )
        self.lines: queue.Queue[str] = queue.Queue()
        self.events: list[dict] = []
        self.errors: list[str] = []
        # Also work with earlier runtimes that broadcast replies to observers.
        self.next_id = int.from_bytes(os.urandom(4), "big") << 20
        threading.Thread(target=self._read, daemon=True).start()
        threading.Thread(target=self._read_err, daemon=True).start()

    def _read(self) -> None:
        assert self.process.stdout is not None
        for line in self.process.stdout:
            self.lines.put(line.rstrip("\n"))

    def _read_err(self) -> None:
        assert self.process.stderr is not None
        for line in self.process.stderr:
            self.errors.append(line.rstrip("\n"))

    def read(self, timeout: float = 5.0) -> dict:
        deadline = time.monotonic() + timeout
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"host produced no protocol line; stderr={self.errors!r}")
            try:
                line = self.lines.get(timeout=remaining)
            except queue.Empty as error:
                raise TimeoutError(
                    f"host produced no protocol line; stderr={self.errors!r}"
                ) from error
            if line == "READY":
                continue
            if line.startswith("EVENT "):
                self.events.append(json.loads(line[6:]))
                continue
            if line.startswith("RESPONSE "):
                return json.loads(line[9:])
            if line != "READY":
                self.errors.append(line)

    def request(self, command: str, **fields) -> dict:
        self.next_id += 1
        request_id = self.next_id
        payload = {"id": request_id, "command": command, **fields}
        assert self.process.stdin is not None
        self.process.stdin.write(json.dumps(payload, ensure_ascii=False) + "\n")
        self.process.stdin.flush()
        response = self.read()
        while response.get("id") != request_id:
            response = self.read()
        if not response.get("ok"):
            raise RuntimeError(f"{command} failed: {response.get('error')}")
        return response

    def wait_event(self, predicate, timeout: float = 5.0) -> dict:
        deadline = time.monotonic() + timeout
        while True:
            for event in self.events:
                if predicate(event):
                    return event
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"event not observed; events={self.events!r}")
            try:
                line = self.lines.get(timeout=remaining)
            except queue.Empty as error:
                raise TimeoutError(
                    f"event not observed; events={self.events!r}; stderr={self.errors!r}"
                ) from error
            if line.startswith("EVENT "):
                self.events.append(json.loads(line[6:]))
            elif line.startswith("RESPONSE "):
                continue  # another control-channel observer's response
            elif line != "READY":
                self.errors.append(line)

    def pop_event(self, predicate, timeout: float = 5.0) -> dict:
        deadline = time.monotonic() + timeout
        while True:
            for index, event in enumerate(self.events):
                if predicate(event):
                    return self.events.pop(index)
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"event not observed; events={self.events!r}")
            try:
                line = self.lines.get(timeout=remaining)
            except queue.Empty as error:
                raise TimeoutError(
                    f"event not observed; events={self.events!r}; stderr={self.errors!r}"
                ) from error
            if line.startswith("EVENT "):
                self.events.append(json.loads(line[6:]))
            elif line.startswith("RESPONSE "):
                continue  # another control-channel observer's response
            elif line != "READY":
                self.errors.append(line)

    def close(self, close_host: bool = True) -> None:
        if close_host and not self.disposable:
            raise LiveWorkflowViolation(
                "refusing to close a non-disposable live-development host; "
                "only disposable test hosts may be closed by helpers")
        if close_host and self.process.poll() is None:
            try:
                self.request("close")
            except Exception:
                pass
        if close_host:
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.terminate()
                self.process.wait(timeout=5)
        if self.process.stdin is not None:
            try:
                self.process.stdin.close()
            except OSError:
                pass


class _AttachedProcess:
    def __init__(self, pid: int) -> None:
        self.pid = int(pid or 0)
        self.alive = True

    def poll(self):
        return None if self.alive else 1


class AttachedHost:
    """Controller-side connection to an already-running host window.

    Attaching never creates, closes, or restarts the host process. Controller
    exits and restarts therefore leave the visible live window and its state
    untouched.
    """

    def __init__(self, port: int, executable: Path | str | None = None,
                 host_pid: int = 0, timeout: float = 5.0, *, capture_events: bool = True) -> None:
        self._capture_events = capture_events
        self.port = int(port)
        self.exe = Path(executable) if executable else None
        self.host_pid = int(host_pid or 0)
        self._socket = socket.create_connection(("127.0.0.1", self.port),
                                                timeout=timeout)
        self._socket.settimeout(None)
        self._writer = self._socket.makefile("w", encoding="utf-8", newline="\n")
        self._reader = self._socket.makefile("r", encoding="utf-8")
        self.lines: queue.Queue[str] = queue.Queue()
        self.events: list[dict] = []
        self.errors: list[str] = []
        self.next_id = int.from_bytes(os.urandom(4), "big") << 20
        self.process = _AttachedProcess(self.host_pid)
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self) -> None:
        try:
            for line in self._reader:
                if not self._capture_events and line.startswith("EVENT "):
                    continue
                self.lines.put(line.rstrip("\r\n"))
        except Exception:
            pass
        finally:
            self.process.alive = False

    def read(self, timeout: float = 5.0) -> dict:
        deadline = time.monotonic() + timeout
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"attached host produced no protocol line; "
                                   f"errors={self.errors!r}")
            try:
                line = self.lines.get(timeout=remaining)
            except queue.Empty as error:
                raise TimeoutError(
                    f"attached host produced no protocol line; "
                    f"errors={self.errors!r}") from error
            if line == "READY":
                continue
            if line.startswith("EVENT "):
                self.events.append(json.loads(line[6:]))
                continue
            if line.startswith("RESPONSE "):
                return json.loads(line[9:])
            if line:
                self.errors.append(line)

    def request(self, command: str, **fields) -> dict:
        self.next_id += 1
        request_id = self.next_id
        payload = {"id": request_id, "command": command, **fields}
        response = self.exchange(payload)
        if not response.get("ok"):
            raise RuntimeError(f"{command} failed: {response.get('error')}")
        return response

    def wait_event(self, predicate, timeout: float = 5.0) -> dict:
        deadline = time.monotonic() + timeout
        while True:
            for event in self.events:
                if predicate(event):
                    return event
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"event not observed; events={self.events!r}")
            try:
                line = self.lines.get(timeout=remaining)
            except queue.Empty as error:
                raise TimeoutError(
                    f"event not observed; events={self.events!r}; "
                    f"errors={self.errors!r}") from error
            if line.startswith("EVENT "):
                self.events.append(json.loads(line[6:]))
            elif line.startswith("RESPONSE ") or line == "READY":
                continue
            elif line:
                self.errors.append(line)

    def pop_event(self, predicate, timeout: float = 5.0) -> dict:
        deadline = time.monotonic() + timeout
        while True:
            for index, event in enumerate(self.events):
                if predicate(event):
                    return self.events.pop(index)
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"event not observed; events={self.events!r}")
            try:
                line = self.lines.get(timeout=remaining)
            except queue.Empty as error:
                raise TimeoutError(
                    f"event not observed; events={self.events!r}; "
                    f"errors={self.errors!r}") from error
            if line.startswith("EVENT "):
                self.events.append(json.loads(line[6:]))
            elif line.startswith("RESPONSE ") or line == "READY":
                continue
            elif line:
                self.errors.append(line)

    def exchange(self, payload: dict, timeout: float = 5.0) -> dict:
        """One sequential protocol exchange, including a possible error reply."""
        self._writer.write(json.dumps(payload, ensure_ascii=False) + "\n")
        self._writer.flush()
        response = self.read(timeout)
        while response.get("id") != payload["id"]:
            response = self.read(timeout)
        return response

    def close(self, close_host: bool = False) -> None:
        if close_host:
            raise LiveWorkflowViolation(
                "attaching to a live host never closes or relaunches it; "
                "leave the host running and detach only")
        self.process.alive = False
        # Do not close the makefile wrappers here: the reader thread may be
        # blocked inside readline holding the stream lock, and closing it from
        # this thread can deadlock on Windows. Shutting down and closing the
        # socket releases the reader directly without waiting on its lock.
        try:
            self._socket.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            self._socket.close()
        except OSError:
            pass


class WatchConnection:
    """One bounded, reconnectable control connection for a long-lived watcher."""

    def __init__(self, port: int):
        self.port = port
        self.host = None
        self.serial = 0

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def close(self):
        if self.host is not None:
            self.host.close()
            self.host = None

    def request(self, command, **fields):
        if not self.port:
            return None
        try:
            if self.host is None or self.host.process.poll() is not None:
                self.close()
                self.host = AttachedHost(self.port, timeout=.5, capture_events=False)
            self.serial += 1
            return self.host.exchange(dict(id=self.serial, command=command, **fields), timeout=.5)
        except OSError:
            # Drop a timed-out channel. Never replay a possibly applied command.
            self.close()
            return None


def read_ppm(path: Path) -> tuple[int, int, bytes]:
    data = path.read_bytes()
    header, pixels = data.split(b"\n255\n", 1)
    parts = header.split()
    width, height = int(parts[-2]), int(parts[-1])
    if len(pixels) != width * height * 3:
        raise RuntimeError(f"bad PPM payload: {len(pixels)} != {width * height * 3}")
    return width, height, pixels


def ppm_counts(path: Path, colors: set[tuple[int, int, int]]) -> dict[tuple[int, int, int], int]:
    _, _, pixels = read_ppm(path)
    counts = {color: 0 for color in colors}
    for index in range(0, len(pixels), 3):
        color = tuple(pixels[index : index + 3])
        if color in counts:
            counts[color] += 1
    return counts


def ppm_unique(path: Path) -> int:
    _, _, pixels = read_ppm(path)
    return len({pixels[index : index + 3] for index in range(0, len(pixels), 3)})


def screenshot_path(name: str) -> Path:
    return Path(tempfile.gettempdir()) / name
