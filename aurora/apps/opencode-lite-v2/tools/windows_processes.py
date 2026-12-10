"""Read-only process-path checks for safe, isolated Windows builds."""
import csv
import ctypes
from ctypes import wintypes
import os
from pathlib import Path
import subprocess


def running_image_at(path: Path) -> bool:
    target = os.path.normcase(str(path.resolve()))
    result = subprocess.run(["tasklist", "/FI", f"IMAGENAME eq {path.name}",
        "/FO", "CSV", "/NH"], capture_output=True, timeout=30)
    if result.returncode:
        raise RuntimeError("could not inspect running images; refusing an unsafe build")
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    kernel.OpenProcess.restype = wintypes.HANDLE
    kernel.QueryFullProcessImageNameW.argtypes = [wintypes.HANDLE, wintypes.DWORD,
        wintypes.LPWSTR, ctypes.POINTER(wintypes.DWORD)]
    kernel.CloseHandle.argtypes = [wintypes.HANDLE]
    for row in csv.reader(result.stdout.decode(errors="replace").splitlines()):
        if len(row) < 2 or row[0].lower() != path.name.lower():
            continue
        handle = kernel.OpenProcess(0x1000, False, int(row[1]))
        if not handle:
            return True  # inaccessible matching image: fail closed
        try:
            buffer = ctypes.create_unicode_buffer(32768)
            size = wintypes.DWORD(len(buffer))
            if not kernel.QueryFullProcessImageNameW(handle, 0, buffer, ctypes.byref(size)):
                return True
            if os.path.normcase(os.path.abspath(buffer.value)) == target:
                return True
        finally:
            kernel.CloseHandle(handle)
    return False
