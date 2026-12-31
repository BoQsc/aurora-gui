"""Measure CPU of the Aurora OpenCode overlay window thread on the rebuilt app."""
import ctypes
import ctypes.wintypes as wt
import sys
import time

kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
user32 = ctypes.WinDLL("user32", use_last_error=True)

kernel32.OpenThread.restype = wt.HANDLE
user32.GetWindowThreadProcessId.argtypes = [wt.HWND, ctypes.POINTER(wt.DWORD)]
user32.GetClassNameW.argtypes = [wt.HWND, wt.LPWSTR, ctypes.c_int]
user32.GetUpdateRect.argtypes = [wt.HWND, ctypes.POINTER(wt.RECT), wt.BOOL]
user32.EnumWindows.argtypes = [ctypes.c_void_p, wt.LPARAM]


def cpu_ms(tid):
    h = kernel32.OpenThread(0x0040, False, tid)
    if not h:
        return None
    c, e, k, u = wt.FILETIME(), wt.FILETIME(), wt.FILETIME(), wt.FILETIME()
    ok = kernel32.GetThreadTimes(h, ctypes.byref(c), ctypes.byref(e),
                                 ctypes.byref(k), ctypes.byref(u))
    kernel32.CloseHandle(h)
    if not ok:
        return None
    return (((k.dwHighDateTime << 32) | k.dwLowDateTime) +
            ((u.dwHighDateTime << 32) | u.dwLowDateTime)) / 10000.0


def find_windows(pid, want_class):
    found = []

    @ctypes.WINFUNCTYPE(wt.BOOL, wt.HWND, wt.LPARAM)
    def cb(hwnd, lp):
        p = wt.DWORD(0)
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(p))
        if p.value == pid:
            name = ctypes.create_unicode_buffer(256)
            user32.GetClassNameW(hwnd, name, 256)
            if name.value == want_class:
                found.append(hwnd)
        return True

    user32.EnumWindows(ctypes.cast(cb, ctypes.c_void_p), 0)
    return found


def main():
    pid = int(sys.argv[1]) if len(sys.argv) > 1 else None
    seconds = float(sys.argv[2]) if len(sys.argv) > 2 else 3.0
    overlay = find_windows(pid, "AuroraComputerUseCursor")
    if not overlay:
        print("overlay window not found")
        return 2
    hwnd = overlay[0]
    tid = wt.DWORD(0)
    user32.GetWindowThreadProcessId(hwnd, ctypes.byref(tid))
    r = wt.RECT()
    dirty = bool(user32.GetUpdateRect(hwnd, ctypes.byref(r), False))
    t0 = cpu_ms(tid.value)
    p0 = None
    time.sleep(seconds)
    t1 = cpu_ms(tid.value)
    core = (t1 - t0) / (seconds * 1000.0) * 100.0
    print(f"overlay hwnd={hwnd} thread={tid.value} dirty={dirty} "
          f"rect=({r.left},{r.top},{r.right},{r.bottom}) "
          f"cpu={core:.2f}% of one core over {seconds}s")
    return 0 if (not dirty and core < 5.0) else 1


if __name__ == "__main__":
    sys.exit(main())
