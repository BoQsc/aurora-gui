"""Isolate the ghost-cursor WM_PAINT loop: hidden layered window, paint in WM_PAINT."""
import ctypes
import ctypes.wintypes as wt
import time

user32 = ctypes.WinDLL("user32", use_last_error=True)
gdi32 = ctypes.WinDLL("gdi32", use_last_error=True)
kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)

WS_POPUP = 0x80000000
WS_EX_LAYERED = 0x00080000
WS_EX_TRANSPARENT = 0x00000020
WS_EX_TOOLWINDOW = 0x00000080
WS_EX_TOPMOST = 0x00000008
WS_EX_NOACTIVATE = 0x08000000
LWA_COLORKEY = 0x1
WM_PAINT = 0x000F
WM_DESTROY = 0x0002
WM_TIMER = 0x0113
COLORKEY = 0x00FF00FF
SW_HIDE = 0
SW_SHOWNOACTIVATE = 4

LRESULT = ctypes.c_ssize_t
WNDPROC = ctypes.WINFUNCTYPE(LRESULT, wt.HWND, wt.UINT, wt.WPARAM, wt.LPARAM)


class WNDCLASSEXW(ctypes.Structure):
    _fields_ = [
        ("cbSize", wt.UINT), ("style", wt.UINT), ("lpfnWndProc", WNDPROC),
        ("cbClsExtra", ctypes.c_int), ("cbWndExtra", ctypes.c_int),
        ("hInstance", wt.HINSTANCE), ("hIcon", wt.HICON), ("hCursor", wt.HANDLE),
        ("hbrBackground", wt.HBRUSH), ("lpszMenuName", wt.LPCWSTR),
        ("lpszClassName", wt.LPCWSTR), ("hIconSm", wt.HICON),
    ]


class PAINTSTRUCT(ctypes.Structure):
    _fields_ = [
        ("hdc", wt.HDC), ("fErase", wt.BOOL), ("rcPaint", wt.RECT),
        ("fRestore", wt.BOOL), ("fIncUpdate", wt.BOOL),
        ("rgbReserved", ctypes.c_byte * 32),
    ]


user32.BeginPaint.argtypes = [wt.HWND, ctypes.POINTER(PAINTSTRUCT)]
user32.BeginPaint.restype = wt.HDC
user32.EndPaint.argtypes = [wt.HWND, ctypes.POINTER(PAINTSTRUCT)]
user32.GetDC.argtypes = [wt.HWND]
user32.GetDC.restype = wt.HDC
user32.ReleaseDC.argtypes = [wt.HWND, wt.HDC]
user32.LoadCursorW.argtypes = [wt.HINSTANCE, ctypes.c_void_p]
user32.LoadCursorW.restype = wt.HANDLE
user32.FillRect.argtypes = [wt.HDC, ctypes.POINTER(wt.RECT), wt.HBRUSH]
user32.DrawIconEx.argtypes = [wt.HDC, ctypes.c_int, ctypes.c_int, wt.HANDLE,
                              ctypes.c_int, ctypes.c_int, wt.UINT, wt.HBRUSH,
                              wt.UINT]
user32.ValidateRect.argtypes = [wt.HWND, ctypes.POINTER(wt.RECT)]
user32.ShowWindow.argtypes = [wt.HWND, ctypes.c_int]
user32.SetTimer.argtypes = [wt.HWND, ctypes.c_size_t, wt.UINT, ctypes.c_void_p]
user32.SetTimer.restype = ctypes.c_size_t
user32.RegisterClassExW.argtypes = [ctypes.POINTER(WNDCLASSEXW)]
user32.RegisterClassExW.restype = wt.USHORT
user32.CreateWindowExW.argtypes = [wt.DWORD, wt.LPCWSTR, wt.LPCWSTR, wt.DWORD,
                                   ctypes.c_int, ctypes.c_int, ctypes.c_int,
                                   ctypes.c_int, wt.HWND, wt.HANDLE,
                                   wt.HINSTANCE, wt.LPVOID]
user32.CreateWindowExW.restype = wt.HWND
user32.DefWindowProcW.argtypes = [wt.HWND, wt.UINT, wt.WPARAM, wt.LPARAM]
user32.DefWindowProcW.restype = LRESULT
user32.DestroyWindow.argtypes = [wt.HWND]
user32.PostQuitMessage.argtypes = [ctypes.c_int]
user32.SetLayeredWindowAttributes.argtypes = [wt.HWND, wt.DWORD, ctypes.c_ubyte,
                                              wt.DWORD]
user32.GetMessageW.argtypes = [ctypes.POINTER(wt.MSG), wt.HWND, wt.UINT, wt.UINT]
user32.PeekMessageW.argtypes = [ctypes.POINTER(wt.MSG), wt.HWND, wt.UINT,
                                wt.UINT, wt.UINT]
user32.TranslateMessage.argtypes = [ctypes.POINTER(wt.MSG)]
user32.DispatchMessageW.argtypes = [ctypes.POINTER(wt.MSG)]
user32.DispatchMessageW.restype = LRESULT
user32.GetClassLongPtrW = None
kernel32.GetModuleHandleW.argtypes = [wt.LPCWSTR]
kernel32.GetModuleHandleW.restype = wt.HMODULE
gdi32.CreateSolidBrush.argtypes = [wt.DWORD]
gdi32.CreateSolidBrush.restype = wt.HBRUSH
gdi32.DeleteObject.argtypes = [wt.HANDLE]


def run(variant, state, seconds=1.5):
    paints = [0]
    msg = wt.MSG()
    name = f"AuroraRepro_{variant}_{state.replace('-', '_')}_{int(time.time()*1000)%100000}"

    def wndproc(hwnd, msg_id, wp, lp):
        if msg_id == WM_PAINT:
            if variant == "validate":
                dc = user32.GetDC(hwnd)
                if dc:
                    r = wt.RECT(0, 0, 32, 32)
                    br = gdi32.CreateSolidBrush(COLORKEY)
                    user32.FillRect(dc, ctypes.byref(r), br)
                    gdi32.DeleteObject(br)
                    cur = user32.LoadCursorW(None, ctypes.c_void_p(32512))
                    user32.DrawIconEx(dc, 0, 0, cur, 32, 32, 0, None, 3)
                    user32.ReleaseDC(hwnd, dc)
                paints[0] += 1
                user32.ValidateRect(hwnd, None)
            else:
                ps = PAINTSTRUCT()
                dc = user32.BeginPaint(hwnd, ctypes.byref(ps))
                if dc:
                    r = wt.RECT(0, 0, 32, 32)
                    br = gdi32.CreateSolidBrush(COLORKEY)
                    user32.FillRect(dc, ctypes.byref(r), br)
                    gdi32.DeleteObject(br)
                    cur = user32.LoadCursorW(None, ctypes.c_void_p(32512))
                    user32.DrawIconEx(dc, 0, 0, cur, 32, 32, 0, None, 3)
                user32.EndPaint(hwnd, ctypes.byref(ps))
                paints[0] += 1
            return 0
        if msg_id == WM_DESTROY:
            user32.PostQuitMessage(0)
            return 0
        return user32.DefWindowProcW(hwnd, msg_id, wp, lp)

    proc = WNDPROC(wndproc)
    wc = WNDCLASSEXW()
    wc.cbSize = ctypes.sizeof(WNDCLASSEXW)
    wc.lpfnWndProc = proc
    wc.hInstance = kernel32.GetModuleHandleW(None)
    wc.lpszClassName = name
    if not user32.RegisterClassExW(ctypes.byref(wc)):
        raise OSError(f"RegisterClassEx failed {ctypes.get_last_error()}")
    ex = WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE
    style = WS_POPUP | (0x10000000 if state == "visible" else 0)
    hwnd = user32.CreateWindowExW(ex, name, "Aurora", style, 0, 0, 32, 32,
                                  None, None, wc.hInstance, None)
    if not hwnd:
        raise OSError(f"CreateWindowEx failed {ctypes.get_last_error()}")
    user32.SetLayeredWindowAttributes(hwnd, COLORKEY, 0, LWA_COLORKEY)
    user32.SetTimer(hwnd, 1, 200, None)
    user32.PeekMessageW(ctypes.byref(msg), None, 0, 0, 0)
    if state == "shown-then-hidden":
        user32.ShowWindow(hwnd, SW_SHOWNOACTIVATE)
        end = time.time() + 0.05
        while time.time() < end:
            if user32.PeekMessageW(ctypes.byref(msg), None, 0, 0, 1) > 0:
                user32.TranslateMessage(ctypes.byref(msg))
                user32.DispatchMessageW(ctypes.byref(msg))
        user32.ShowWindow(hwnd, SW_HIDE)
    paints[0] = 0
    h = kernel32.GetCurrentThread()
    k0, u0, c0, e0 = wt.FILETIME(), wt.FILETIME(), wt.FILETIME(), wt.FILETIME()
    kernel32.GetThreadTimes(h, ctypes.byref(c0), ctypes.byref(e0),
                            ctypes.byref(k0), ctypes.byref(u0))
    cpu0 = (((k0.dwHighDateTime << 32) | k0.dwLowDateTime) +
            ((u0.dwHighDateTime << 32) | u0.dwLowDateTime))
    start = time.time()
    spins = 0
    while time.time() - start < seconds:
        got = user32.GetMessageW(ctypes.byref(msg), None, 0, 0)
        if got <= 0:
            break
        user32.TranslateMessage(ctypes.byref(msg))
        user32.DispatchMessageW(ctypes.byref(msg))
        spins += 1
        if spins > 2000000:
            break
    rate = paints[0] / seconds
    spins_rate = spins / seconds
    k, u, c, e = wt.FILETIME(), wt.FILETIME(), wt.FILETIME(), wt.FILETIME()
    kernel32.GetThreadTimes(h, ctypes.byref(c), ctypes.byref(e),
                            ctypes.byref(k), ctypes.byref(u))
    cpu = (((k.dwHighDateTime << 32) | k.dwLowDateTime) +
           ((u.dwHighDateTime << 32) | u.dwLowDateTime))
    cpu_delta_ms = (cpu - cpu0) / 10000.0
    user32.DestroyWindow(hwnd)
    user32.PostQuitMessage(0)
    while user32.GetMessageW(ctypes.byref(msg), None, 0, 0) > 0:
        user32.TranslateMessage(ctypes.byref(msg))
        user32.DispatchMessageW(ctypes.byref(msg))
    return rate, spins_rate, cpu_delta_ms


for variant in ("validate", "beginpaint"):
    for state in ("hidden", "shown-then-hidden", "visible"):
        rate, spin_rate, cpu_ms = run(variant, state)
        print(f"variant={variant:10s} state={state:18s} paints/s={rate:10.0f} msgs/s={spin_rate:10.0f} cpu_s={cpu_ms/1000:.2f}")
