"""Native desktop pixels plus DXGI's missed-update accounting.

Capture only desktop updates, without inventing frames across idle periods.
AccumulatedFrames reports updates missed while the previous frame was held.
All image encoding happens after capture has stopped.
"""
from __future__ import annotations

import ctypes as C
from ctypes import wintypes as W
from pathlib import Path
import subprocess
import threading
import time
import uuid
import zlib

from PIL import Image


class GUID(C.Structure):
    _fields_ = [("data", C.c_ubyte * 16)]

    @classmethod
    def of(cls, value):
        return cls((C.c_ubyte * 16).from_buffer_copy(uuid.UUID(value).bytes_le))


def method(pointer, index, result, *args):
    table = C.cast(pointer, C.POINTER(C.POINTER(C.c_void_p))).contents
    return C.WINFUNCTYPE(result, C.c_void_p, *args)(table[index])


def checked(result, operation):
    if result < 0:
        raise RuntimeError(f"{operation}: HRESULT 0x{result & 0xffffffff:08x}")


def query(pointer, iid):
    result = C.c_void_p()
    guid = GUID.of(iid)
    checked(method(pointer, 0, C.c_long, C.POINTER(GUID), C.POINTER(C.c_void_p))(
        pointer, C.byref(guid), C.byref(result)), "QueryInterface")
    return result


def release(pointer):
    if pointer:
        method(pointer, 2, C.c_ulong)(pointer)


class SampleDesc(C.Structure):
    _fields_ = [("count", W.UINT), ("quality", W.UINT)]


class TextureDesc(C.Structure):
    _fields_ = [("width", W.UINT), ("height", W.UINT), ("mips", W.UINT),
        ("array", W.UINT), ("format", W.UINT), ("sample", SampleDesc),
        ("usage", W.UINT), ("bind", W.UINT), ("cpu", W.UINT), ("misc", W.UINT)]


class Mapped(C.Structure):
    _fields_ = [("data", C.c_void_p), ("pitch", W.UINT), ("depth", W.UINT)]


class PointerPosition(C.Structure):
    _fields_ = [("position", W.POINT), ("visible", W.BOOL)]


class FrameInfo(C.Structure):
    _fields_ = [("present", C.c_longlong), ("mouse", C.c_longlong),
        ("accumulated", W.UINT), ("coalesced", W.BOOL), ("protected", W.BOOL),
        ("pointer", PointerPosition), ("metadata", W.UINT), ("shape", W.UINT)]


class DesktopDuplication:
    def __init__(self):
        self.ready, self.stop = threading.Event(), threading.Event()
        self.error = None
        self.samples, self.images = [], []
        self.thread = threading.Thread(target=self.capture)
        self.width = self.height = 0

    def capture(self):
        owned = []
        device, context = C.c_void_p(), C.c_void_p()
        try:
            kernel = C.WinDLL("kernel32")
            kernel.GetCurrentThread.restype = C.c_void_p
            kernel.GetCurrentProcess.restype = C.c_void_p
            kernel.SetPriorityClass.argtypes = [C.c_void_p, W.DWORD]
            kernel.SetPriorityClass(kernel.GetCurrentProcess(), 0x80)
            kernel.SetThreadPriority.argtypes = [C.c_void_p, C.c_int]
            kernel.SetThreadPriority(kernel.GetCurrentThread(), 2)
            d3d = C.WinDLL("d3d11")
            d3d.D3D11CreateDevice.argtypes = [C.c_void_p, W.UINT, C.c_void_p, W.UINT,
                C.c_void_p, W.UINT, W.UINT, C.POINTER(C.c_void_p), C.POINTER(W.UINT),
                C.POINTER(C.c_void_p)]
            level = W.UINT()
            checked(d3d.D3D11CreateDevice(None, 1, None, 0x20, None, 0, 7,
                C.byref(device), C.byref(level), C.byref(context)), "D3D11CreateDevice")
            owned += [device, context]
            dxgi = query(device, "54ec77fa-1377-44e6-8c32-88fd5f44c84c")
            owned.append(dxgi)
            adapter = C.c_void_p()
            checked(method(dxgi, 7, C.c_long, C.POINTER(C.c_void_p))(
                dxgi, C.byref(adapter)), "GetAdapter")
            owned.append(adapter)
            output = C.c_void_p()
            checked(method(adapter, 7, C.c_long, W.UINT, C.POINTER(C.c_void_p))(
                adapter, 0, C.byref(output)), "EnumOutputs")
            owned.append(output)
            output1 = query(output, "00cddea8-939b-4b83-a340-a685226666cc")
            owned.append(output1)
            user = C.WinDLL("user32")
            buffer_width, buffer_height = user.GetSystemMetrics(0), user.GetSystemMetrics(1)
            buffers = []
            # Touch storage before starting duplication, so the first held
            # desktop frame never pays for allocation or demand-zero faults.
            for _ in range(128):
                buffer = C.create_string_buffer(buffer_width * buffer_height * 4)
                C.memset(buffer, 0, C.sizeof(buffer))
                buffers.append(buffer)
            duplication = C.c_void_p()
            checked(method(output1, 22, C.c_long, C.c_void_p, C.POINTER(C.c_void_p))(
                output1, device, C.byref(duplication)), "DuplicateOutput")
            owned.append(duplication)
            acquire = method(duplication, 8, C.c_long, W.UINT,
                C.POINTER(FrameInfo), C.POINTER(C.c_void_p))
            end_frame = method(duplication, 14, C.c_long)
            copy = method(context, 47, None, C.c_void_p, C.c_void_p)
            map_texture = method(context, 14, C.c_long, C.c_void_p, W.UINT, W.UINT,
                W.UINT, C.POINTER(Mapped))
            unmap = method(context, 15, None, C.c_void_p, W.UINT)
            frequency = C.c_longlong()
            C.windll.kernel32.QueryPerformanceFrequency(C.byref(frequency))
            self.frequency = frequency.value
            staging = []
            pending = []

            def save_pending(item, wait=False):
                texture, info = item
                mapped = Mapped()
                result = map_texture(context, texture, 0, 1,
                    0 if wait else 0x100000, C.byref(mapped))
                if result & 0xffffffff == 0x887a000a:
                    return False
                checked(result, "Map")
                try:
                    if mapped.pitch == self.width * 4:
                        if len(self.samples) >= len(buffers):
                            raise RuntimeError("native capture buffer exhausted; no frames were discarded")
                        raw = buffers[len(self.samples)]
                        C.memmove(raw, mapped.data, mapped.pitch * self.height)
                    else:
                        raw = b"".join(C.string_at(mapped.data + y * mapped.pitch, self.width * 4)
                                       for y in range(self.height))
                finally:
                    unmap(context, texture, 0)
                self.images.append(raw)
                self.samples.append(dict(qpc=info.present, accumulated=info.accumulated,
                    coalesced=bool(info.coalesced), image=len(self.images) - 1,
                    acquiredNs=time.perf_counter_ns()))
                self.ready.set()
                return True

            slot = 0
            while not self.stop.is_set():
                info, resource = FrameInfo(), C.c_void_p()
                result = acquire(duplication, 10, C.byref(info), C.byref(resource))
                if result & 0xffffffff == 0x887a0027:  # no desktop update
                    while pending and save_pending(pending[0]):
                        pending.pop(0)
                    continue
                checked(result, "AcquireNextFrame")
                try:
                    if not info.present:
                        continue
                    texture = query(resource, "6f15aaf2-d208-4e89-9ab4-489535d34f9c")
                    try:
                        if not staging:
                            desc = TextureDesc()
                            method(texture, 10, None, C.POINTER(TextureDesc))(texture, C.byref(desc))
                            self.width, self.height = desc.width, desc.height
                            if (self.width, self.height) != (buffer_width, buffer_height):
                                raise RuntimeError("primary capture output differs from the desktop geometry")
                            if desc.format != 87:
                                raise RuntimeError(f"expected BGRA8 desktop, got DXGI format {desc.format}")
                            desc.usage, desc.bind, desc.cpu, desc.misc = 3, 0, 0x20000, 0
                            for _ in range(8):
                                target = C.c_void_p()
                                checked(method(device, 5, C.c_long, C.POINTER(TextureDesc),
                                    C.c_void_p, C.POINTER(C.c_void_p))(device, C.byref(desc),
                                    None, C.byref(target)), "CreateTexture2D")
                                staging.append(target)
                                owned.append(target)
                        if any(item[0] == staging[slot] for item in pending):
                            raise RuntimeError("GPU readback ring exhausted; no desktop updates were discarded")
                        copy(context, staging[slot], texture)
                    finally:
                        release(texture)
                finally:
                    release(resource)
                    checked(end_frame(duplication), "ReleaseFrame")
                pending.append((staging[slot], info))
                slot = (slot + 1) % len(staging)
                while pending and save_pending(pending[0]):
                    pending.pop(0)
            for item in pending:
                save_pending(item, wait=True)
        except BaseException as error:
            self.error = error
            self.ready.set()
        finally:
            for pointer in reversed(owned):
                release(pointer)

    def save(self, folder: Path, ffmpeg: str):
        if self.error:
            raise self.error
        if not self.samples:
            raise RuntimeError("no native desktop updates captured")
        unique, indices = [], {}
        for sample in self.samples:
            raw = self.images[sample["image"]]
            digest = zlib.crc32(raw)
            if digest not in indices:
                indices[digest] = len(unique)
                unique.append(raw)
            sample["image"] = indices[digest]
        self.images = unique
        for index, raw in enumerate(self.images):
            Image.frombytes("RGB", (self.width, self.height), raw, "raw", "BGRX").save(
                folder / f"desktop-{index:03d}.png", compress_level=1)
        # Preserve acquisition PTS; do not generate or duplicate video frames.
        lines = ["ffconcat version 1.0"]
        for index, sample in enumerate(self.samples):
            lines += [f"file 'desktop-{sample['image']:03d}.png'", "option framerate 1000000"]
            if index + 1 < len(self.samples):
                seconds = (self.samples[index + 1]["qpc"] - sample["qpc"]) / self.frequency
                lines.append(f"duration {seconds:.9f}")
        playlist = folder / "desktop.ffconcat"
        playlist.write_text("\n".join(lines) + "\n", encoding="utf-8")
        subprocess.run([ffmpeg, "-v", "error", "-y", "-safe", "0", "-f", "concat",
            "-i", str(playlist), "-c:v", "libx264rgb", "-crf", "0", "-preset", "ultrafast",
            "-fps_mode", "passthrough", "-enc_time_base", "1:1000000",
            str(folder / "desktop-lossless.mkv")], check=True)
        return dict(path="desktop-lossless.mkv", method="DXGI Desktop Duplication",
            qpcFrequency=self.frequency, nativeFrames=self.samples,
            note="Unmodified desktop updates; offline lossless RGB encoding. AccumulatedFrames detects missed updates.")
