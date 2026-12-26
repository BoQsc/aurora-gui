#!/usr/bin/env python3
"""Verify dependency-aware target selection in the live source watcher."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

APP = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(APP / "tools"))

import live_dev

STATUS = APP / "build" / "live-status.json"
CONVERSATION = APP / "build" / "conversation.dll"
COMMANDS = APP / "build" / "commands.dll"
CONTROLLER = APP / "build" / "opencode-lite-v2-controller.dll"


def names(paths) -> set[str]:
    return {Path(path).name for path in paths}


def test_graph() -> None:
    closures = live_dev.target_closures()
    conversation = names(closures["conversation"])
    assert {"conversation_module.d", "store.d", "settings.d", "messages.d",
            "ui_module_abi.d", "module_markdown.d", "transcript.d"} <= conversation, conversation
    assert "controller.d" not in conversation
    commands = names(closures["commands"])
    assert commands == {"commands_module.d", "ui_module_abi.d",
                        "module_runtime.d", "module_ui.d", "text_preview.d"}, commands
    controller = names(closures["controller"])
    assert {"plugin_entry.d", "plugin_main.d", "controller_main.d",
            "controller.d", "session.d", "http.d"} <= controller, controller

    source = APP / "source"
    cases = {
        "conversation_module.d": ["conversation"],
        "sessions_module.d": ["sessions"],
        "opencodelite/rail.d": ["sessions"],
        "commands_module.d": ["commands"],
        "settings_module.d": ["settings"],
        "opencodelite/store.d": ["conversation", "sessions", "controller"],
        "opencodelite/settings.d":
            ["conversation", "sessions", "settings", "controller"],
        "opencodelite/controller.d": ["controller"],
    }
    for relative, expected in cases.items():
        targets, host_only = live_dev.affected([source / relative])
        assert targets == expected, (relative, targets, expected)
        assert not host_only, (relative, host_only)

    for relative in ("hostlite.d", "opencodelite/widgets.d"):
        targets, host_only = live_dev.affected([source / relative])
        assert targets == [], (relative, targets)
        assert names(host_only) == {Path(relative).name}, (relative, host_only)

    core = APP.parents[1] / "aurora-host-core" / "source" / "aurorahost"
    targets, host_only = live_dev.affected([core / "ui_module_abi.d"])
    assert "conversation" in targets and "sessions" in targets, targets
    assert names(host_only) == {"ui_module_abi.d"}, host_only
    targets, host_only = live_dev.affected([core / "module_ui.d"])
    assert targets == ["conversation", "sessions", "commands", "settings"]
    assert not host_only, host_only
    targets, host_only = live_dev.affected([source / "opencodelite/pluginloader.d"])
    assert "controller" in targets and names(host_only) == {"pluginloader.d"}
    targets, host_only = live_dev.affected([core / "scene.d"])
    assert names(host_only) == {"scene.d"}, host_only

    framework = (APP.parents[1] / "aurora-d" / "source" / "aurora" /
                 "canvas.d")
    targets, host_only = live_dev.affected([framework])
    assert "controller" in targets, targets
    assert names(host_only) == {"canvas.d"}, host_only
    grapheme = (APP.parents[1] / "aurora-standard" / "source" / "aurora" /
                "standard" / "text" / "unicode" / "grapheme.d")
    targets, host_only = live_dev.affected([grapheme])
    assert names(host_only) == {"grapheme.d"}, host_only

    removed = source / "opencodelite" / "removed-module.d"
    targets, host_only = live_dev.affected([removed])
    assert targets == list(live_dev.TARGET_ORDER), targets
    assert names(host_only) == {"removed-module.d"}, host_only


def test_incremental_imports() -> None:
    roots = live_dev.WATCH_ROOTS
    try:
        with tempfile.TemporaryDirectory(prefix="lite-imports-") as directory:
            folder = Path(directory).resolve()
            live_dev.WATCH_ROOTS = (folder,)
            main = folder / "main.d"
            dep = folder / "dep.d"
            dep.write_text("module dep;\n")
            main.write_text("module main;\nimport dep;\n")
            assert live_dev.closure([main], *live_dev.read_graph()) == {main, dep}
            main.write_text("module main;\n")
            assert live_dev.closure([main], *live_dev.read_graph()) == {main}
            dep.unlink()
            assert "dep" not in live_dev.read_graph()[0]
            assert len(live_dev._imports) == 1
    finally:
        live_dev.WATCH_ROOTS = roots


def test_activation_feedback() -> None:
    original = live_dev.module_generation
    try:
        replies = iter([4, 4, 5, None])
        live_dev.module_generation = lambda port, node, published=False: next(replies)
        assert live_dev.activated_generation(1, "preview", 4) == 5
        assert live_dev.activated_generation(1, "preview", 5) is None
        assert live_dev.activated_generation(1, "preview", None) is None
    finally:
        live_dev.module_generation = original


def test_changed_paths() -> None:
    previous = (("a.d", 1, 10), ("b.d", 2, 20))
    current = (("a.d", 1, 10), ("b.d", 3, 20), ("c.d", 4, 30))
    changed = live_dev.changed_paths(previous, current)
    assert names(changed) == {"b.d", "c.d"}, changed
    removed = live_dev.changed_paths(previous, (("a.d", 1, 10),))
    assert names(removed) == {"b.d"}, removed


def test_dispatch_paths() -> None:
    calls: list[bool] = []
    original = live_dev.build_module
    try:
        live_dev.build_module = lambda probe, builds=None, on_start=None: calls.append(probe) or (True, "")
        ok = live_dev.run_build("auto", False, 0,
                                [APP / "source" / "hostlite.d"])
        assert ok and not calls, (ok, calls)
        document = json.loads(STATUS.read_text(encoding="utf-8"))
        assert document["state"] == "host", document
        assert document["targets"] == [], document
        assert any(item.endswith("hostlite.d")
                   for item in document["host_rebuild"]), document

        live_dev.build_module = lambda probe, builds=None, on_start=None: (False, "synthetic failure")
        ok = live_dev.run_build("conversation", False, 0)
        assert ok is False
        document = json.loads(STATUS.read_text(encoding="utf-8"))
        assert document["state"] == "error", document
        assert "synthetic failure" in document["error"], document
        assert document["targets"] == ["conversation"], document
    finally:
        live_dev.build_module = original


def test_watch_loop() -> None:
    original_roots = live_dev.WATCH_ROOTS
    original_build = live_dev.run_build
    original_stale = live_dev.stale_targets
    calls: list = []
    folder = Path(tempfile.mkdtemp(prefix="lite-watch-loop-"))
    probe = folder / "probe.d"
    probe.write_text("module probe;\n", encoding="utf-8")
    live_dev.WATCH_ROOTS = (folder,)
    live_dev.stale_targets = lambda: []
    live_dev.run_build = lambda target, is_probe, port, changed=None, builds=None: (
        calls.append((target, [Path(path).name for path in (changed or [])]))
        or True)
    try:
        result = live_dev.watch("auto", 0, poll=0.02, debounce=0.02,
                                seconds=0.25)
        assert result == 0 and not calls, (result, calls)
        timer = threading.Timer(
            0.2, lambda: probe.write_text("module probe;\n// edit\n",
                                          encoding="utf-8"))
        timer.start()
        result = live_dev.watch("auto", 0, poll=0.02, debounce=0.02,
                                seconds=1.0)
        timer.join()
        assert result == 0, result
        if not any("probe.d" in names for _, names in calls):
            raise RuntimeError(f"watch loop missed a change: {calls}")
    finally:
        live_dev.WATCH_ROOTS = original_roots
        live_dev.stale_targets = original_stale
        live_dev.run_build = original_build


def test_stale_targets() -> None:
    original_closures = live_dev.target_closures
    original_artifacts = live_dev.TARGET_ARTIFACTS
    folder = Path(tempfile.mkdtemp(prefix="lite-stale-"))
    source = folder / "a.d"
    source.write_text("module a;\n", encoding="utf-8")
    artifacts = {name: folder / f"{name}.dll"
                 for name in live_dev.TARGET_ORDER}
    live_dev.target_closures = lambda: {
        name: {source} for name in live_dev.TARGET_ORDER}
    live_dev.TARGET_ARTIFACTS = artifacts
    try:
        stale = live_dev.stale_targets()
        assert stale == list(live_dev.TARGET_ORDER), stale
        for artifact in artifacts.values():
            artifact.write_text("built", encoding="utf-8")
        source_mtime = source.stat().st_mtime_ns
        built_mtime = source_mtime + 1_000_000
        for artifact in artifacts.values():
            os.utime(artifact, ns=(built_mtime, built_mtime))
        stale = live_dev.stale_targets()
        assert stale == [], stale
        touched = source_mtime + 2_000_000
        os.utime(source, ns=(touched, touched))
        stale = live_dev.stale_targets()
        assert stale == list(live_dev.TARGET_ORDER), stale
    finally:
        live_dev.target_closures = original_closures
        live_dev.TARGET_ARTIFACTS = original_artifacts


def test_watch_startup_stale() -> None:
    original_roots = live_dev.WATCH_ROOTS
    original_stale = live_dev.stale_targets
    original_build = live_dev.build_targets
    calls: list = []
    folder = Path(tempfile.mkdtemp(prefix="lite-watch-start-"))
    (folder / "probe.d").write_text("module probe;\n", encoding="utf-8")
    live_dev.WATCH_ROOTS = (folder,)
    live_dev.stale_targets = lambda: ["commands"]
    live_dev.build_targets = (
        lambda targets, label, probe, port, host_only=None, builds=None:
        calls.append((list(targets), label)) or True)
    try:
        result = live_dev.watch("auto", 0, poll=0.02, debounce=0.02,
                                seconds=0.2)
        assert result == 0, result
        if not calls or calls[0][0] != ["commands"]:
            raise RuntimeError(f"startup stale rebuild missing: {calls}")
    finally:
        live_dev.WATCH_ROOTS = original_roots
        live_dev.stale_targets = original_stale
        live_dev.build_targets = original_build


def run_once(*args: str) -> dict:
    completed = subprocess.run(
        [sys.executable, "-B", "tools/live_dev.py", "--once", "--port", "0",
         *args], cwd=APP, capture_output=True, text=True, timeout=300)
    if completed.returncode != 0:
        raise RuntimeError(
            "live_dev failed:\n" + completed.stdout + completed.stderr)
    return json.loads(STATUS.read_text(encoding="utf-8"))


def test_incremental_builds() -> None:
    for artifact in (CONVERSATION, COMMANDS):
        if not artifact.is_file():
            raise RuntimeError(f"missing build artifact: {artifact}")
    conversation_before = CONVERSATION.stat().st_mtime_ns
    controller_before = (
        CONTROLLER.stat().st_mtime_ns if CONTROLLER.is_file() else None)

    document = run_once("--target", "auto", "--changed",
                        "source/conversation_module.d")
    assert document["state"] == "live", document
    assert document["targets"] == ["conversation"], document
    if CONVERSATION.stat().st_mtime_ns == conversation_before:
        raise RuntimeError("conversation module was not rebuilt")
    controller_after = (
        CONTROLLER.stat().st_mtime_ns if CONTROLLER.is_file() else None)
    if controller_after != controller_before:
        raise RuntimeError("controller was rebuilt for a conversation-only edit")

    conversation_after = CONVERSATION.stat().st_mtime_ns
    document = run_once("--target", "auto", "--changed",
                        "source/hostlite.d")
    assert document["state"] == "host", document
    assert document["targets"] == [], document
    assert any(item.endswith("hostlite.d")
               for item in document["host_rebuild"]), document
    if CONVERSATION.stat().st_mtime_ns != conversation_after:
        raise RuntimeError("host-only change rebuilt the conversation module")

    commands_before = COMMANDS.stat().st_mtime_ns
    document = run_once("--target", "auto", "--changed",
                        "source/commands_module.d")
    assert document["state"] == "live", document
    assert document["targets"] == ["commands"], document
    if COMMANDS.stat().st_mtime_ns == commands_before:
        raise RuntimeError("commands module was not rebuilt")
    if CONVERSATION.stat().st_mtime_ns != conversation_after:
        raise RuntimeError("commands-only change rebuilt the conversation module")


def main() -> int:
    test_graph()
    test_incremental_imports()
    test_activation_feedback()
    test_changed_paths()
    test_dispatch_paths()
    test_watch_loop()
    test_stale_targets()
    test_watch_startup_stale()
    test_incremental_builds()
    print("live dev targets passed: dependency mapping, host-only detection, "
          "and incremental module rebuilds")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"live dev targets failed: {error}", file=sys.stderr)
        raise SystemExit(1)
