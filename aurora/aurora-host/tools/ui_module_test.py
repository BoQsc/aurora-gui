#!/usr/bin/env python3
"""Prove in-process UI module generation swaps without restarting the host.

Builds two module generations, runs one window, clicks the module, swaps the
module DLL, and verifies state, pixels, and the still-running host.
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import shutil
import socket
import subprocess
import sys
import tempfile
import time

from image_io import read_ppm

ROOT = pathlib.Path(__file__).resolve().parents[1]
CORE = ROOT.parent / "aurora-host-core"
MODULE_SOURCE = ROOT / "samples" / "ui-module" / "module.d"
SHIM = CORE / "source" / "aurorahost" / "crt" / "msvcrt_shim.d"
LIBS = [
    "kernel32.lib", "advapi32.lib", "user32.lib", "gdi32.lib", "ole32.lib",
    "shell32.lib", "winmm.lib", "avrt.lib", "msvcrt.lib", "oldnames.lib",
]


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def build_module(dmd: str, output: pathlib.Path, v2: bool,
                 source: pathlib.Path = MODULE_SOURCE) -> None:
    command = [dmd, "-shared", f"-I{CORE / 'source'}",
               "-mscrtlib=msvcrt"]
    if v2:
        command.append("-version=ModuleV2")
    command += [f"-of={output}", str(source), str(SHIM)]
    command += LIBS
    completed = subprocess.run(command, capture_output=True, text=True,
                               timeout=300)
    if completed.returncode != 0:
        raise RuntimeError(
            "module build failed:\n" + completed.stdout + completed.stderr)
    if not output.is_file():
        raise RuntimeError(f"module build produced no DLL: {output}")


def request(port: int, payload: dict, timeout: float = 10.0) -> dict:
    with socket.create_connection(("127.0.0.1", port), timeout=timeout) as conn:
        conn.sendall((json.dumps(payload) + "\n").encode())
        buffer = b""
        for line in conn.makefile("rb"):
            buffer += line
            while b"\n" in buffer:
                raw, buffer = buffer.split(b"\n", 1)
                text = raw.decode(errors="replace")
                if text.startswith("EVENT "):
                    continue
                if text.startswith("RESPONSE "):
                    return json.loads(text[9:])
                if text:
                    return json.loads(text)
    raise RuntimeError("host closed the control connection")


def wait_ready(port: int, timeout: float = 20.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            if request(port, {"id": 0, "command": "ping"}).get("ok"):
                return
        except OSError:
            pass
        time.sleep(0.05)
    raise RuntimeError("module host control port did not open")


def state_count(response: dict) -> int:
    state = json.loads(response.get("state", "{}"))
    return int(state.get("count", -1))


def count_color(path: pathlib.Path, color: bytes) -> int:
    width, height, pixels = read_ppm(path)
    return sum(
        1
        for index in range(0, len(pixels), 3)
        if pixels[index:index + 3] == color
    )


def wait_generation(port: int, generation: int, timeout: float = 6.0) -> dict:
    deadline = time.monotonic() + timeout
    last = {}
    while time.monotonic() < deadline:
        last = request(port, {"id": 9, "command": "moduleState",
                              "node": "module"})
        if last.get("generation") == generation:
            return last
        time.sleep(0.1)
    raise RuntimeError(
        f"module did not auto-reload to generation {generation}: {last}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="build/ui-module-test/aurora-host.exe")
    parser.add_argument("--port", type=int, default=0)
    args = parser.parse_args()

    host_exe = pathlib.Path(args.host)
    if not host_exe.is_absolute():
        host_exe = ROOT / host_exe
    if not host_exe.is_file():
        raise RuntimeError(f"host executable not found: {host_exe}")
    dmd = shutil.which("dmd")
    if not dmd:
        raise RuntimeError("dmd is not on PATH")

    port = args.port or free_port()
    with tempfile.TemporaryDirectory(prefix="aurora-ui-module-") as name:
        work = pathlib.Path(name)
        v1 = work / "module-v1.dll"
        v2 = work / "module-v2.dll"
        module = work / "module.dll"
        scene = work / "module.scene.json"
        shot1 = work / "module-v1.ppm"
        shot2 = work / "module-v2.ppm"
        shot3 = work / "module-v3.ppm"
        build_module(dmd, v1, False)
        build_module(dmd, v2, True)
        failed = work / "failed.dll"
        source = work / "partial.d"
        partial_source = MODULE_SOURCE.read_text(encoding="utf-8").replace(
            "clickCount = 0;\n    return 0;", "clickCount = 0;\n    return 1;")
        source.write_text(partial_source, encoding="utf-8")
        build_module(dmd, failed, False, source)
        legacy = work / "legacy.dll"
        source.write_text(partial_source.replace("aurora_module_retire", "no_retire"),
                          encoding="utf-8")
        build_module(dmd, legacy, False, source)
        shutil.copy2(v1, module)
        cache = work / "cache"
        cache.mkdir()

        scene.write_text(json.dumps({
            "schemaVersion": 2,
            "window": {"title": "UI Module Test", "width": 560,
                       "height": 380, "theme": "dark"},
            "root": {
                "type": "column", "padding": 20, "spacing": 10,
                "children": [{
                    "id": "module", "type": "component",
                    "component": "host.module", "width": 480, "height": 280,
                    "props": {"path": str(module)},
                }],
            },
        }, indent=2), encoding="utf-8")

        host = subprocess.Popen(
            [str(host_exe), "--run", str(scene), "--listen", str(port),
             "--minimized", "--no-activate", "--allow-termination"],
            cwd=str(ROOT), stdout=subprocess.DEVNULL,
            env=dict(os.environ, TEMP=str(cache), TMP=str(cache)),
            stderr=subprocess.PIPE, text=True)
        succeeded = False
        try:
            def images():
                return list(cache.glob(f"aurora-ui-module-{host.pid}-*.dll"))

            wait_ready(port)
            request(port, {"id": 100, "command": "restoreWindow"})
            first = request(port, {"id": 1, "command": "moduleState",
                                   "node": "module"})
            if first.get("generation") != 1 or state_count(first) != 0:
                raise RuntimeError(f"unexpected first generation: {first}")

            original, = images()
            bounds = request(port, {"id": 2, "command": "getBounds",
                                    "node": "module"}).get("rect", {})
            click = request(port, {
                "id": 3, "command": "uiClick",
                "x": bounds.get("x", 0) + 40,
                "y": bounds.get("y", 0) + bounds.get("height", 0) - 30,
            })
            if not click.get("ok"):
                raise RuntimeError(f"module click failed: {click}")
            clicked = request(port, {"id": 4, "command": "moduleState",
                                     "node": "module"})
            if state_count(clicked) != 1:
                raise RuntimeError(f"module click state was not retained: {clicked}")

            shot = request(port, {"id": 5, "command": "screenshot",
                                  "path": str(shot1)})
            if not shot.get("ok"):
                raise RuntimeError(f"v1 screenshot failed: {shot}")
            if count_color(shot1, b"\x8f\x2f\x2f") < 1000:
                raise RuntimeError("v1 module panel was not visible")

            shutil.copy2(v2, module)
            reloaded = request(port, {"id": 6, "command": "moduleReload",
                                      "node": "module"})
            generation = int(reloaded.get("generation", 0))
            if generation <= 1:
                raise RuntimeError(f"reload did not advance: {reloaded}")
            if state_count(reloaded) != 1:
                raise RuntimeError(f"reload lost module state: {reloaded}")
            assert len(images()) == 1 and not original.exists(), images()
            shot = request(port, {"id": 7, "command": "screenshot",
                                  "path": str(shot2)})
            if not shot.get("ok"):
                raise RuntimeError(f"v2 screenshot failed: {shot}")
            if count_color(shot2, b"\x2f\x8f\x5f") < 1000:
                raise RuntimeError("v2 module panel was not visible")
            if host.poll() is not None:
                raise RuntimeError("host exited during the module swap")

            # The file watcher must also advance the generation when the module
            # source changes, without a moduleReload command.
            shutil.copy2(v1, module)
            # A publisher can notify before or after a normal tick. Racing
            # notifications must converge on exactly one automatic swap.
            for serial in range(60, 63):
                hint = request(port, {"id": serial, "command": "moduleState",
                                      "node": "module", "published": True})
                assert hint["generation"] in (generation, generation + 1), hint
            automatic = wait_generation(port, generation + 1)
            if state_count(automatic) != 1:
                raise RuntimeError(
                    f"automatic reload lost module state: {automatic}")
            shot = request(port, {"id": 10, "command": "screenshot",
                                  "path": str(shot3)})
            if not shot.get("ok") or count_color(shot3, b"\x8f\x2f\x2f") < 1000:
                raise RuntimeError("automatic reload did not repaint v1")
            if host.poll() is not None:
                raise RuntimeError("host exited during automatic reload")

            assert automatic["watchedReload"] and not automatic["reusedFile"], automatic
            duplicate = request(port, {"id": 63, "command": "moduleState",
                                       "node": "module", "published": True})
            assert duplicate["generation"] == automatic["generation"]
            live, = images()
            # Two explicit reloads of an unchanged build alternate private files.
            # The second reload must actually initialize a new generation.
            for step in (1, 2):
                replay = request(port, {"id": 30+step, "command": "moduleReload",
                                        "node": "module"})
                assert replay["generation"] == automatic["generation"] + step, replay
                assert not replay["watchedReload"] and replay["reusedFile"] == (step == 2)
                assert replay["prepareMicros"] >= 0 and replay["commitMicros"] > 0
                assert state_count(replay) == 1 and len(images()) == 2, images()
            live_generation = replay["generation"]
            # Even a same-size, same-timestamp edit must not reuse stale bytes.
            damaged = work / "damaged.dll"
            damaged.write_bytes(b"XX" + module.read_bytes()[2:])
            shutil.copystat(module, damaged)
            damaged.replace(module)
            broken = request(port, {"id": 11, "command": "moduleReload",
                                    "node": "module"})
            if broken.get("ok"):
                raise RuntimeError("a broken module replaced the live generation")
            unchanged = request(port, {"id": 12, "command": "moduleState",
                                       "node": "module"})
            if int(unchanged.get("generation", 0)) != live_generation:
                raise RuntimeError(
                    f"broken module changed the generation: {unchanged}")
            if state_count(unchanged) != 1:
                raise RuntimeError(
                    f"broken module lost the live state: {unchanged}")
            shot = request(port, {"id": 13, "command": "screenshot",
                                  "path": str(shot3)})
            if not shot.get("ok") or count_color(shot3, b"\x8f\x2f\x2f") < 1000:
                raise RuntimeError("broken module disturbed the live frame")

            assert images() == [live], images()
            shutil.copy2(failed, module)
            partial = request(port, {"id": 15, "command": "moduleReload", "node": "module"})
            assert not partial.get("ok") and "init failed" in partial["error"], partial
            assert images() == [live], images()
            shutil.copy2(v2, module)
            recovered = request(port, {"id": 14, "command": "moduleReload",
                                       "node": "module"})
            if not recovered.get("ok") or int(
                    recovered.get("generation", 0)) <= live_generation:
                raise RuntimeError(
                    f"valid module did not recover after a failure: {recovered}")
            if state_count(recovered) != 1:
                raise RuntimeError(
                    f"recovery lost module state: {recovered}")

            assert len(images()) == 1 and not live.exists(), images()
            doc = json.loads(scene.read_text())
            attached = scene.read_text()
            doc["root"]["children"] = [{"id": "removed", "type": "label", "text": "OK"}]
            scene.write_text(json.dumps(doc))
            detached = request(port, {"id": 16, "command": "reload"})
            assert detached.get("ok") and not images(), (detached, images())
            # A legacy module may have registered native callbacks before
            # failing init. It must remain mapped without blocking recovery.
            scene.write_text(attached)
            assert request(port, {"id": 17, "command": "reload"}).get("ok")
            assert request(port, {"id": 18, "command": "moduleState",
                                  "node": "module"}).get("ok")
            original, = images()
            shutil.copy2(legacy, module)
            refused = request(port, {"id": 19, "command": "moduleReload", "node": "module"})
            assert not refused.get("ok") and "init failed" in refused["error"], refused
            pinned = set(images()) - {original}
            assert pinned
            shutil.copy2(v1, module)
            recovery = request(port, {"id": 20, "command": "moduleReload", "node": "module"})
            assert recovery.get("ok") and not original.exists(), recovery
            assert pinned.issubset(images())
            succeeded = True
            print("ui module test passed: state and pixels retained, failed loads and "
                  "partial init rolled back, replaced and detached images removed, "
                  "legacy callbacks protected")
            return 0
        finally:
            try:
                request(port, {"id": 99, "command": "close"}, timeout=5.0)
            except Exception:
                pass
            try:
                host.wait(timeout=5)
            except subprocess.TimeoutExpired:
                host.terminate()
                try:
                    host.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    host.kill()
            stderr = host.stderr.read()
            if not succeeded and stderr and "ui-module:" in stderr:
                print(stderr[-2000:], file=sys.stderr)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"ui module test failed: {error}", file=sys.stderr)
        raise SystemExit(1)
