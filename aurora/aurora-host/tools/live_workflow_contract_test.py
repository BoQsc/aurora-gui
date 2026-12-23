#!/usr/bin/env python3
"""Prove live development attaches and restarts controllers without relaunching the host."""
from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time

TOOLS = Path(__file__).resolve().parent
ROOT = TOOLS.parent
sys.path.insert(0, str(TOOLS))
from host_session import AttachedHost, Host
from live_scene_app import (
    LiveWorkflowViolation,
    build_host,
    refuse_if_live_host_running,
    runtime_executable,
    runtime_update_violation,
)


def free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def wait_until(predicate, label: str, timeout: float = 12.0):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        try:
            value = predicate()
            if value:
                return value
        except Exception as error:
            last = error
        time.sleep(0.05)
    raise RuntimeError(f"timed out: {label} ({last})")


def read_json(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def write_json(path: Path, value: dict) -> None:
    temp = path.with_suffix(".tmp")
    temp.write_text(json.dumps(value, indent=2), encoding="utf-8")
    os.replace(temp, path)


def main() -> int:
    current = runtime_executable().resolve()
    assert runtime_update_violation({"executable": str(current)}, current) == ""
    violation = runtime_update_violation(
        {"hostPid": 4242, "executable": str(current.parent.parent / "runtime-old" / current.name)},
        current,
    )
    assert "Live development violation" in violation and "relaunch" in violation.lower(), violation

    temp = Path(tempfile.mkdtemp(prefix="aurora-live-workflow-"))
    host = None
    children: list[subprocess.Popen] = []
    try:
        project = temp
        build = project / "build"
        build.mkdir()
        shutil.copy(ROOT / "samples" / "hello.scene.json", project / "scene.json")
        (project / "app.py").write_text(
            "def restore(host, state):\n"
            "    state['attachCount'] = int(state.get('attachCount', 0)) + 1\n"
            "\n"
            "def handle(host, state, event):\n"
            "    return None\n",
            encoding="utf-8",
        )
        controller_script = project / "run_controller.py"
        controller_script.write_text(
            "import sys\n"
            "from pathlib import Path\n"
            f"sys.path.insert(0, {str(TOOLS)!r})\n"
            "from live_scene_app import LiveWorkflowViolation, main\n"
            "try:\n"
            "    code = main(Path(__file__).resolve().parent)\n"
            "except LiveWorkflowViolation as error:\n"
            "    print(f'LIVE DEVELOPMENT VIOLATION: {error}', file=sys.stderr, flush=True)\n"
            "    raise SystemExit(2)\n"
            "raise SystemExit(code)\n",
            encoding="utf-8",
        )

        port = free_port()
        exe = build_host()
        host = Host(
            project / "scene.json",
            exe=exe,
            watch=True,
            minimized=True,
            extra_args=("--listen", str(port)),
            disposable=True,
        )
        status = host.request("status")
        assert status["renderer"] == "Vulkan", status
        host_pid = int(host.process.pid)
        metadata = {
            "controllerPid": 0,
            "hostPid": host_pid,
            "port": port,
            "executable": str(exe),
            "generation": 1,
            "reloadError": "",
        }
        live_path = build / "live.json"
        write_json(live_path, metadata)

        # Attaching directly never creates, closes, or replaces the host window.
        attached = AttachedHost(port, executable=exe, host_pid=host_pid, timeout=2.0)
        assert attached.request("status")["renderer"] == "Vulkan"
        try:
            attached.close(close_host=True)
            raise AssertionError("AttachedHost.close(close_host=True) did not refuse")
        except LiveWorkflowViolation:
            pass
        attached.close(close_host=False)
        assert host.process.poll() is None
        assert host.request("status")["renderer"] == "Vulkan"

        try:
            refuse_if_live_host_running(build, "contract fixture")
            raise AssertionError("live host guard did not refuse a verification fixture")
        except LiveWorkflowViolation as error:
            assert str(host_pid) in str(error), error
        assert host.process.poll() is None
        assert host.request("status")["renderer"] == "Vulkan"
        host.disposable = False
        try:
            host.close(close_host=True)
            raise AssertionError("non-disposable Host.close was allowed")
        except LiveWorkflowViolation:
            pass
        assert host.process.poll() is None
        assert host.request("status")["renderer"] == "Vulkan"
        host.disposable = True

        def launch_controller() -> subprocess.Popen:
            child = subprocess.Popen(
                [sys.executable, "-B", str(controller_script)],
                cwd=str(project),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            children.append(child)
            return child

        # First controller attaches to the running host.
        first = launch_controller()
        wait_until(
            lambda: read_json(live_path).get("controllerPid") == first.pid
            and read_json(live_path).get("hostPid") == host_pid,
            "first controller attach",
        )
        first.kill()
        first.wait(timeout=5)
        assert host.process.poll() is None, "host died when its controller was stopped"
        assert host.request("status")["renderer"] == "Vulkan"

        # A fresh controller reconnects to the same host PID/window after controller loss.
        second = launch_controller()
        wait_until(
            lambda: read_json(live_path).get("controllerPid") == second.pid
            and read_json(live_path).get("hostPid") == host_pid,
            "second controller attached to same host",
        )
        assert host.process.poll() is None
        second.kill()
        second.wait(timeout=5)
        assert host.process.poll() is None
        assert host.request("status")["renderer"] == "Vulkan"

        # A runtime change while the host is alive must raise, not relaunch the window.
        stale = read_json(live_path)
        stale["executable"] = str(current.parent.parent / "runtime-stale" / current.name)
        write_json(live_path, stale)
        third = launch_controller()
        out, err = third.communicate(timeout=15)
        assert third.returncode == 2, (third.returncode, out, err)
        assert "LIVE DEVELOPMENT VIOLATION" in err and "relaunch" in err.lower(), err
        assert (build / "live-violation.json").is_file()
        assert host.process.poll() is None, "guard relaunched/closed the live host"
        assert host.request("status")["renderer"] == "Vulkan"
        assert read_json(live_path).get("hostPid") == host_pid

        print(
            "PASS live workflow: attach keeps host PID stable; controller kill/restart "
            f"reattached without relaunch (host pid={host_pid}); close buttons/helpers "
            "refuse live hosts; stale runtime raised LiveWorkflowViolation with host untouched"
        )
        return 0
    finally:
        for child in children:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)
        if host is not None:
            try:
                host.close()
            except Exception:
                pass
        shutil.rmtree(temp, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
