"""Exercise the real renderer and module lifecycle in a private copy of Lite."""
from __future__ import annotations

import argparse
from contextlib import contextmanager
import hashlib
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import threading
import ctypes
import json
import math
import os
from pathlib import Path
import shutil
import socket
import statistics
import subprocess
import sys
import tempfile
import time

APP = Path(__file__).resolve().parents[1]
BUILD = APP / "build"
sys.path.insert(0, str(APP.parents[1] / "aurora-host/tools"))
sys.path.insert(0, str(APP / "tools"))
from run_live import newest_host
from host_session import AttachedHost
from live_files import publish
from image_io import read_ppm, write_png


def wait(fn, timeout=12):
    until = time.monotonic() + timeout
    while time.monotonic() < until:
        try:
            if result := fn():
                return result
        except (ConnectionRefusedError, PermissionError, TimeoutError):
            pass
        time.sleep(.015)
    raise TimeoutError("fixture did not settle")


def usage(process):
    from ctypes import wintypes as w

    class Memory(ctypes.Structure):
        _fields_ = [("size", w.DWORD), ("faults", w.DWORD),
                    ("peak", ctypes.c_size_t), ("working", ctypes.c_size_t),
                    ("extra", ctypes.c_size_t * 6), ("private", ctypes.c_size_t)]

    handle = w.HANDLE(int(process._handle))
    memory = Memory()
    memory.size = ctypes.sizeof(memory)
    handles = w.DWORD()
    kernel = ctypes.windll.kernel32
    assert kernel.GetProcessHandleCount(handle, ctypes.byref(handles))
    assert ctypes.windll.psapi.GetProcessMemoryInfo(handle, ctypes.byref(memory), memory.size)
    times = (ctypes.c_ulonglong * 4)()
    assert kernel.GetProcessTimes(handle, *(ctypes.byref(times, 8*i) for i in range(4)))
    return dict(handles=handles.value, peakMiB=round(memory.peak / 2**20, 2),
                workingMiB=round(memory.working / 2**20, 2),
                privateMiB=round(memory.private / 2**20, 2),
                cpuMs=round((times[2]+times[3])/10000, 2))


def loaded_images(process, cache):
    """Count actual private mappings independently of the files left on disk."""
    from ctypes import wintypes as w
    handle = w.HANDLE(int(process._handle))
    psapi = ctypes.windll.psapi
    modules = (w.HMODULE * 1024)()
    size = w.DWORD()
    path = ctypes.create_unicode_buffer(32768)
    # A successful retirement may invalidate a handle between enumeration
    # and name lookup. Retry the entire snapshot, never skip an image.
    deadline = time.monotonic() + 1
    while True:
        if psapi.EnumProcessModules(handle, modules, ctypes.sizeof(modules), ctypes.byref(size)):
            assert size.value <= ctypes.sizeof(modules)
            images = set()
            for module in modules[:size.value // ctypes.sizeof(w.HMODULE)]:
                if not psapi.GetModuleFileNameExW(handle, w.HMODULE(module), path, len(path)):
                    break
                if Path(path.value).parent == cache:
                    images.add(Path(path.value).name)
            else:
                return images
        if time.monotonic() >= deadline:
            raise ctypes.WinError()
        time.sleep(.005)


def sample(process, cache, swaps):
    # The watcher can stage a replacement between the PSAPI and filesystem
    # snapshots. Require a stable pair, including the names of the images.
    deadline = time.monotonic() + 2
    while True:
        before = {path.name for path in cache.glob("aurora-*.dll")}
        images = loaded_images(process, cache)
        files = {path.name for path in cache.glob("aurora-*.dll")}
        owners = {name.rsplit("-", 1)[0] for name in images}
        spares = files - images
        spare_owners = {name.rsplit("-", 1)[0] for name in spares}
        if (len(owners) == len(images) and before == files and images <= files
                and images == loaded_images(process, cache)
                and len(spares) == len(spare_owners) and spare_owners <= owners
                and all("conversation.dll-" in name or "sessions.dll-" in name for name in spares)):
            break
        assert time.monotonic() < deadline, (files - images, images - files)
        time.sleep(.025)
    return dict(swaps=swaps, images=len(images), files=len(files),
                unmapped=len(spares), **usage(process))


def stats(series):
    return dict(median=round(statistics.median(series), 2),
                p95=round(sorted(series)[math.ceil(len(series)*.95) - 1], 2),
                worst=round(max(series), 2))


def assert_bounded(samples, images):
    assert all(s["images"] == images for s in samples), samples
    # Compare settled samples. Renderer initialization and the first switch
    # can grow backing stores, and one file decoder can still be active.
    warm = [s for s in samples if s["swaps"] >= 25]
    if len(warm) >= 2:
        for key, limit in (("privateMiB", 24), ("handles", 8)):
            assert max(s[key] for s in warm) - warm[0][key] <= limit, (key, warm)


@contextmanager
def source_watcher(temp, port):
    """Run the ordinary auto watcher on a disposable project and its own DLLs."""
    from concurrent.futures import ThreadPoolExecutor
    from unittest.mock import patch
    import live_dev as dev

    shutil.copytree(APP / "source", temp / "source")
    artifacts = {k: temp / (k + ".dll") for k in dev.TARGET_ORDER}
    ready, stop = threading.Event(), threading.Event()
    started = time.perf_counter()
    builders = {}

    def prepared(builds):
        builders.update(builds.builders)
        ready.set()

    with patch.multiple(dev, APP=temp, BUILD=temp, STATUS=temp / "live-status.json",
                        WATCH_ROOTS=(temp / "source", *dev.WATCH_ROOTS[1:]),
                        TARGET_ARTIFACTS=artifacts, CONTROLLER=artifacts["controller"]), \
            ThreadPoolExecutor(max_workers=1) as pool:
        # Settle the fixture's initial artifacts before observing real saves.
        assert not dev.stale_targets()
        worker = pool.submit(dev.watch, "auto", port, scene=temp / "showcase.scene.json",
                             ready=prepared, stop=stop)
        try:
            assert ready.wait(15) and not worker.done()
            builder = builders["conversation"]
            assert builder.compilations == 1 and builder.obj.is_file()
            yield builder, builders['sessions'], round((time.perf_counter() - started) * 1000, 2)
        finally:
            stop.set()
            worker.result(timeout=15)


def watched_swaps(ask, process, cache, temp, count, draft, progress, source=None, paired=False):
    """Exercise the normal file watcher with published DLLs or actual D edits."""
    dll = temp / "conversation.dll"
    if source:
        builder, rail_builder, startup = source
        original = builder.source.read_text(encoding="utf-8")
        assert "return moduleCString(stateText);" in original and "0xffff00ff" in original
        to_compiler, compile_ms, activation, visible = [], [], [], []
    else:
        normal = dll.read_bytes()
        marker = (temp / "probe.dll").read_bytes()
        assert marker != normal
    if paired:
        rail_source = temp / "source/sessions_module.d"
        rail_original = rail_source.read_text(encoding="utf-8")
        rail_generation = ask("moduleState", node="session-list")["generation"]
        both, bursts, steady = [], [], []
    node = "conversation-widget"
    generation = ask("moduleState", node=node)["generation"]
    # Leave an unsaved change in a separate popup across actual publications.
    # Inspect only the rendered toggle, never serialize a settings draft.
    button = ask("getBounds", node="settings-button")["rect"]
    ask("uiClick", x=button["x"]+15, y=button["y"]+14)
    panel = wait(lambda: ask("moduleState", node="settings-button").get("popupRect"))
    window = ask("status")["window"]
    settings = temp / "settings.json"
    saved = settings.read_bytes()

    def toggle_pixels():
        image = temp / "settings-test.ppm"
        ask("screenshot", path=str(image), width=window["width"], height=window["height"])
        w, h, pixels = read_ppm(image)
        x = round((panel["x"] + 18) * w / window["width"])
        y = round((panel["y"] + 362) * h / window["height"])
        return b"".join(pixels[(r*w+x)*3:(r*w+x+16)*3] for r in range(y, y+16))

    initial = toggle_pixels()
    ask("uiClick", x=panel["x"]+27, y=panel["y"]+371)
    toggled = toggle_pixels()
    assert initial != toggled, "settings draft did not change"
    samples = [sample(process, cache, 0)]
    latency, prepare, commit, editor_times, frames = [], [], [], [], []
    sizes = [progress()]
    for i in range(1, count + 1):
        if source:
            # Give every save a unique paint operation and state marker. A
            # generation counter alone cannot prove the correct code ran.
            edited = original.replace(
                "private __gshared string stateText;",
                "private __gshared string stateText; private __gshared bool painted;").replace(
                "if (probeBuild)", "if (true)").replace(
                "0xffff00ff);", f"0xff{i:06x}); painted = true;").replace(
                "return moduleCString(stateText);",
                'if (!painted) return moduleCString(stateText); '
                'return moduleCString(`{"edit":' + str(i) + ',` ~ stateText[1 .. $]);')
            if paired:
                rail_edit = rail_original.replace(
                    "private __gshared string stateText;",
                    "private __gshared string stateText; private __gshared bool painted;").replace(
                    "    drawPopup(canvas, width, height);",
                    "    drawPopup(canvas, width, height);"
                    f" if (rail.rows.length) {{ canvas.fillRect(canvas.context, 0, 0, 2, 2, 0xff{i:06x}); painted = true; }}").replace(
                    "return moduleCString(stateText);",
                    'if (!painted) return moduleCString(stateText); '
                    'return moduleCString(`{"edit":' + str(i) + ',` ~ stateText[1 .. $]);')
                if i % 5 == 0:
                    # Put a real intermediate save inside the compile window.
                    previous = builder.started
                    builder.source.write_text(edited.replace(f"0xff{i:06x}", "0xfffedcba"), encoding="utf-8")
                    wait(lambda: builder.started > previous)
                    time.sleep(.025)
            start = time.perf_counter()
            builder.source.write_text(edited, encoding="utf-8")
            if paired:
                rail_source.write_text(rail_edit, encoding="utf-8")
        else:
            content = marker if i % 2 else normal
            staged = temp / "edit.dll"
            staged.write_bytes(content)
            start = time.perf_counter()
            publish(staged, dll)
        # Type during the update. Observe the next submitted frame
        # through the live protocol, with no synthetic desktop input.
        current = draft + f" {i}"
        last = ask("frameStats")["frames"]
        edit = time.perf_counter()
        ask("setText", node="lite-input", text=current)
        ask("setSelection", node="lite-input", start=1, end=5)
        while ask("frameStats")["frames"] <= last:
            assert time.perf_counter() - edit < 3
            time.sleep(.001)
        frames.append((time.perf_counter() - edit) * 1000)
        while True:
            since = time.perf_counter()
            assert ask("getText", node="lite-input")["text"] == current
            editor_times.append((time.perf_counter() - since) * 1000)
            response = ask("moduleState", node=node)
            if response["generation"] != generation:
                break
            assert since - start < 8, response
            time.sleep(.003)
        observed = time.perf_counter()
        if source:
            assert start <= builder.started < builder.published <= observed
            to_compiler.append((builder.started - start) * 1000)
            compile_ms.append((builder.published - builder.started) * 1000)
            activation.append((observed - builder.published) * 1000)
            # The revision can only be observed after the new paint callback
            # draws the populated transcript. Idle views need no extra frame.
            painted = response
            while json.loads(painted["state"]).get("edit") != i:
                assert time.perf_counter() - observed < 5, (i, ask("frameStats"), ask("status")["window"])
                time.sleep(.003)
                painted = ask("moduleState", node=node)
            visible.append((time.perf_counter() - start) * 1000)
            if paired:
                while True:
                    rail = ask("moduleState", node="session-list")
                    if json.loads(rail["state"]).get("edit") == i:
                        break
                    assert time.perf_counter() - start < 8, (i, rail)
                    time.sleep(.003)
                both.append((time.perf_counter() - start) * 1000)
                if i > 1:
                    (bursts if i % 5 == 0 else steady).append(both[-1])
                rail_generation += 1
                assert rail["generation"] == rail_generation and rail["watchedReload"], rail
                image, = (name for name in loaded_images(process, cache) if "-sessions.dll-" in name)
                assert (cache / image).read_bytes() == (temp / "sessions.dll").read_bytes()
            assert ask("getText", node="lite-input")["text"] == current
            selection = ask("getEditorState", node="lite-input")
            assert {selection["anchor"], selection["cursor"]} == {1, 5}
            content = dll.read_bytes()
        latency.append((observed - start) * 1000)
        generation += 1
        assert response["generation"] == generation and response["watchedReload"], response
        assert not response["reusedFile"]
        assert json.loads(response["state"])["active"] == "b"
        prepare.append(response["prepareMicros"] / 1000)
        commit.append(response["commitMicros"] / 1000)
        # Verify the exact bytes of the running image, independent of the generation counter.
        active, = (name for name in loaded_images(process, cache) if "-conversation.dll-" in name)
        assert (cache / active).read_bytes() == content
        if i % 25 == 0 or i == count:
            samples.append(sample(process, cache, i))
            assert_bounded(samples, samples[0]["images"])
            sizes.append(wait(lambda: progress(sizes[-1])))
            current_panel = ask("moduleState", node="settings-button").get("popupRect")
            assert current_panel == panel, (i, panel, current_panel, window, ask("status")["window"])
            if source:
                print(f"edit {i}, save to generation {stats(latency)}, resources {samples[-1]}", flush=True)
    assert toggled == toggle_pixels() and settings.read_bytes() == saved
    ask("uiClick", x=panel["x"]+panel["width"]-125, y=panel["y"]+panel["height"]-28)
    assert "popupRect" not in ask("moduleState", node="settings-button")
    ask("setText", node="lite-input", text=draft)
    ask("setSelection", node="lite-input", start=1, end=5)
    if source:
        assert builder.reuses == count and builder.compilations == 1
        assert len(list(builder.directory.glob("*.obj"))) == 1
        timings = dict(watcherStartupMs=startup, firstSaveToPaintMs=round(visible[0], 2),
                       saveToCompilerMs=stats(to_compiler),
                       compileAndPublishMs=stats(compile_ms), publishToGenerationMs=stats(activation),
                       saveToGenerationMs=stats(latency), saveToObservedPaintMs=stats(visible),
                       supportBuilds=builder.compilations, supportReuses=builder.reuses)
        if paired:
            assert rail_builder.compilations == 1 and rail_builder.reuses == count
            timings.update(railSupportBuilds=rail_builder.compilations,
                           railSupportReuses=rail_builder.reuses,
                           firstPairMs=round(both[0], 2), bothPaintedMs=stats(both),
                           warmPairMs=stats(steady) if steady else None, superseded=len(bursts),
                           finalSaveInBurstMs=stats(bursts) if bursts else None)
    else:
        timings = dict(publishToGenerationMs=stats(latency))
    return dict(swaps=count, settingsDraft="preserved", progress=sizes, **timings,
                prepareMs=stats(prepare),
                editToNextFrameMs=stats(frames),
                commitMs=stats(commit), editorReadMs=stats(editor_times), samples=samples)


def controller_contract(ask, select, editor, temp, controller, process, cache,
                        swaps, watch_count, source_count, report, paired=False):
    """Use a gated loopback provider to make races observable without network access."""
    release = threading.Event()
    started = threading.Event()
    prompts = []
    chunks = []
    finished = threading.Event()
    stream_prompt = "Stream numbered chunks"

    class Provider(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_GET(self):
            started.set()
            release.wait(5)
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"data":[{"id":"local-model"}]}')

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            prompts.append(body["messages"][-1]["content"])
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            try:
                if prompts[-1] == stream_prompt:
                    while not release.is_set():
                        chunk = f"<{len(chunks)}:界🌍>"
                        chunks.append(chunk)
                        data = {"choices": [{"delta": {"content": chunk}}]}
                        frame = json.dumps(data, ensure_ascii=False)
                        self.wfile.write(f"data: {frame}\n\n".encode())
                        self.wfile.flush()
                        started.set()
                        release.wait(.04)
                    finished.set()
                else:
                    self.wfile.write(b'data: {"choices":[{"delta":{"content":"first"}}]}\n\n')
                    self.wfile.flush()
                    started.set()
                    release.wait(5)
                self.wfile.write(b'data: [DONE]\n\n')
            except ConnectionError:
                pass

    def trigger(node, action):
        ask("trigger", node=node, action=action)

    def label(node):
        return next(n.get("text", "") for n in ask("tree")["nodes"] if n["id"] == node)

    def compose(value):
        ask("setText", node="lite-input", text=value)

    def chat():
        doc = json.loads((temp / "sessions.json").read_text(encoding="utf-8"))
        return next(item for item in doc["sessions"] if item["id"] == "b")

    with ThreadingHTTPServer(("127.0.0.1", 0), Provider) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            settings = temp / "settings.json"
            data = json.loads(settings.read_text())
            data["baseUrl"] = f"http://127.0.0.1:{server.server_port}/v1"
            settings.write_text(json.dumps(data))
            trigger("settings-button", "settings-changed")
            trigger("connection-details", "toggle-connection-details")
            for width, height in ((980, 680), (1180, 780)):
                issues = ask("layoutAudit", width=width, height=height)["issues"]
                assert not issues, ("provider details", width, issues)
            trigger("connection-test", "test-connection")
            assert started.wait(3)
            assert label("connection-test") == "Testing…", "lookup blocked the UI"
            release.set()
            wait(lambda: label("connection-latency").startswith("Connected in"))
            trigger("connection-details", "toggle-connection-details")
            select("b")
            started.clear()
            release.clear()
            compose("界" * 50)
            trigger("lite-send", "send")
            assert label("lite-send") == "Stop"
            assert started.wait(3)
            wait(lambda: chat()["messages"][-1]["content"] == "first")
            assert label("lite-send") == "Stop", "short SSE delta was buffered until close"
            trigger("session-list", "session-select:b")
            trigger("session-list", "session-changed")
            assert label("lite-send") == "Stop"
            compose("Only for B")
            trigger("lite-input", "send")
            compose("Next draft")
            trigger("lite-input", "send")
            assert editor() == ""
            assert label("queue") == "Queue (2)"
            compose("Third prompt still being written")
            assert [q["text"] for q in chat()["queue"]] == ["Only for B", "Next draft"]
            issues = ask("layoutAudit", width=980, height=680)["issues"]
            assert not issues, ("queued follow-up", issues)
            select("s")
            release.set()
            assert editor() == "Keep this draft"
            select("b")
            assert chat()["messages"][-1]["status"] == "stopped"
            assert editor() == "Third prompt still being written"
            assert label("lite-send") == "Send"
            assert label("queue") == "Resume (2)"
            assert [q["text"] for q in chat()["queue"]] == ["Only for B", "Next draft"]
            assert prompts == ["界" * 50], prompts
            trigger("queue-clear", "clear-queue")
            assert not chat().get("queue")
            assert editor() == "Third prompt still being written"
            assert label("queue") == "Queue"
            # Deliberately deny delete sharing longer than the short retry.
            # The editor and its unsaved revision must survive a pending swap.
            with (temp / "sessions.json").open("rb") as reader:
                compose("Autosaved 🌏")
                wait(lambda: label("app-status") == "Save pending")
                controller.touch()
                time.sleep(.25)
                assert label("app-status") == "Save pending"
                assert editor() == "Autosaved 🌏"
                assert json.load(reader)["activeId"] == "b"
            wait(lambda: chat()["draft"] == "Autosaved 🌏")
            wait(lambda: label("app-status") == "Ready")
            report["lockedSave"] = "passed"
            compose("Newest draft")
            # A new generation must respect a newer, unsaved editor buffer.
            trigger("lite-input", "focus-composer")
            controller.touch()
            wait(lambda: label("app-status") == "Ready")
            assert editor() == "Newest draft"
            assert prompts == ["界" * 50], prompts
            guard = b"aurora_lite_plugin_can_reload" in (temp / "lite-test.exe").read_bytes()
            if guard:
                started.clear()
                release.clear()
                compose("Wait until complete")
                trigger("lite-send", "send")
                assert started.wait(3)
                controller.touch()
                time.sleep(.45)
                assert label("lite-send") == "Stop"
                release.set()
                wait(lambda: label("app-status") == "Ready")
                assert chat()["messages"][-1]["status"] == "done"
                assert prompts == ["界" * 50, "Wait until complete"]
            if swaps or watch_count or source_count:
                assert guard, "controller reload guard missing"
                started.clear()
                release.clear()
                compose(stream_prompt)
                trigger("lite-send", "send")
                assert started.wait(5)
                wait(lambda: chat()["messages"][-1]["content"].startswith("<0:"))
                draft = "Draft while streaming 🌍"
                compose(draft)
                ask("setSelection", node="lite-input", start=1, end=5)
                def plugin():
                    return {name for name in loaded_images(process, cache)
                            if name.startswith("aurora-lite-controller-")}

                def progress(previous=0):
                    part = chat()["messages"][-1]["content"]
                    assert "".join(chunks).startswith(part)
                    return len(part) if len(part) > previous else 0

                owner = plugin()
                assert len(owner) == 1
                controller.touch()
                if source_count:
                    with source_watcher(temp, ask.__self__.port) as source:
                        report["source"] = watched_swaps(
                            ask, process, cache, temp, source_count, draft, progress, source, paired)
                if watch_count:
                    report["watched"] = watched_swaps(
                        ask, process, cache, temp, watch_count, draft, progress)
                if watch_count or source_count:
                    assert plugin() == owner
                    assert label("lite-send") == "Stop"
                    selection = ask("getEditorState", node="lite-input")
                    assert {selection["anchor"], selection["cursor"]} == {1, 5}
                samples = [sample(process, cache, 0)]
                sizes = []
                latency = []
                reused = 0
                commits = []
                for i in range(1, swaps + 1):
                    node = "session-list" if i % 4 == 0 else "conversation-widget"
                    previous = ask("moduleState", node=node)["generation"]
                    start = time.perf_counter()
                    response = ask("moduleReload", node=node)
                    latency.append((time.perf_counter() - start) * 1000)
                    assert response["generation"] == previous + 1, response
                    reused += int(response["reusedFile"])
                    commits.append(response["commitMicros"] / 1000)
                    if i % 25 == 0 or i == swaps:
                        assert plugin() == owner
                        assert label("lite-send") == "Stop"
                        assert editor() == draft
                        selection = ask("getEditorState", node="lite-input")
                        assert {selection["anchor"], selection["cursor"]} == {1, 5}
                        state = ask("moduleState", node="conversation-widget")
                        assert json.loads(state["state"])["active"] == "b"
                        sizes.append(wait(lambda: progress(sizes[-1] if sizes else 0)))
                        samples.append(sample(process, cache, i))
                        assert_bounded(samples, samples[0]["images"])
                release.set()
                assert finished.wait(5)
                wait(lambda: label("app-status") == "Ready")
                assert owner.isdisjoint(plugin()) and len(plugin()) == 1
                last = chat()["messages"][-1]
                assert last["status"] == "done"
                assert last["content"] == "".join(chunks)
                assert prompts == ["界" * 50, "Wait until complete", stream_prompt]
                assert editor() == draft
                report["stream"] = dict(swaps=swaps, chunks=len(chunks), characters=len(last["content"]),
                                        reloadMs=stats(latency) if latency else None, samples=samples, progress=sizes,
                                        reusedFiles=reused, hostMs=stats(commits) if commits else None)
                assert reused >= max(0, swaps - 2), report["stream"]
            return guard
        finally:
            release.set()
            server.shutdown()


def controller_swaps(ask, process, cache, controller, count):
    def owner():
        return {name for name in loaded_images(process, cache)
                if name.startswith("aurora-lite-controller-")}

    samples = [sample(process, cache, 0)]
    previous = owner()
    assert len(previous) == 1
    draft = ask("getText", node="lite-input")["text"]
    for i in range(1, count + 1):
        controller.touch()
        def replaced():
            ask("ping")
            current = owner()
            return current if len(current) == 1 and current != previous else None

        previous = wait(replaced)
        assert ask("getText", node="lite-input")["text"] == draft
        if i % 25 == 0 or i == count:
            samples.append(sample(process, cache, i))
    assert_bounded(samples, samples[0]["images"])
    return samples


def popup_contract(ask, pid, cache):
    """Repeated opens must reuse one private DLL instance per popup anchor."""
    for name in ("commands", "settings"):
        button = ask("getBounds", node=name+"-button")["rect"]
        def count():
            return len(list(cache.glob(
                f"aurora-ui-module-{pid}-{name}.dll-*.dll")))

        before = count()
        for i in range(10):
            ask("uiClick", x=button["x"]+15, y=button["y"]+14)
            if not i:
                wait(lambda: count() > before)
            ask("uiClick", x=30, y=240)
        assert count() == before + 1, (name, before, count())


def exercise(temp, options):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    if options.package:
        with zipfile.ZipFile(options.package) as archive:
            archive.extractall(temp)
        directory = temp / "Aurora OpenCode Lite"
        manifest = directory / "MANIFEST.sha256"
        files = {f.relative_to(directory).as_posix() for f in directory.rglob("*")
                 if f.is_file() and f != manifest}
        for line in manifest.read_text(encoding="utf-8").splitlines():
            digest, relative = line.split("  ", 1)
            files.remove(relative)
            assert hashlib.sha256((directory / relative).read_bytes()).hexdigest() == digest
        assert not files
        metadata = json.loads((directory / "package.json").read_text())
        assert sorted(metadata["modules"]) == ["commands.dll", "conversation.dll",
                                                "sessions.dll", "settings.dll"]
        exe = directory / "Aurora OpenCode Lite.exe"
        assert metadata["executable"] == exe.name
        launch = [str(exe)]
    else:
        directory = temp
        exe = temp / "lite-test.exe"
        scene = temp / "showcase.scene.json"
        shutil.copyfile(options.host, exe)
        shutil.copyfile(APP / "assets/lite.scene.json", scene)
        for name in ("commands", "settings", "conversation", "sessions"):
            shutil.copyfile(options.modules / (name+".dll"), temp / (name+".dll"))
        if options.watch_swaps:
            from build_ui_module import build_module
            build_module(APP / "source/conversation_module.d", temp / "probe.dll",
                         "-version=ConversationProbe")
        controller = temp / "controller.dll"
        shutil.copyfile(options.controller, controller)
        launch = [str(exe), "--scene", str(scene), "--plugin", str(controller)]
    (temp / "Aurora Studio").mkdir()
    (temp / "settings.json").write_text(json.dumps(dict(
        baseUrl="http://127.0.0.1:1/v1", apiKey="fixture-only", model="local-model",
        toolsOn=True, workspace=str(temp / "Aurora Studio"))))
    messages = [dict(id=str(n), role="assistant", status="done",
                     content=f"Row {n} · **build** and review a small change. 界 🌍")
                for n in range(options.messages)]
    if options.messages > 10:
        messages[1]["content"] = "```text\n" + "x"*12000 + "🌏\n```"
    messages[-2].update(role="user", content="How can we keep the editor responsive?")
    messages[-1].update(content="## Render visible rows\nCache the layout by width and invalidate "
                        "only the changed suffix.\n\n- Keep stable keys\n- Preserve the draft\n\n"
                        "```d\nlayout.invalidateFrom(index);\n```", reasoning="Check the viewport")
    sessions = [dict(id="s", name="Live editor performance", messages=messages,
                     updatedAt="2026-12-20 15:43:00"),
                dict(id="b", name="Design review", draft="Existing draft", messages=[],
                     updatedAt="2026-12-18 17:20:00")]
    store = temp / "sessions.json"
    store.write_text(json.dumps(dict(activeId="s",sessions=sessions)), encoding="utf-8")
    # Isolate all private DLL copies so stale generations are observable.
    cache = temp / "cache"
    cache.mkdir()
    process = subprocess.Popen(launch + [
        "--state-dir", str(temp), "--control-port", str(port), "--instance-group", temp.name,
        "--start-minimized", "--no-activate", "--allow-termination", "--no-single-instance"],
        cwd=temp, env=dict(os.environ, AURORA_LITE_STATE_DIR=str(temp),
                           TEMP=str(cache), TMP=str(cache)),
        creationflags=subprocess.CREATE_NO_WINDOW)
    host = None
    try:
        time.sleep(1)
        host = wait(lambda: AttachedHost(port, host_pid=process.pid, timeout=5))
        ask = host.request
        ask("restoreWindow")
        if options.source_edits:
            # A long run needs a drawable Vulkan window. Keep this disposable
            # window off the desktop without minimizing or activating it.
            bounds = ask("status")["window"]
            ask("moveWindow", dx=-bounds["x"] - bounds["outerWidth"] - 40, dy=0)
        def module():
            return ask("moduleState", node="conversation-widget")

        def active():
            return json.loads(module().get("state") or "{}").get("active")

        def editor():
            return ask("getText", node="lite-input")["text"]

        def select(sid):
            ask("trigger", node="session-list", action="session-select:"+sid)
            wait(lambda: active() == sid)
        wait(lambda: active() == "s")
        wait(lambda: not ask("status").get("rendererPending"))
        status = ask("status")
        assert status["renderer"] == "Vulkan", status
        for width, height in ((980, 680), (1180, 780), (1600, 940)):
            issues = ask("layoutAudit", width=width, height=height)["issues"]
            assert not issues, (width, issues)
        report = dict(messages=options.messages, renderer=status["renderer"],
                      scale=status["window"]["displayScaleX"], before=usage(process))
        ask("startFrameTrace")
        times = []
        for n in range(30):
            last = ask("frameStats")["frames"]
            start = time.perf_counter()
            ask("setText", node="lite-input", text="Draft " + "x" * n)
            deadline = start+2
            while ask("frameStats")["frames"] <= last:
                assert time.perf_counter() < deadline
                time.sleep(.001)
            times.append((time.perf_counter()-start)*1000)
        trace = ask("frameTrace")["frames"]
        ask("stopFrameTrace")
        report["editToNextFrameMs"] = stats(times)
        if trace:
            report["sceneMs"] = stats([f["sceneMicros"]/1000 for f in trace])
            report["renderMs"] = stats([f["renderMicros"]/1000 for f in trace])
        draft = "Keep this draft"
        ask("setText", node="lite-input", text=draft)
        ask("setSelection", node="lite-input", start=2, end=6)
        image = temp / "chat.ppm"
        ask("screenshot", path=str(image))
        write_png(BUILD / "showcase-chat.png", *read_ppm(image))
        report["samples"] = [sample(process, cache, 0)]
        rejected = 0
        for i in range(options.swaps):
            previous = module()["generation"]
            new = ask("moduleReload", node="conversation-widget")
            assert new["generation"] > previous
            wait(lambda: active() == "s")
            if i % options.reject_every == 0:
                dll = directory / "conversation.dll"
                saved = temp / "working.dll"
                publish(dll, saved)
                try:
                    dll.write_bytes(b"invalid test fixture")
                    try:
                        ask("moduleReload", node="conversation-widget")
                    except RuntimeError as error:
                        assert "could not load" in str(error), error
                        rejected += 1
                    else:
                        raise AssertionError("invalid generation accepted")
                    assert active() == "s"
                finally:
                    publish(saved, dll)
            if (i+1) % 25 == 0 or i+1 == options.swaps:
                report["samples"].append(sample(process, cache, i+1))
        assert_bounded(report["samples"], 4 if options.package else 5)
        assert editor() == draft
        selection = ask("getEditorState", node="lite-input")
        assert {selection["anchor"],selection["cursor"]} == {2,6}
        switches = []
        for _ in range(3):
            for sid, value in (("b", "Existing draft"), ("s", draft)):
                start = time.perf_counter()
                select(sid)
                assert editor() == value
                switches.append((time.perf_counter()-start)*1000)
        report.update(sessionSwitchMs=stats(switches), after=usage(process),
                      generation=module()["generation"], requestedSwaps=options.swaps,
                      rejectedSwaps=rejected)
        if options.check_popups:
            popup_contract(ask, process.pid, cache)
            report["popupReuse"] = "passed"
        if options.check_controller:
            report["reloadGuard"] = controller_contract(
                ask, select, editor, temp, controller, process, cache,
                options.stream_swaps, options.watch_swaps, options.source_edits, report, options.paired)
            report["controllerContract"] = "passed"
        if options.controller_swaps:
            report["controllers"] = controller_swaps(
                ask, process, cache, controller, options.controller_swaps)
        print(json.dumps(report,indent=2))
        label = "package" if options.package else str(options.messages)
        if options.stream_swaps:
            label = f"stream-{options.stream_swaps}"
        if options.source_edits:
            label += f"-source-{options.source_edits}" + ("-paired" if options.paired else "")
        if options.watch_swaps:
            label += f"-watch-{options.watch_swaps}"
        (BUILD/f"showcase-{label}.json").write_text(json.dumps(report,indent=2), encoding="utf-8")
    finally:
        if host:
            try:
                host.request("close")
            except Exception:
                pass
            host.close()
        try:
            process.wait(timeout=8)
        except subprocess.TimeoutExpired:
            process.terminate()
            process.wait(timeout=5)
        if process.returncode:
            print("Fixture exit:", process.returncode, file=sys.stderr)
        if sys.exc_info()[0] is None:
            assert process.returncode == 0
            assert not list(cache.glob("aurora-*.dll")), list(cache.iterdir())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--package", type=Path, help="trusted local Lite archive to verify")
    parser.add_argument("--modules", type=Path, default=BUILD)
    parser.add_argument("--host", type=Path, default=newest_host())
    parser.add_argument("--controller", type=Path, default=BUILD/"opencode-lite-v2-controller.dll")
    parser.add_argument("--messages", type=int, default=500)
    parser.add_argument("--swaps", type=int, default=2)
    parser.add_argument("--reject-every", type=int, default=2)
    parser.add_argument("--stream-swaps", type=int, default=0,
                        help="reload the transcript and rail during one loopback SSE reply")
    parser.add_argument("--paired", action="store_true",
                        help="also edit the rail and supersede every fifth transcript build")
    edits = parser.add_mutually_exclusive_group()
    edits.add_argument("--source-edits", type=int, default=0,
                       help="compile distinct transcript source edits with the auto watcher during SSE")
    edits.add_argument("--watch-swaps", type=int, default=0,
                        help="publish alternating conversation builds while streaming")
    parser.add_argument("--controller-swaps", type=int, default=0,
                        help="replace the controller repeatedly while idle")
    parser.add_argument("--check-controller", action="store_true")
    parser.add_argument("--check-popups", action="store_true")
    options = parser.parse_args()
    if options.paired and not options.source_edits:
        parser.error("--paired requires --source-edits")
    if options.stream_swaps or options.watch_swaps or options.source_edits:
        options.check_controller = True
    if options.package and (options.check_controller or options.controller_swaps):
        parser.error("--check-controller tests DLL replacement in the development host")
    if options.reject_every < 1:
        parser.error("--reject-every must be positive")
    if options.messages < 2 or min(options.swaps, options.stream_swaps, options.watch_swaps, options.source_edits, options.controller_swaps) < 0:
        parser.error("Use at least two messages and a nonnegative swap count")
    with tempfile.TemporaryDirectory(prefix="lite-showcase-") as directory:
        exercise(Path(directory), options)
