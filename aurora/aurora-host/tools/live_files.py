"""Stage files next to their destination and tolerate brief Windows reader locks."""
from contextlib import contextmanager
import os
from pathlib import Path
import tempfile
import time


def publish(staged: Path, destination: Path) -> None:
    for attempt in range(20):
        try:
            staged.replace(destination)
            return
        except PermissionError:
            if attempt == 19:
                raise
            time.sleep(.025)


@contextmanager
def staging(destination: Path):
    destination.parent.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".live-") as temp:
        candidate = Path(temp) / destination.name
        yield candidate
        if not candidate.is_file() or candidate.stat().st_size == 0:
            raise RuntimeError(f"No output produced for {destination.name}")
        publish(candidate, destination)


def source_stamp(roots, suffix=".d"):
    """Read directory metadata once per folder, including recursive edits."""
    files = []

    def scan(directory):
        try:
            with os.scandir(directory) as entries:
                for entry in entries:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            scan(entry.path)
                        elif entry.name.endswith(suffix):
                            stat = entry.stat()
                            files.append((entry.path, stat.st_mtime_ns, stat.st_size))
                    except OSError:
                        continue  # atomic save or delete during enumeration
        except OSError:
            return

    for root in roots:
        scan(root)
    return tuple(sorted(files))


@contextmanager
def change_waiter(roots):
    """Wake a polling watcher on Windows directory changes. Always rescan on
    timeout too, including on filesystems without change notifications."""
    if os.name != "nt":
        yield time.sleep
        return

    import ctypes as c
    from ctypes import wintypes as w
    kernel = c.WinDLL("kernel32", use_last_error=True)
    first = kernel.FindFirstChangeNotificationW
    first.argtypes = [w.LPCWSTR, w.BOOL, w.DWORD]
    first.restype = w.HANDLE
    wait_many = kernel.WaitForMultipleObjects
    wait_many.argtypes = [w.DWORD, c.POINTER(w.HANDLE), w.BOOL, w.DWORD]
    wait_many.restype = w.DWORD
    advance = kernel.FindNextChangeNotification
    advance.argtypes = [w.HANDLE]
    close = kernel.FindCloseChangeNotification
    close.argtypes = [w.HANDLE]
    handles = []
    try:
        # File/directory renames, size changes and last writes, recursively.
        for path in dict.fromkeys(roots):
            handle = first(str(path), True, 0x1B)
            if handle not in (None, w.HANDLE(-1).value):
                handles.append(handle)
        array = (w.HANDLE * len(handles))(*handles)
        enabled = 0 < len(handles) <= 64

        def wait(seconds):
            nonlocal enabled
            if not enabled:
                time.sleep(seconds)
                return
            index = wait_many(len(handles), array, False, max(1, round(1000 * seconds)))
            if index < len(handles):
                enabled = bool(advance(handles[index]))
            elif index != 258:  # WAIT_TIMEOUT
                enabled = False

        yield wait
    finally:
        for handle in handles:
            close(handle)
