"""Small reusable stdin/stdout client for aurora-host."""
from __future__ import annotations

import json
import os
from pathlib import Path
import queue
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
EXE = Path(os.environ.get("AURORA_HOST_EXE", ROOT / "aurora-host.exe"))


class Host:
    def __init__(self, scene: Path, exe: Path = EXE, watch: bool = False,
                 minimized: bool = True, extra_args: tuple[str, ...] = (),
                 disposable: bool = True) -> None:
        self.exe = exe
        arguments = [str(exe), "--run", str(scene), "--control"]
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
        # stdout and TCP observers share the host's response broadcast. Give
        # this client its own JSON-safe ID range and ignore foreign responses.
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

    def close(self) -> None:
        if self.process.poll() is None:
            try:
                self.request("close")
            except Exception:
                pass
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
