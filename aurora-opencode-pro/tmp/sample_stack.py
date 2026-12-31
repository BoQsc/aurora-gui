"""Read-only sampler: capture RIP + scan stack for exe return addresses."""
import ctypes
import ctypes.wintypes as wt
import sys
import time
import collections

kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
psapi = ctypes.WinDLL("psapi", use_last_error=True)
dbghelp = ctypes.WinDLL("dbghelp", use_last_error=True)

TH32CS_SNAPTHREAD = 0x4
THREAD_QUERY_INFORMATION = 0x0040
PROCESS_QUERY_INFORMATION = 0x0400
PROCESS_VM_READ = 0x0010


class THREADENTRY32(ctypes.Structure):
    _fields_ = [
        ("dwSize", wt.DWORD), ("cntUsage", wt.DWORD),
        ("th32ThreadID", wt.DWORD), ("th32OwnerProcessID", wt.DWORD),
        ("tpBasePri", wt.LONG), ("tpDeltaPri", wt.LONG), ("dwFlags", wt.DWORD),
    ]


class MODULEINFO(ctypes.Structure):
    _fields_ = [
        ("lpBaseOfDll", ctypes.c_void_p), ("SizeOfImage", wt.DWORD),
        ("EntryPoint", ctypes.c_void_p),
    ]


class SYMBOL_INFOW(ctypes.Structure):
    _fields_ = [
        ("SizeOfStruct", wt.ULONG), ("TypeIndex", wt.ULONG),
        ("Reserved", ctypes.c_ulonglong * 2), ("Index", wt.ULONG),
        ("Size", wt.ULONG), ("ModBase", ctypes.c_ulonglong),
        ("Flags", wt.ULONG), ("Value", ctypes.c_ulonglong),
        ("Address", ctypes.c_ulonglong), ("Register", wt.ULONG),
        ("Scope", wt.ULONG), ("Tag", wt.ULONG), ("NameLen", wt.ULONG),
        ("MaxNameLen", wt.ULONG), ("Name", wt.WCHAR * 512),
    ]


kernel32.CreateToolhelp32Snapshot.restype = wt.HANDLE
kernel32.OpenThread.restype = wt.HANDLE
kernel32.OpenProcess.restype = wt.HANDLE
psapi.EnumProcessModules.argtypes = [wt.HANDLE, ctypes.POINTER(ctypes.c_void_p),
                                     wt.DWORD, ctypes.POINTER(wt.DWORD)]
psapi.GetModuleInformation.argtypes = [wt.HANDLE, ctypes.c_void_p,
                                       ctypes.POINTER(MODULEINFO), wt.DWORD]
psapi.GetModuleBaseNameW.argtypes = [wt.HANDLE, ctypes.c_void_p,
                                     wt.LPWSTR, wt.DWORD]
dbghelp.SymInitializeW.argtypes = [wt.HANDLE, wt.LPCWSTR, wt.BOOL]
dbghelp.SymSetOptions.argtypes = [wt.DWORD]
kernel32.ReadProcessMemory.argtypes = [wt.HANDLE, ctypes.c_void_p, ctypes.c_void_p,
                                       ctypes.c_size_t, ctypes.POINTER(ctypes.c_size_t)]


def thread_ids(pid):
    snap = kernel32.CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0)
    entry = THREADENTRY32()
    entry.dwSize = ctypes.sizeof(THREADENTRY32)
    out = []
    ok = kernel32.Thread32First(snap, ctypes.byref(entry))
    while ok:
        if entry.th32OwnerProcessID == pid:
            out.append(entry.th32ThreadID)
        ok = kernel32.Thread32Next(snap, ctypes.byref(entry))
    kernel32.CloseHandle(snap)
    return out


def thread_cpu_ms(tid):
    h = kernel32.OpenThread(THREAD_QUERY_INFORMATION, False, tid)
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


def busiest_thread(pid, seconds=1.0):
    before = {t: thread_cpu_ms(t) for t in thread_ids(pid)}
    time.sleep(seconds)
    after = {t: thread_cpu_ms(t) for t in thread_ids(pid)}
    best, delta = None, -1.0
    for t, now in after.items():
        prev = before.get(t)
        if prev is None or now is None:
            continue
        d = now - prev
        if d > delta:
            best, delta = t, d
    return best, delta / (seconds * 1000.0)


def read_rip(tid):
    h = kernel32.OpenThread(0x0002 | 0x0008, False, tid)
    if not h:
        return None
    try:
        if kernel32.SuspendThread(h) == 0xFFFFFFFF:
            return None
        try:
            raw = ctypes.create_string_buffer(1232 + 16)
            aligned = (ctypes.addressof(raw) + 15) & ~15
            ctypes.memset(aligned, 0, 1232)
            ctypes.c_uint32.from_address(aligned + 0x30).value = 0x00100003
            if not kernel32.GetThreadContext(h, ctypes.c_void_p(aligned)):
                return None
            rip = ctypes.c_uint64.from_address(aligned + 0xF8).value
            rsp = ctypes.c_uint64.from_address(aligned + 0x98).value
            return rip, rsp
        finally:
            kernel32.ResumeThread(h)
    finally:
        kernel32.CloseHandle(h)


_sym_slots = {}


def resolve(hproc, addr):
    if addr in _sym_slots:
        return _sym_slots[addr]
    buf = ctypes.create_string_buffer(ctypes.sizeof(SYMBOL_INFOW) + 1024)
    sym = ctypes.cast(buf, ctypes.POINTER(SYMBOL_INFOW))
    sym.contents.SizeOfStruct = ctypes.sizeof(SYMBOL_INFOW)
    sym.contents.MaxNameLen = 500
    disp = ctypes.c_ulonglong()
    if dbghelp.SymFromAddrW(hproc, addr, ctypes.byref(disp),
                            ctypes.c_void_p(ctypes.addressof(buf))):
        name = f"{sym.contents.Name}+0x{disp.value:x}"
    else:
        name = None
    _sym_slots[addr] = name
    return name


def main():
    pid = int(sys.argv[1])
    tries = int(sys.argv[2]) if len(sys.argv) > 2 else 40
    hproc = kernel32.OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, False, pid)
    if not hproc:
        print("cannot open process", ctypes.get_last_error())
        return 1
    dbghelp.SymSetOptions(0x10 | 0x2 | 0x4)
    if not dbghelp.SymInitializeW(hproc, None, True):
        print("SymInitialize failed", ctypes.get_last_error())
        return 1
    tid, frac = busiest_thread(pid)
    print(f"busiest thread {tid}: {frac*100:.1f}% of a core")

    mods = (ctypes.c_void_p * 1024)()
    needed = wt.DWORD()
    psapi.EnumProcessModules(hproc, mods, ctypes.sizeof(mods), ctypes.byref(needed))
    exe_ranges = []
    for i in range(needed.value // ctypes.sizeof(ctypes.c_void_p)):
        info = MODULEINFO()
        if not psapi.GetModuleInformation(hproc, mods[i], ctypes.byref(info),
                                          ctypes.sizeof(info)):
            continue
        name = ctypes.create_unicode_buffer(260)
        psapi.GetModuleBaseNameW(hproc, mods[i], name, 260)
        if name.value.lower().startswith("aurora-opencode-pro"):
            exe_ranges.append((int(info.lpBaseOfDll),
                               int(info.lpBaseOfDll) + info.SizeOfImage))
    print("exe ranges:", [(hex(a), hex(b)) for a, b in exe_ranges])

    in_stack = collections.Counter()
    exact = collections.Counter()
    examples = []
    stack_buf = ctypes.create_string_buffer(0x4000)
    for n in range(tries):
        got = read_rip(tid)
        if not got:
            continue
        rip, rsp = got
        rsp &= ~7
        read = ctypes.c_size_t()
        kernel32.ReadProcessMemory(hproc, ctypes.c_void_p(rsp),
                                   stack_buf, 0x4000, ctypes.byref(read))
        raw = stack_buf.raw[:read.value]
        found = []
        for off in range(0, len(raw) - 7, 8):
            val = int.from_bytes(raw[off:off + 8], "little")
            for lo, hi in exe_ranges:
                if lo <= val < hi:
                    nm = resolve(hproc, val)
                    if nm and not nm.startswith("??"):
                        found.append(nm)
                        break
        seen = set()
        for nm in found:
            base = nm.split("+")[0]
            if base not in seen:
                seen.add(base)
                in_stack[base] += 1
        exact[found[0] if found else "(no exe frame)"] += 1
        if len(examples) < 6 and found:
            examples.append(found[:12])
        time.sleep(0.01)
    print("top exe frames anywhere on stack (samples containing):")
    for k, v in in_stack.most_common(25):
        print(f"{v:4d}  {k}")
    print("top innermost exe frame:")
    for k, v in exact.most_common(15):
        print(f"{v:4d}  {k}")
    print("examples:")
    for e in examples:
        print("  " + " <- ".join(e))
    return 0


if __name__ == "__main__":
    sys.exit(main())
