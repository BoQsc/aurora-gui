"""Read-only UI thread stack sampler for aurora-opencode-pro.

Suspends the busiest thread of the target process briefly, reads RIP,
resumes it, and resolves the address with dbghelp against the shipped PDB.
"""
import ctypes
import ctypes.wintypes as wt
import sys
import time
import collections

kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
psapi = ctypes.WinDLL("psapi", use_last_error=True)
dbghelp = ctypes.WinDLL("dbghelp", use_last_error=True)

TH32CS_SNAPTHREAD = 0x4
THREAD_SUSPEND_RESUME = 0x0002
THREAD_GET_CONTEXT = 0x0008
THREAD_QUERY_INFORMATION = 0x0040
PROCESS_QUERY_INFORMATION = 0x0400
PROCESS_VM_READ = 0x0010
CONTEXT_CONTROL = 0x00100001
CONTEXT_INTEGER = 0x00100002


class THREADENTRY32(ctypes.Structure):
    _fields_ = [
        ("dwSize", wt.DWORD),
        ("cntUsage", wt.DWORD),
        ("th32ThreadID", wt.DWORD),
        ("th32OwnerProcessID", wt.DWORD),
        ("tpBasePri", wt.LONG),
        ("tpDeltaPri", wt.LONG),
        ("dwFlags", wt.DWORD),
    ]


class MODULEINFO(ctypes.Structure):
    _fields_ = [
        ("lpBaseOfDll", ctypes.c_void_p),
        ("SizeOfImage", wt.DWORD),
        ("EntryPoint", ctypes.c_void_p),
    ]


class SYMBOL_INFOW(ctypes.Structure):
    _fields_ = [
        ("SizeOfStruct", wt.ULONG),
        ("TypeIndex", wt.ULONG),
        ("Reserved", ctypes.c_ulonglong * 2),
        ("Index", wt.ULONG),
        ("Size", wt.ULONG),
        ("ModBase", ctypes.c_ulonglong),
        ("Flags", wt.ULONG),
        ("Value", ctypes.c_ulonglong),
        ("Address", ctypes.c_ulonglong),
        ("Register", wt.ULONG),
        ("Scope", wt.ULONG),
        ("Tag", wt.ULONG),
        ("NameLen", wt.ULONG),
        ("MaxNameLen", wt.ULONG),
        ("Name", wt.WCHAR * 260),
    ]


kernel32.CreateToolhelp32Snapshot.restype = wt.HANDLE
kernel32.OpenThread.restype = wt.HANDLE
kernel32.OpenProcess.restype = wt.HANDLE
kernel32.SuspendThread.restype = wt.DWORD
kernel32.ResumeThread.restype = wt.DWORD
psapi.EnumProcessModules.argtypes = [wt.HANDLE, ctypes.POINTER(ctypes.c_void_p),
                                     wt.DWORD, ctypes.POINTER(wt.DWORD)]
psapi.GetModuleInformation.argtypes = [wt.HANDLE, ctypes.c_void_p,
                                       ctypes.POINTER(MODULEINFO), wt.DWORD]
psapi.GetModuleBaseNameW.argtypes = [wt.HANDLE, ctypes.c_void_p,
                                     wt.LPWSTR, wt.DWORD]
dbghelp.SymInitializeW.argtypes = [wt.HANDLE, wt.LPCWSTR, wt.BOOL]
dbghelp.SymFromAddrW.argtypes = [wt.HANDLE, ctypes.c_ulonglong,
                                 ctypes.POINTER(ctypes.c_ulonglong),
                                 ctypes.c_void_p]
dbghelp.SymSetOptions.argtypes = [wt.DWORD]


def thread_ids(pid):
    snap = kernel32.CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0)
    if snap in (None, wt.HANDLE(-1).value):
        return []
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
    creation, exit_, kernel, user = wt.FILETIME(), wt.FILETIME(), wt.FILETIME(), wt.FILETIME()
    ok = kernel32.GetThreadTimes(h, ctypes.byref(creation), ctypes.byref(exit_),
                                 ctypes.byref(kernel), ctypes.byref(user))
    kernel32.CloseHandle(h)
    if not ok:
        return None
    k = (kernel.dwHighDateTime << 32) | kernel.dwLowDateTime
    u = (user.dwHighDateTime << 32) | user.dwLowDateTime
    return (k + u) / 10000.0


def busiest_thread(pid, seconds=1.0):
    before = {tid: thread_cpu_ms(tid) for tid in thread_ids(pid)}
    time.sleep(seconds)
    after = {tid: thread_cpu_ms(tid) for tid in thread_ids(pid)}
    best, best_delta = None, -1.0
    for tid, now in after.items():
        prev = before.get(tid)
        if prev is None or now is None:
            continue
        delta = now - prev
        if delta > best_delta:
            best, best_delta = tid, delta
    return best, best_delta / (seconds * 1000.0)


def read_rip(tid):
    h = kernel32.OpenThread(THREAD_SUSPEND_RESUME | THREAD_GET_CONTEXT, False, tid)
    if not h:
        return None
    try:
        if kernel32.SuspendThread(h) == 0xFFFFFFFF:
            return None
        try:
            # 16-byte aligned CONTEXT buffer
            raw = ctypes.create_string_buffer(1232 + 16)
            addr = ctypes.addressof(raw)
            aligned = (addr + 15) & ~15
            ctypes.memset(aligned, 0, 1232)
            ctypes.c_uint32.from_address(aligned + 0x30).value = CONTEXT_CONTROL | CONTEXT_INTEGER
            ok = kernel32.GetThreadContext(h, ctypes.c_void_p(aligned))
            if not ok:
                return None
            rip = ctypes.c_uint64.from_address(aligned + 0xF8).value
            rsp = ctypes.c_uint64.from_address(aligned + 0x98).value
            return rip, rsp
        finally:
            kernel32.ResumeThread(h)
    finally:
        kernel32.CloseHandle(h)


def main():
    pid = int(sys.argv[1])
    tries = int(sys.argv[2]) if len(sys.argv) > 2 else 40
    hproc = kernel32.OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, False, pid)
    if not hproc:
        print("cannot open process", ctypes.get_last_error())
        return 1
    dbghelp.SymSetOptions(0x10 | 0x2 | 0x4)  # LOAD_LINES|UNDNAME|DEFERRED_LOADS
    if not dbghelp.SymInitializeW(hproc, None, True):
        print("SymInitialize failed", ctypes.get_last_error())
        return 1
    tid, frac = busiest_thread(pid)
    print(f"busiest thread {tid}: {frac*100:.1f}% of a core")
    mods = (ctypes.c_void_p * 1024)()
    needed = wt.DWORD()
    if not psapi.EnumProcessModules(hproc, mods, ctypes.sizeof(mods), ctypes.byref(needed)):
        print("EnumProcessModules failed")
        return 1
    count = needed.value // ctypes.sizeof(ctypes.c_void_p)
    modules = []
    for i in range(count):
        info = MODULEINFO()
        if not psapi.GetModuleInformation(hproc, mods[i], ctypes.byref(info), ctypes.sizeof(info)):
            continue
        name = ctypes.create_unicode_buffer(260)
        psapi.GetModuleBaseNameW(hproc, mods[i], name, 260)
        modules.append((int(info.lpBaseOfDll), int(info.lpBaseOfDll) + info.SizeOfImage, name.value))
    counts = collections.Counter()
    samples = []
    for _ in range(tries):
        got = read_rip(tid)
        if not got:
            continue
        rip, rsp = got
        mod_name = "?"
        rva = rip
        for lo, hi, nm in modules:
            if lo <= rip < hi:
                mod_name = nm
                rva = rip - lo
                break
        sym_buf = ctypes.create_string_buffer(ctypes.sizeof(SYMBOL_INFOW) + 512)
        sym = ctypes.cast(sym_buf, ctypes.POINTER(SYMBOL_INFOW))
        sym.contents.SizeOfStruct = ctypes.sizeof(SYMBOL_INFOW)
        sym.contents.MaxNameLen = 256
        disp = ctypes.c_ulonglong()
        resolved = None
        if dbghelp.SymFromAddrW(hproc, rip, ctypes.byref(disp), ctypes.c_void_p(ctypes.addressof(sym_buf))):
            resolved = f"{sym.contents.Name}+0x{disp.value:x}"
        key = f"{mod_name}!{resolved or hex(rva)}"
        counts[key] += 1
        samples.append(key)
        time.sleep(0.01)
    print("samples:", len(samples))
    for key, n in counts.most_common(25):
        print(f"{n:4d}  {key}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
