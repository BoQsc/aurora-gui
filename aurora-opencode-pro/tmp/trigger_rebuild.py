"""Trigger the documented external rebuild flow for Aurora OpenCode.

1. Copy the running exe to bin/aurora-rebuild-helper-<appPid>.exe.
2. Write the restart-resume note so the relaunched app continues this thread.
3. Write the supervisor handoff file in the current supervisor's log dir.
4. Spawn the detached helper (waits for the app pid to exit, builds, publishes,
   relaunches supervised).
5. Post WM_CLOSE to the app's main window so it saves its checkpoint and exits.
"""
import ctypes
import ctypes.wintypes as wt
import json
import os
import shutil
import subprocess
import sys
import time

kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
user32 = ctypes.WinDLL("user32", use_last_error=True)

APP_PID = int(sys.argv[1])
PKG = r"C:\Users\windows10\Documents\github_repositories\aurora-gui\aurora-opencode-pro"
APP = os.path.join(PKG, "aurora-opencode-pro.exe")
STATE = os.path.join(os.environ["APPDATA"], "Aurora OpenCode")
LOG = os.path.join(STATE, "rebuild.log")
SESSION = sys.argv[2] if len(sys.argv) > 2 else "t-m639343307798569795-84"
REASON = "Apply the computer-use ghost-cursor overlay idle CPU fix"


def canonical_lower(path):
    GENERIC_READ = 0x80000000
    FILE_SHARE_ALL = 0x7
    OPEN_EXISTING = 3
    FILE_FLAG_BACKUP_SEMANTICS = 0x02000000
    INVALID_HANDLE_VALUE = ctypes.c_void_p(-1).value
    kernel32.CreateFileW.restype = wt.HANDLE
    kernel32.CreateFileW.argtypes = [wt.LPCWSTR, wt.DWORD, wt.DWORD, ctypes.c_void_p,
                                     wt.DWORD, wt.DWORD, wt.HANDLE]
    h = kernel32.CreateFileW(path, GENERIC_READ, FILE_SHARE_ALL, None,
                             OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, None)
    if h == INVALID_HANDLE_VALUE:
        return path.lower()
    try:
        buf = ctypes.create_unicode_buffer(32768)
        kernel32.GetFinalPathNameByHandleW.argtypes = [wt.HANDLE, wt.LPWSTR, wt.DWORD, wt.DWORD]
        n = kernel32.GetFinalPathNameByHandleW(h, buf, 32768, 0)
        physical = buf.value
        if n == 0:
            return path.lower()
        if physical.startswith("\\\\?\\UNC\\"):
            physical = "\\\\" + physical[8:]
        elif physical.startswith("\\\\?\\"):
            physical = physical[4:]
        return physical.lower()
    finally:
        kernel32.CloseHandle(h)


def main():
    log_lines = []
    helper = os.path.join(PKG, "bin", f"aurora-rebuild-helper-{APP_PID}.exe")
    if os.path.exists(helper):
        os.remove(helper)
    shutil.copy2(APP, helper)
    log_lines.append(f"staged helper {helper}")

    resume_path = os.path.join(STATE, "restart-resume.json")
    note = {
        "cause": "rebuild",
        "reason": REASON,
        "session": SESSION,
        "turn": "running",
    }
    with open(resume_path, "w", encoding="utf-8", newline="\n") as f:
        json.dump(note, f, indent=2)
        f.write("\n")
    log_lines.append(f"wrote resume note {resume_path}")

    exe_canon = canonical_lower(APP)
    handoff_path = os.path.join(STATE, f"supervisor-handoff-{APP_PID}.json")
    with open(handoff_path, "w", encoding="utf-8", newline="\n") as f:
        json.dump({"exe": exe_canon, "created": int(time.time())}, f,
                  separators=(",", ":"))
    log_lines.append(f"wrote handoff {handoff_path} exe={exe_canon}")

    env = dict(os.environ)
    env.pop("FORGE_PUBLISH_SKIP", None)
    argv = [helper, "--aurora-rebuild-helper", "--exe", APP, "--dir", PKG,
            "--log", LOG, "--pid", str(APP_PID), "--reason", REASON]
    creationflags = 0x00000008 | 0x00000200  # DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP
    proc = subprocess.Popen(argv, stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                            creationflags=creationflags, close_fds=True, env=env)
    log_lines.append(f"spawned helper pid={proc.pid} argv={argv!r}")

    time.sleep(0.5)
    poll = proc.poll()
    log_lines.append(f"helper alive after 0.5s: {poll is None}")

    # Post WM_CLOSE to the app's main window.
    WM_CLOSE = 0x0010
    user32.EnumWindows.argtypes = [ctypes.c_void_p, wt.LPARAM]
    user32.PostMessageW.argtypes = [wt.HWND, wt.UINT, wt.WPARAM, wt.LPARAM]
    user32.GetWindowThreadProcessId.argtypes = [wt.HWND, ctypes.POINTER(wt.DWORD)]
    user32.GetClassNameW.argtypes = [wt.HWND, wt.LPWSTR, ctypes.c_int]
    user32.IsWindowVisible.argtypes = [wt.HWND]
    targets = []

    @ctypes.WINFUNCTYPE(wt.BOOL, wt.HWND, wt.LPARAM)
    def enum_cb(hwnd, lp):
        pid = wt.DWORD(0)
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
        if pid.value == APP_PID and user32.IsWindowVisible(hwnd):
            name = ctypes.create_unicode_buffer(256)
            user32.GetClassNameW(hwnd, name, 256)
            if name.value == "AuroraDSoftwareWindow":
                targets.append(hwnd)
        return True

    user32.EnumWindows(ctypes.cast(enum_cb, ctypes.c_void_p), 0)
    log_lines.append(f"main window targets: {targets!r}")
    for hwnd in targets:
        user32.PostMessageW(hwnd, WM_CLOSE, 0, 0)
        log_lines.append(f"posted WM_CLOSE to {hwnd!r}")

    log_path = os.path.join(PKG, "tmp", "rebuild_trigger.log")
    with open(log_path, "w", encoding="utf-8") as f:
        f.write("\n".join(log_lines) + "\n")
    print("\n".join(log_lines))
    return 0


if __name__ == "__main__":
    sys.exit(main())
