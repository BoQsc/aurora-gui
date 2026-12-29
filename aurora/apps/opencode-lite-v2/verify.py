#!/usr/bin/env python3
"""Verify the independent Aurora OpenCode Lite V2 target."""
from __future__ import annotations

import ctypes
from ctypes import wintypes
import json
import os
import re
import shutil
import statistics
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from tools.windows_processes import running_image_at

APP = Path(__file__).resolve().parent
AURORA = APP.parents[1]
DUB = os.environ.get("DUB", "dub")
COMPILER = os.environ.get("DC", "dmd")
PYTHON = sys.executable
EXE = APP / "build" / "aurora-opencode-lite-v2-standalone.exe"
HOST_IMAGE = APP / "build" / "aurora-opencode-lite-v2-host.exe"
CONTROL_PORT = os.environ.get("AURORA_LITE_CONTROL_PORT", "8792")


def run(command: list[object], timeout: int = 1800, *, env=None) -> None:
    printable = " ".join(str(part) for part in command)
    print(f"+ {printable}", flush=True)
    subprocess.run([str(part) for part in command], cwd=APP,
                   check=True, timeout=timeout, env=env)


def verify_workflows() -> None:
    """Run embedded-controller cases against the source under test, even when
    the live development host has an older controller linked into its EXE."""
    def exercise(env=None):
        for name in ("v2_features", "practical_agent", "compact_workflows", "projects",
                     "large_history", "linked_history"):
            run([PYTHON, "-B", f"tests/run_{name}_test.py"], env=env)

    if "AURORA_LITE_TEST_HOST" in os.environ or not running_image_at(HOST_IMAGE):
        exercise()
        return
    # Keep this image disposable. Only the explicit --stage-host action
    # should change which executable the live launcher promotes on restart.
    with tempfile.TemporaryDirectory(dir=APP / "build", prefix="verify-embedded-") as work:
        run([DUB, "build", "--config=host-lite", f"--compiler={COMPILER}", f"--dest={work}"])
        image = Path(work) / "build" / HOST_IMAGE.name
        for module in ("commands", "conversation", "sessions", "settings"):
            shutil.copyfile(APP / "build" / f"{module}.dll", image.with_name(f"{module}.dll"))
        exercise(dict(os.environ, AURORA_LITE_TEST_HOST=str(image)))


def build_conversation_module() -> None:
    run([PYTHON, "-B", "tools/build_conversation_module.py",
         "--out", str(APP / "build" / "conversation.dll")])


def build_sessions_module() -> None:
    run([PYTHON, "-B", "tools/build_sessions_module.py",
         "--out", str(APP / "build" / "sessions.dll")])


def build_commands_module() -> None:
    run([PYTHON, "-B", "tools/build_commands_module.py",
         "--out", str(APP / "build" / "commands.dll")])


def build_settings_module() -> None:
    run([PYTHON, "-B", "tools/build_settings_module.py",
         "--out", str(APP / "build" / "settings.dll")])


LIVE_IMAGES = (
    EXE,
    HOST_IMAGE,
    APP / "build" / "aurora-opencode-lite-v2.exe",
)


def host_running() -> bool:
    return any(running_image_at(path) for path in LIVE_IMAGES)


def live_preflight() -> bool:
    try:
        run([PYTHON, "-B", "tools/live_v2_check.py", "--port", CONTROL_PORT])
        return True
    except subprocess.CalledProcessError:
        print("Start the live host with `python -B tools/run_live.py "
              "--watch` and keep it open, or use `--full` when no Lite host "
              "is running.", file=sys.stderr, flush=True)
        return False


def controller_running() -> bool:
    try:
        result = subprocess.run(
            ["tasklist", "/FI",
             "IMAGENAME eq aurora-opencode-lite-v2-controller.exe",
             "/FO", "CSV", "/NH"],
            capture_output=True, timeout=30)
    except Exception:
        return False
    return b"aurora-opencode-lite-v2-controller.exe" in result.stdout.lower()


def pe_layout(path: Path) -> tuple[int, int, int]:
    data = path.read_bytes()
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    optional = pe + 24
    subsystem = struct.unpack_from("<H", data, optional + 68)[0]
    directory = optional + (112 if struct.unpack_from("<H", data, optional)[0]
                            == 0x20B else 96)
    resource_rva, resource_size = struct.unpack_from("<II", data, directory + 16)
    return subsystem, resource_rva, resource_size


def pe_imports(path: Path) -> list[str]:
    data = path.read_bytes()
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    coff = pe + 4
    count = struct.unpack_from("<H", data, coff + 2)[0]
    optional = pe + 24
    magic = struct.unpack_from("<H", data, optional)[0]
    directory = optional + (112 if magic == 0x20B else 96)
    section_table = optional + (240 if magic == 0x20B else 224)
    import_rva = struct.unpack_from("<I", data, directory + 8)[0]
    if import_rva == 0:
        return []

    sections = []
    for index in range(count):
        entry = section_table + index * 40
        virtual_size, virtual_address, raw_size, raw_pointer = (
            struct.unpack_from("<IIII", data, entry + 8))
        sections.append((virtual_address, virtual_size, raw_pointer, raw_size))

    def rva_offset(rva: int) -> int:
        for virtual_address, virtual_size, raw_pointer, raw_size in sections:
            size = max(virtual_size, raw_size)
            if virtual_address <= rva < virtual_address + size:
                return raw_pointer + rva - virtual_address
        raise ValueError(f"RVA 0x{rva:x} is not in an image section")

    def c_string(rva: int) -> str:
        offset = rva_offset(rva)
        end = data.find(b"\0", offset)
        if end < 0:
            raise ValueError("unterminated import string")
        return data[offset:end].decode("ascii", "replace")

    names: list[str] = []
    descriptor = rva_offset(import_rva)
    while True:
        _, _, _, name_rva, _ = (
            struct.unpack_from("<IIIII", data, descriptor))
        if name_rva == 0:
            break
        names.append(c_string(name_rva).lower())
        descriptor += 20
    return sorted(set(names))


def icon_count(path: Path) -> int:
    shell32 = ctypes.WinDLL("shell32", use_last_error=True)
    shell32.ExtractIconExW.argtypes = [
        ctypes.c_wchar_p, ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p,
        ctypes.c_uint,
    ]
    shell32.ExtractIconExW.restype = ctypes.c_uint
    return shell32.ExtractIconExW(str(path), -1, None, None, 0)


def main_window(pid: int):
    user32 = ctypes.WinDLL("user32", use_last_error=True)
    callback_type = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND,
                                       wintypes.LPARAM)
    user32.EnumWindows.argtypes = [callback_type, ctypes.c_void_p]
    user32.GetWindowThreadProcessId.argtypes = [
        wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
    user32.IsWindowVisible.argtypes = [wintypes.HWND]
    user32.GetWindowTextLengthW.argtypes = [wintypes.HWND]
    user32.GetWindowTextW.argtypes = [
        wintypes.HWND, ctypes.c_wchar_p, ctypes.c_int]
    found = []

    @callback_type
    def callback(hwnd, data):
        window_pid = wintypes.DWORD()
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(window_pid))
        length = user32.GetWindowTextLengthW(hwnd)
        if window_pid.value == pid and user32.IsWindowVisible(hwnd) and length:
            title = ctypes.create_unicode_buffer(length + 1)
            user32.GetWindowTextW(hwnd, title, length + 1)
            if title.value:
                found.append(hwnd)
                return False
        return True

    user32.EnumWindows(callback, None)
    return found[0] if found else None


def warm_startup_ms() -> list[float]:
    values: list[float] = []
    startup_state = tempfile.mkdtemp(prefix="aurora-lite-startup-")
    # One untimed warm-up; then five runs.
    for index in range(6):
        started = time.perf_counter()
        process = subprocess.Popen(
            [str(EXE), "--instance-group", "verify-startup",
             "--embedded-controller", "--no-plugin", "--control-port", "0",
             "--start-minimized", "--no-activate", "--no-single-instance",
             "--allow-termination",
             "--state-dir", startup_state], cwd=APP,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL)
        hwnd = None
        deadline = started + 20
        while time.perf_counter() < deadline and process.poll() is None:
            hwnd = main_window(process.pid)
            if hwnd is not None:
                break
            time.sleep(0.005)
        elapsed = (time.perf_counter() - started) * 1000
        if hwnd is None:
            raise RuntimeError("Lite did not create a titled window")
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=10)
        if index > 0:
            values.append(elapsed)
    return values


def main() -> int:
    source = (APP / "source" / "hostlite.d").read_text(encoding="utf-8")
    if "new GuiWindow" in source or "LiteShell" in source:
        raise RuntimeError("host-lite still constructs its own GUI")
    scene = json.loads((APP / "assets" / "lite.scene.json").read_text(
        encoding="utf-8"))
    def without_tokens(value):
        if isinstance(value, dict):
            return {key: without_tokens(item) for key, item in value.items()
                    if key not in ("design", "themeOverrides")}
        if isinstance(value, list):
            return [without_tokens(item) for item in value]
        return value
    scene_text = json.dumps(without_tokens(scene))
    for required in ("file-menu", "edit-menu", "view-menu", "help-menu",
                     "model-menu", "thinking-toggle", "tools-toggle",
                     "write-toggle", "commands-toggle", "plan-toggle",
                     "tools-hint",
                     "commands-button", "model-filter", "model-meta",
                     "connection-latency", "live-status",
                     "session-list", "lite-search", "workspace-label",
                     "session-title", "session-meta", "connection-title",
                     "connection-hint", "conversation-widget", "lite-input",
                     "lite-send", "app-status", "status-kind", "settings-button",
                     "footer-model", "queue-clear", "approval-text",
                     "approve-write", "deny-write", "undo-confirm",
                     "workspace-menu", "sidebar-toggle", "goal-input",
                     "plan-summary", "approve-plan", "context-meter",
                     "attach-file", "attachment-menu", "composer-more",
                     "projects-panel", "opencode.projects", "opencode.divider",
                     "project-archive", "project-path", "new-session", "rail-divider",
                     "profile-menu", "checkpoint-menu", "update-menu", "rebuild-menu",
                     "goal-bar", "peak-badge", "reminder-input", "time-total",
                     "find-row", "find-input", "find-count", "find-next", "find-previous", "find-close"):
        if required not in scene_text:
            raise RuntimeError(f"host scene is missing {required}")

    design_colors = scene.get("design", {}).get("colors", {})
    required_tokens = {
        "canvas", "panel", "panelRaised", "rail", "text", "muted", "faint",
        "accent", "danger", "success", "userBubble", "codePanel", "planBg",
        "widgetBg",
    }
    missing_tokens = sorted(required_tokens - set(design_colors))
    if missing_tokens:
        raise RuntimeError(
            "Lite design tokens are missing: " + ", ".join(missing_tokens))
    if re.search(r'"(?:background|border|textColor)"\s*:\s*"#', scene_text):
        raise RuntimeError(
            "Lite scene still contains raw #colors; use design tokens")

    live = "--live" in sys.argv
    dev = "--dev" in sys.argv
    full = "--full" in sys.argv
    if sum((live, dev, full)) > 1:
        raise RuntimeError("choose one of --live, --dev, or --full")
    if not (live or dev or full):
        live = True
    if host_running() and full:
        raise RuntimeError(
            "a live Lite host is running; full verification would rebuild "
            "the locked EXE and disturb it. Use `python verify.py` for the "
            "live check, or stop the host at an explicit restart point.")

    if live:
        # Live workflow: validate the running host first, then update the
        # controller DLL and modules, but never rebuild the locked standalone
        # EXE or disturb the running host.
        if not live_preflight():
            return 1
        from tools.live_dev import build_controller
        ok, error = build_controller()
        if not ok:
            raise RuntimeError(error)
        build_conversation_module()
        build_sessions_module()
        build_commands_module()
        build_settings_module()
        run([PYTHON, "-B", "tools/check_no_desktop_automation.py"])
        run([PYTHON, "-B", "tools/live_v2_check.py", "--port", CONTROL_PORT])
        print("Lite live check passed: controller DLL rebuilt and scene "
              "validated; running host untouched.")
        return 0

    if dev:
        # Development must happen against the live host. Refuse to start a
        # minimized test matrix if the live host is absent or already broken.
        if not live_preflight():
            return 1
    run([DUB, "build", "--config=http-smoke", f"--compiler={COMPILER}"])
    run([DUB, "build", "--config=session-smoke", f"--compiler={COMPILER}"])
    run([PYTHON, "-B", "tests/run_http_smoke.py"])
    run([PYTHON, "-B", "tests/run_session_smoke.py"])
    run([PYTHON, "-B", "tests/run_compact_contracts.py"])
    build_conversation_module()
    build_sessions_module()
    build_commands_module()
    build_settings_module()
    if running_image_at(HOST_IMAGE):
        print("live host is using the host image; skipping the host-lite link "
              "(the running executable is locked).", flush=True)
    else:
        run([DUB, "build", "--config=host-lite", f"--compiler={COMPILER}"])
    run([DUB, "build", "--config=plugin", f"--compiler={COMPILER}"])
    if not controller_running():
        run([DUB, "build", "--config=controller", f"--compiler={COMPILER}"])
    else:
        print("controller is running; using the current executable for tests.",
              flush=True)
    run([PYTHON, "-B", "tools/row_layout_test.py"])
    run([PYTHON, "-B", "tests/run_live_dev_targets_test.py"])
    run([PYTHON, "-B", "tests/run_run_live_watch_test.py"])
    run([PYTHON, "-B", "tests/run_verify_guard_test.py"])
    run([PYTHON, "-B", "tests/run_verify_live_check_test.py"])
    verify_workflows()
    run([PYTHON, "-B", "tests/run_enter_submit_test.py"])
    if not dev:
        run([PYTHON, "-B", "tests/run_conversation_live_swap_test.py"])
        run([PYTHON, "-B", "tests/run_sessions_module_test.py"])
        run([PYTHON, "-B", "tests/run_commands_module_test.py"])
        run([PYTHON, "-B", "tests/run_settings_module_test.py"])
        run([PYTHON, "-B", "tests/run_plugin_bridge_test.py"])
        run([PYTHON, "-B", "tests/run_showcase_test.py", "--check-controller", "--check-popups"])
        run([PYTHON, "-B", "tests/run_ui_standards_test.py"])
        run([PYTHON, "-B", "tests/run_visual_standards_test.py"])
    run([DUB, "build", "--config=host-cli", f"--compiler={COMPILER}"])
    run([PYTHON, "-B", "tests/run_cli_control_test.py"])
    run([PYTHON, "-B", "tests/run_controller_supervisor_test.py"])
    run([PYTHON, "-B", "tests/run_external_controller_test.py"])
    run([PYTHON, "-B", "tests/run_external_failure_test.py"])
    run([PYTHON, "-B", "tools/check_no_desktop_automation.py"])
    run([PYTHON, "-B", "tools/check_drag_standards.py"])
    run([PYTHON, "-B", "tests/run_drag_move_test.py"])
    run([PYTHON, "-B", "tests/run_maximize_restore_test.py"])
    run([PYTHON, "-B", "tests/run_frame_trace_test.py"])
    run([PYTHON, "-B", "tests/run_rapid_transition_test.py"])
    run([PYTHON, "-B", "tests/run_presentation_lifecycle_test.py", "--host",
         APP / "build" / "aurora-opencode-lite-v2-host.exe"])
    run([PYTHON, "-B", "tests/run_presentation_backpressure_test.py", "--host",
         APP / "build" / "aurora-opencode-lite-v2-host.exe", "--out",
         APP / "build" / "presentation-backpressure.json"])
    if dev:
        # The live PID/window must still be there after every isolated,
        # minimized test. This is the practical "never close the program" check.
        run([PYTHON, "-B", "tools/live_v2_check.py", "--port", CONTROL_PORT])
        print("Lite dev check passed: live host stayed up across minimized tests.")
        return 0
    run([PYTHON, "-B", "tests/run_single_instance_test.py"])
    run([PYTHON, "-B", "tests/run_run_journal_test.py"])
    run([PYTHON, "-B", "tools/build_standalone.py"])
    verify_portable()
    print("Aurora OpenCode Lite V2 verification passed.")
    return 0


def verify_portable() -> None:
    """Validate the standalone build, package it and exercise the resulting ZIP."""
    module = APP / "build" / "conversation.dll"
    if not module.is_file() or module.stat().st_size < 100000:
        raise RuntimeError("conversation module sidecar is missing")
    sessions = APP / "build" / "sessions.dll"
    if not sessions.is_file() or sessions.stat().st_size < 100000:
        raise RuntimeError("session module sidecar is missing")
    commands = APP / "build" / "commands.dll"
    if not commands.is_file() or commands.stat().st_size < 100000:
        raise RuntimeError("commands module sidecar is missing")
    settings = APP / "build" / "settings.dll"
    if not settings.is_file() or settings.stat().st_size < 100000:
        raise RuntimeError("settings module sidecar is missing")

    size = EXE.stat().st_size
    subsystem, resource_rva, resource_size = pe_layout(EXE)
    imports = pe_imports(EXE)
    icons = icon_count(EXE)
    if size > 8 * 1024 * 1024:
        raise RuntimeError(f"Lite EXE is too large: {size} bytes")
    if subsystem != 2:
        raise RuntimeError(f"Lite EXE subsystem is {subsystem}, expected 2")
    if resource_rva == 0 or resource_size == 0 or icons == 0:
        raise RuntimeError("Lite EXE has no extractable icon resource")
    forbidden = [name for name in imports if name.startswith(
        ("msvcrt", "msvcr", "ucrt", "vcruntime", "api-ms-win-crt"))]
    if forbidden:
        raise RuntimeError("Lite imports a Microsoft CRT: " + ", ".join(forbidden))
    allowed = {"advapi32.dll", "avrt.dll", "gdi32.dll", "kernel32.dll",
               "ole32.dll", "shell32.dll", "user32.dll", "winhttp.dll",
               "winmm.dll", "ws2_32.dll"}
    unexpected = sorted(set(imports) - allowed)
    if unexpected:
        raise RuntimeError("Lite has unexpected imports: " + ", ".join(unexpected))

    run([PYTHON, "-B", "tools/package_lite.py"])
    run([PYTHON, "-B", "tests/run_showcase_test.py", "--check-popups",
         "--package", str(APP / "build" / "Aurora-OpenCode-Lite-windows-x64.zip")])
    startup = warm_startup_ms()
    median = statistics.median(startup)
    # The host plus the reloadable conversation module generation is measured;
    # the window itself is created before the module finishes loading.
    if median > 350.0:
        raise RuntimeError(f"Lite warm startup is {median:.1f} ms, expected <=350")
    print(f"Lite: {size} bytes, subsystem 2, icon 1, imports {', '.join(imports)}")
    print(f"Lite startup: median {median:.1f} ms "
          f"({', '.join(f'{value:.1f}' for value in startup)})")


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except RuntimeError as error:
        print(f"verify failed: {error}", file=sys.stderr)
        raise SystemExit(1)
