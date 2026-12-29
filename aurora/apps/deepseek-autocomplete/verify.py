#!/usr/bin/env python3
"""Verify DeepSeek Autocomplete on the shared Aurora Host.

The default run uses a disposable fixture and the real DeepSeek route configured
in Aurora OpenCode Pro. ``--error-fixture`` coverage uses a separate disposable
fixture pointed at an unreachable local endpoint through the documented
AURORA_AUTOCOMPLETE_SETTINGS override.

Coverage: chunking units, native Vulkan host, layout at minimum/default/large,
empty state, tooltip overlay, async suggestion, Tab word/sentence/paragraph
acceptance, button and menu actions, dismiss/refresh, HTTP error UI, persisted
draft and live reloads (scene + app.py, syntax/restore/handler failures), pixel
contrast, ghost rendering and clean exit.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time

PROJECT = Path(__file__).resolve().parent
AURORA = PROJECT.parents[1]
sys.path.insert(0, str(AURORA / "aurora-host/tools"))
from live_scene_app import LiveWorkflowViolation, build_host, refuse_if_live_host_running

LAUNCH_HINT = "Run from the repository root or set PYTHONPATH so aurora-host/tools resolves."


def load_app_module():
    spec = importlib.util.spec_from_file_location("autocomplete_app_under_test", PROJECT / "app.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def unit_checks(app) -> None:
    suggestion = " jumps over the lazy dog. Next sentence follows here.\n\nAnother paragraph follows."
    chunk, rest = app._take_chunk(suggestion, "word")
    assert chunk == " jumps" and rest == " over the lazy dog. Next sentence follows here.\n\nAnother paragraph follows.", (chunk, rest)
    chunk, rest = app._take_chunk(suggestion, "sentence")
    assert chunk == " jumps over the lazy dog. " and rest == "Next sentence follows here.\n\nAnother paragraph follows.", (chunk, rest)
    chunk, rest = app._take_chunk(suggestion, "paragraph")
    assert chunk == " jumps over the lazy dog. Next sentence follows here.\n\n" and rest == "Another paragraph follows.", (chunk, rest)
    chunk, rest = app._take_chunk(" short and final", "sentence")
    assert chunk == " short and final" and rest == "", (chunk, rest)
    assert app._prepare_suggestion(' jumps over the lazy dog.', "The quick brown fox") == " jumps over the lazy dog."
    assert app._prepare_suggestion("jumps over.", "The quick brown fox") == "jumps over."
    assert app._prepare_suggestion(" jumps over.", "The quick brown fox gives") == " jumps over."
    assert app._prepare_suggestion("jumps over.", "The quick brown fox gives") == "jumps over."
    assert app._prepare_suggestion("The end.", "Done") == " The end."
    assert app._prepare_suggestion("", "Draft") == ""
    # Tab detection: exactly the host editor's four-space insertion.
    assert app._tab_insert_start("The quick", 9, 9, "The quick    ", 13, 13) == 9
    assert app._tab_insert_start("The quick", 9, 9, "The quick ", 10, 10) is None
    assert app._tab_insert_start("ab", 1, 1, "a    b", 5, 5) == 1
    # Provider normalization and missing-settings error path.
    assert app._model_for_endpoint("https://opencode.ai/zen/go/v1", "deepseek/deepseek-v4.1-flash") == "deepseek-v4.1-flash"
    assert app._model_for_endpoint("https://api.commandcode.ai/provider/v1", "deepseek-v4.1-flash") == "deepseek/deepseek-v4.1-flash"
    old = os.environ.get("AURORA_AUTOCOMPLETE_SETTINGS")
    os.environ["AURORA_AUTOCOMPLETE_SETTINGS"] = str(PROJECT / "build" / "definitely-missing-settings.json")
    try:
        try:
            app._provider_candidates()
            raise AssertionError("missing settings should raise")
        except app.SuggestionError as error:
            assert "settings weren't found" in str(error), str(error)
    finally:
        if old is None:
            os.environ.pop("AURORA_AUTOCOMPLETE_SETTINGS", None)
        else:
            os.environ["AURORA_AUTOCOMPLETE_SETTINGS"] = old


def request(port, command, **fields):
    request_id = int.from_bytes(os.urandom(6), "big")
    with socket.create_connection(("127.0.0.1", port), timeout=10) as client:
        client.sendall((json.dumps(dict(id=request_id, command=command, **fields)) + "\n").encode())
        for line in client.makefile("r", encoding="utf-8"):
            if line.startswith("RESPONSE "):
                result = json.loads(line[9:])
                if result.get("id") != request_id:
                    continue
                if not result.get("ok"):
                    raise RuntimeError(result)
                return result
    raise RuntimeError("host closed its control connection")


def until(predicate, timeout=15, interval=0.05, what="condition"):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        try:
            result = predicate()
            if result:
                return result
        except (OSError, ValueError, KeyError) as error:
            last = error
        time.sleep(interval)
    raise RuntimeError(f"timed out waiting for {what}" + (f": {last}" if last else ""))


def tree_text(port, node):
    for entry in request(port, "tree")["nodes"]:
        if entry.get("id") == node:
            return entry.get("text", "")
    raise KeyError(node)


def editor_text(port):
    return request(port, "getText", node="editor")["text"]


def ghost_text(port):
    return request(port, "getText", node="ghost")["text"]


def node_center(port, node):
    rect = request(port, "getBounds", node=node)["rect"]
    return rect["x"] + rect["width"] / 2, rect["y"] + rect["height"] / 2


def click_node(port, node):
    x, y = node_center(port, node)
    request(port, "uiClick", x=round(x), y=round(y))


def press_key(port, key):
    request(port, "key", key=key, kind="down")
    request(port, "key", key=key, kind="up")


def contrast(a, b):
    def luminance(rgb):
        values = [value / 255 for value in rgb]
        values = [value / 12.92 if value <= .04045 else ((value + .055) / 1.055) ** 2.4 for value in values]
        return sum(x * weight for x, weight in zip(values, (.2126, .7152, .0722)))
    low, high = sorted((luminance(a), luminance(b)))
    return (high + .05) / (low + .05)


def find_node(node, node_id):
    if isinstance(node, dict):
        if node.get("id") == node_id:
            return node
        for child in node.get("children", []) or []:
            found = find_node(child, node_id)
            if found is not None:
                return found
    return None


def wait_tooltip(port, node, timeout=4):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        state = request(port, "tooltipState")["tooltip"]
        last = state
        if state.get("visible") is True and state.get("node") == node:
            return state
        time.sleep(.05)
    raise RuntimeError(f"tooltip did not appear for {node}: {last}")


def launch_fixture(exe, output, env_extra=None, label="host-check"):
    fixture = Path(tempfile.mkdtemp(prefix=f".{label}-", dir=AURORA / "apps")).resolve()
    log = (output / f"{label}.log").open("w", encoding="utf-8")
    for name in ("run.py", "app.py", "scene.json"):
        shutil.copy2(PROJECT / name, fixture / name)
    scene_path = fixture / "scene.json"
    scene = json.loads(scene_path.read_text(encoding="utf-8"))
    window = scene.get("window")
    if isinstance(window, dict):
        window["title"] = str(window.get("title", "Aurora app")) + " (verification fixture)"
        titlebar = find_node(scene.get("root", {}), "app-titlebar")
        if titlebar is not None:
            titlebar["text"] = window["title"]
    scene_path.write_text(json.dumps(scene), encoding="utf-8")
    env = os.environ.copy()
    env.pop("AURORA_AUTOCOMPLETE_SETTINGS", None)
    if env_extra:
        env.update(env_extra)
    process = subprocess.Popen(
        [sys.executable, "-B", str(fixture / "run.py"), "--host", str(exe), "--minimized"],
        stdout=log, stderr=subprocess.STDOUT, env=env,
        creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0,
    )
    meta_path = fixture / "build/live.json"
    meta = until(lambda: json.loads(meta_path.read_text()) if meta_path.exists() else None,
                 20, .05, "fixture host metadata")
    port, pid = meta["port"], meta["hostPid"]
    until(lambda: json.loads(meta_path.read_text()).get("generation") == 1,
          20, .05, "initial restore")
    return {"fixture": fixture, "process": process, "log": log, "port": port,
            "pid": pid, "meta_path": meta_path, "state_path": fixture / "build/state.json",
            "scene_path": scene_path, "output": output}


def close_fixture(ctx):
    port = ctx.get("port")
    if port:
        try:
            request(port, "close")
        except OSError:
            pass
    process = ctx["process"]
    try:
        process.wait(timeout=10)
    except subprocess.TimeoutExpired:
        process.terminate()
        process.wait(timeout=5)
    ctx["log"].close()
    fixture = ctx["fixture"]
    if fixture.parent != (AURORA / "apps").resolve() or not fixture.name.startswith((".host-check-", ".error-check-")):
        raise RuntimeError("refusing cleanup outside the owned fixture")
    shutil.rmtree(fixture, ignore_errors=True)


def wait_suggestion(ctx, timeout=30):
    def ready():
        data = json.loads(ctx["state_path"].read_text(encoding="utf-8"))
        suggestion = data.get("suggestion", "")
        if suggestion and data.get("suggestionText") == data.get("text") and data.get("suggestionCursor") == data.get("cursor"):
            return data
        if data.get("error") and not suggestion:
            raise AssertionError(f"DeepSeek error during verification: {data['error']}")
        return None
    return until(ready, timeout, .08, "DeepSeek suggestion")


def accept_with_tab(ctx, app, port, mode):
    state = json.loads(ctx["state_path"].read_text(encoding="utf-8"))
    assert state.get("mode") == mode, (state.get("mode"), mode)
    suggestion = state.get("suggestion", "")
    assert suggestion, "no suggestion available for Tab acceptance"
    text_before, cursor = state["text"], state["cursor"]
    accepted = state["accepted"]
    chunk, rest = app._take_chunk(suggestion, mode)
    assert chunk, (mode, suggestion)
    request(port, "setSelection", node="editor", start=cursor, end=cursor)
    press_key(port, "tab")
    until(lambda: json.loads(ctx["state_path"].read_text(encoding="utf-8")).get("accepted") == accepted + 1,
          10, .05, f"Tab acceptance in {mode} mode")
    after = json.loads(ctx["state_path"].read_text(encoding="utf-8"))
    expected = text_before[:cursor] + chunk + text_before[cursor:]
    assert after["text"] == expected, (after["text"], expected)
    assert after["cursor"] == cursor + len(chunk), (after["cursor"], cursor, len(chunk))
    assert request(port, "getText", node="editor")["text"] == expected
    editor_state = request(port, "getEditorState", node="editor")
    assert editor_state["cursor"] == after["cursor"], editor_state
    if rest.strip():
        assert after["suggestion"] == rest, (after["suggestion"], rest)
        assert after["suggestionText"] == expected and after["suggestionCursor"] == after["cursor"]
        until(lambda: ghost_text(port) == rest.strip(), 5, .05, "remaining ghost text")
    else:
        # A fresh suggestion may already be in flight; it must stay consistent if present.
        if after.get("suggestion"):
            assert after["suggestionText"] == after["text"] and after["suggestionCursor"] == after["cursor"]
    return after


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", type=Path)
    args = parser.parse_args()
    app = load_app_module()
    unit_checks(app)
    refuse_if_live_host_running(PROJECT / "build", "verification fixture")
    exe = args.host or build_host()
    output = PROJECT / "build"
    output.mkdir(exist_ok=True)
    ctx = None
    error_ctx = None
    try:
        ctx = launch_fixture(exe, output)
        port, pid = ctx["port"], ctx["pid"]
        meta_path, state_path = ctx["meta_path"], ctx["state_path"]
        assert request(port, "status")["renderer"] == "Vulkan"
        request(port, "restoreWindow")

        # Layout at minimum, default and large sizes.
        for width, height in ((960, 640), (1180, 820), (1920, 1040)):
            issues = request(port, "layoutAudit", width=width, height=height)["issues"]
            assert not issues, (width, height, issues)

        assert editor_text(port) == "" and ghost_text(port) == ""
        assert tree_text(port, "status").startswith("Start typing")
        assert tree_text(port, "accepted-count") == "0 accepted"
        assert tree_text(port, "suggestion-meta") == "Waiting for your draft"
        request(port, "screenshot", path=str(output / "autocomplete-empty.ppm"))
        request(port, "trigger", node="accept-button", action="accept")
        time.sleep(.25)
        assert editor_text(port) == "" and ghost_text(port) == ""
        assert tree_text(port, "status").startswith("Start typing"), tree_text(port, "status")
        request(port, "trigger", node="editor", action="dismiss")
        until(lambda: "dismissed" in tree_text(port, "status"), 5, .05, "empty dismiss status")

        # Hover tooltip overlay (pixel + protocol evidence).
        request(port, "uiMove", x=round(node_center(port, "editor")[0]), y=round(node_center(port, "editor")[1]))
        x, y = node_center(port, "mode-sentence")
        request(port, "uiMove", x=round(x), y=round(y))
        tip = wait_tooltip(port, "mode-sentence")
        assert "Tab accepts through the end of the next sentence" in tip.get("text", ""), tip
        tip_shot = output / "autocomplete-tooltip.ppm"
        request(port, "screenshot", path=str(tip_shot))
        request(port, "uiMove", x=round(node_center(port, "editor")[0]), y=round(node_center(port, "editor")[1]))
        until(lambda: request(port, "tooltipState")["tooltip"].get("visible") is False,
              4, .05, "tooltip dismissal")

        # Typing -> debounced async DeepSeek suggestion -> ghost preview.
        draft = "The quick brown fox"
        request(port, "setText", node="editor", text=draft, notify=True)
        until(lambda: json.loads(state_path.read_text(encoding="utf-8")).get("text") == draft,
              5, .05, "draft persistence")
        until(lambda: tree_text(port, "status").startswith("DeepSeek is thinking"), 3, .05, "thinking status")
        state = wait_suggestion(ctx)
        assert state["suggestionText"] == draft and state["suggestionCursor"] == len(draft)
        assert ghost_text(port) == state["suggestion"].strip()
        assert tree_text(port, "status").startswith("Ready — Tab accepts the next word."), tree_text(port, "status")
        assert "ms" in tree_text(port, "suggestion-meta"), tree_text(port, "suggestion-meta")
        request(port, "screenshot", path=str(output / "autocomplete-ready.ppm"))

        from PIL import Image
        empty_img = Image.open(output / "autocomplete-empty.ppm").convert("RGB")
        ready_img = Image.open(output / "autocomplete-ready.ppm").convert("RGB")
        ghost_rect = request(port, "getBounds", node="ghost")["rect"]
        logical = request(port, "status")["window"]
        sx, sy = ready_img.width / logical["width"], ready_img.height / logical["height"]
        region = (
            max(0, round((ghost_rect["x"] + 8) * sx)), max(0, round((ghost_rect["y"] + 8) * sy)),
        )
        changed = 0
        for gx in range(region[0], min(ready_img.width, round((ghost_rect["x"] + ghost_rect["width"] - 8) * sx)), 3):
            for gy in range(region[1], min(ready_img.height, round((ghost_rect["y"] + ghost_rect["height"] - 8) * sy)), 3):
                if empty_img.getpixel((gx, gy)) != ready_img.getpixel((gx, gy)):
                    changed += 1
        assert changed > 20, f"ghost preview text did not visibly render ({changed} sampled pixels changed)"
        colors = set()
        for gx in range(region[0], min(ready_img.width, round((ghost_rect["x"] + ghost_rect["width"] - 8) * sx)), 2):
            for gy in range(region[1], min(ready_img.height, round((ghost_rect["y"] + ghost_rect["height"] - 8) * sy)), 2):
                colors.add(ready_img.getpixel((gx, gy)))
        assert len(colors) > 6, f"ghost preview is not visibly rendering text ({len(colors)} colors)"

        # Word mode: real Tab key insertion is detected and accepted.
        first = accept_with_tab(ctx, app, port, "word")
        assert first["accepted"] == 1
        assert tree_text(port, "accepted-count") == "1 accepted"
        # Second consecutive word accept from the remaining suggestion, if present.
        if json.loads(state_path.read_text(encoding="utf-8")).get("suggestion"):
            second = accept_with_tab(ctx, app, port, "word")
            assert second["accepted"] == 2
        request(port, "screenshot", path=str(output / "autocomplete-word-accepted.ppm"))

        # Sentence mode via a real pointer click.
        click_node(port, "mode-sentence")
        until(lambda: json.loads(state_path.read_text(encoding="utf-8")).get("mode") == "sentence", 5, .05, "sentence mode")
        if not json.loads(state_path.read_text(encoding="utf-8")).get("suggestion"):
            wait_suggestion(ctx)
        until(lambda: tree_text(port, "status").startswith("Ready — Tab accepts the next sentence."),
              5, .05, "sentence ready status")
        sentence_state = accept_with_tab(ctx, app, port, "sentence")

        # Paragraph mode.
        click_node(port, "mode-paragraph")
        until(lambda: json.loads(state_path.read_text(encoding="utf-8")).get("mode") == "paragraph", 5, .05, "paragraph mode")
        if not json.loads(state_path.read_text(encoding="utf-8")).get("suggestion"):
            wait_suggestion(ctx)
        until(lambda: tree_text(port, "status").startswith("Ready — Tab accepts the next paragraph."),
              5, .05, "paragraph ready status")
        after_paragraph = accept_with_tab(ctx, app, port, "paragraph")
        assert after_paragraph["accepted"] == sentence_state["accepted"] + 1

        # Refresh button + Accept button + context-menu actions.
        click_node(port, "refresh")
        state = wait_suggestion(ctx)
        before_button = state["text"]
        before_cursor = state["cursor"]
        before_accepted = state["accepted"]
        chunk, _rest = app._take_chunk(state["suggestion"], "paragraph")
        expected_button = before_button[:before_cursor] + chunk + before_button[before_cursor:]
        click_node(port, "accept-button")
        until(lambda: json.loads(state_path.read_text(encoding="utf-8")).get("text") == expected_button,
              5, .05, "Accept button insertion")
        until(lambda: json.loads(state_path.read_text(encoding="utf-8")).get("accepted") == before_accepted + 1,
              5, .05, "Accept button count")
        if not json.loads(state_path.read_text(encoding="utf-8")).get("suggestion"):
            wait_suggestion(ctx)
        request(port, "trigger", node="editor", action="dismiss")
        until(lambda: json.loads(state_path.read_text(encoding="utf-8")).get("suggestion") == "", 5, .05, "dismiss")
        until(lambda: "dismissed" in tree_text(port, "status"), 5, .05, "dismiss status")
        assert ghost_text(port) == ""
        request(port, "trigger", node="editor", action="accept-sentence")
        until(lambda: "No suggestion to accept yet" in tree_text(port, "status"), 5, .05, "dismissed accept status")
        click_node(port, "refresh")
        before_menu = wait_suggestion(ctx)
        chunk, _rest = app._take_chunk(before_menu["suggestion"], "sentence")
        expected_menu = (
            before_menu["text"][:before_menu["cursor"]] + chunk + before_menu["text"][before_menu["cursor"]:]
        )
        request(port, "trigger", node="editor", action="accept-sentence")
        until(lambda: json.loads(state_path.read_text(encoding="utf-8")).get("text") == expected_menu,
              5, .05, "context-menu sentence acceptance")

        # Persistence: draft/cursor/mode/suggestion in state.json and across a scene reload.
        persisted = json.loads(state_path.read_text(encoding="utf-8"))
        assert persisted["text"] == editor_text(port)
        selection = request(port, "getEditorState", node="editor")
        assert selection["cursor"] == persisted["cursor"]
        scene = json.loads(ctx["scene_path"].read_text(encoding="utf-8"))
        find_node(scene["root"], "heading")["text"] = "Updated draft workspace"
        ctx["scene_path"].write_text(json.dumps(scene), encoding="utf-8")
        until(lambda: tree_text(port, "heading") == "Updated draft workspace", 8, .05, "scene reload")
        assert editor_text(port) == persisted["text"]
        selection = request(port, "getEditorState", node="editor")
        assert {selection["cursor"], selection["anchor"]} == {persisted["cursor"], persisted["anchor"]}

        # App controller reload: state and same host PID survive; broken edits recover.
        original = (PROJECT / "app.py").read_text(encoding="utf-8")
        app_path = ctx["fixture"] / "app.py"
        changed = original + (
            "\n_original_restore = restore\n"
            "def restore(host, state):\n"
            "    _original_restore(host, state)\n"
            "    host.request('setText', node='accepted-count', text='Reloaded ' + str(state.get('accepted', 0)))\n"
        )
        app_path.write_text(changed, encoding="utf-8")
        until(lambda: json.loads(meta_path.read_text()).get("generation") == 2, 10, .05, "controller generation 2")
        until(lambda: tree_text(port, "accepted-count") == f"Reloaded {persisted['accepted']}", 5, .05, "reloaded projection")
        assert editor_text(port) == persisted["text"]
        selection = request(port, "getEditorState", node="editor")
        assert {selection["cursor"], selection["anchor"]} == {persisted["cursor"], persisted["anchor"]}
        app_path.write_text(changed + "\ndef broken(:\n", encoding="utf-8")
        until(lambda: json.loads(meta_path.read_text()).get("reloadError"), 8, .05, "syntax reload error")
        assert json.loads(meta_path.read_text())["generation"] == 2
        assert tree_text(port, "accepted-count") == f"Reloaded {persisted['accepted']}"
        app_path.write_text(changed + (
            "\ndef restore(host, state):\n"
            "    state['accepted'] = 999\n"
            "    host.request('setText', node='accepted-count', text='partial change')\n"
            "    raise RuntimeError('restore failed')\n"
        ), encoding="utf-8")
        until(lambda: json.loads(meta_path.read_text()).get("reloadError") == "restore failed", 8, .05, "restore failure")
        assert tree_text(port, "accepted-count") == f"Reloaded {persisted['accepted']}"
        assert json.loads(state_path.read_text())["accepted"] == persisted["accepted"]
        app_path.write_text(original + (
            "\ndef handle(host, state, event):\n"
            "    state['accepted'] = 999\n"
            "    raise RuntimeError('handler failed')\n"
        ), encoding="utf-8")
        until(lambda: json.loads(meta_path.read_text()).get("generation") == 3, 10, .05, "controller generation 3")
        until(lambda: json.loads(meta_path.read_text()).get("controllerError") == "handler failed",
              8, .05, "handler failure")
        assert json.loads(state_path.read_text())["accepted"] == persisted["accepted"]
        assert editor_text(port) == persisted["text"]
        app_path.write_text(original, encoding="utf-8")
        until(lambda: json.loads(meta_path.read_text()).get("generation") == 4, 10, .05, "controller generation 4")
        until(lambda: json.loads(meta_path.read_text()).get("controllerError") == "", 8, .05, "controller recovery")
        assert json.loads(meta_path.read_text())["hostPid"] == pid
        assert editor_text(port) == persisted["text"]

        # Clear draft then type again for the final screenshot. Wait for the
        # controller's committed cleared state so the new draft is sequenced
        # after the clear action's own programmatic selection.
        click_node(port, "clear")
        until(lambda: editor_text(port) == "", 5, .05, "clear draft")
        until(lambda: (lambda data: data.get("text") == "" and data.get("cursor") == 0
                       and data.get("accepted") == 0
                       and str(data.get("statusText", "")).startswith("Start typing"))
              (json.loads(state_path.read_text(encoding="utf-8"))),
              5, .05, "committed clear state")
        until(lambda: ghost_text(port) == "" and tree_text(port, "accepted-count") == "0 accepted",
              5, .05, "clear UI")
        request(port, "setText", node="editor", text="The quick brown fox", notify=True)
        wait_suggestion(ctx)
        assert ghost_text(port) != ""
        request(port, "uiMove", x=round(node_center(port, "editor")[0]), y=round(node_center(port, "editor")[1]))
        until(lambda: request(port, "tooltipState")["tooltip"].get("visible") is False,
              4, .05, "final tooltip dismissal")

        screenshot = output / "autocomplete-check.ppm"
        request(port, "screenshot", path=str(screenshot))
        image = Image.open(screenshot).convert("RGB")
        logical = request(port, "status")["window"]
        sx, sy = image.width / logical["width"], image.height / logical["height"]
        for node in ("editor", "mode-word", "accept-button", "refresh", "ghost"):
            rect = request(port, "getBounds", node=node)["rect"]
            x = round((rect["x"] + rect["width"] / 2) * sx)
            fill = image.getpixel((x, min(image.height - 1, round((rect["y"] + 8) * sy))))
            # Fractional DPI can round the top edge to either neighboring row;
            # scan a narrow band and keep the strongest border/focus contrast.
            best = 1.0
            best_border = None
            top = max(0, int(rect["y"] * sy) - 2)
            bottom = min(image.height - 1, round((rect["y"] + 4) * sy) + 2)
            for probe_y in range(top, bottom + 1):
                for probe_x in (x - 1, x, x + 1):
                    if 0 <= probe_x < image.width:
                        candidate = image.getpixel((probe_x, probe_y))
                        value = contrast(candidate, fill)
                        if value > best:
                            best, best_border = value, candidate
            assert best >= 3, (node, best_border, fill, best)
        image.save(output / "autocomplete-check.png")
        screenshot.unlink()
        for width, height, name in ((960, 640, "autocomplete-min.ppm"), (1920, 1040, "autocomplete-large.ppm")):
            path = output / name
            request(port, "screenshot", path=str(path), width=width, height=height)
            shot = Image.open(path).convert("RGB")
            assert abs((shot.width / shot.height) - (width / height)) < 0.02, (shot.size, width, height)
            assert len(shot.resize((64, 48)).getcolors(64 * 48)) > 8
            shot.save(path.with_suffix(".png"))
            path.unlink()
        (output / "autocomplete-empty.ppm").unlink(missing_ok=True)
        (output / "autocomplete-ready.ppm").unlink(missing_ok=True)
        (output / "autocomplete-tooltip.ppm").unlink(missing_ok=True)
        (output / "autocomplete-word-accepted.ppm").unlink(missing_ok=True)
        close_fixture(ctx)
        ctx = None

        # Error path: unreachable local endpoint through the documented override.
        bad_settings = output / "autocomplete-unreachable-settings.json"
        bad_settings.write_text(json.dumps({
            "baseUrl": "http://127.0.0.1:1/v1",
            "apiKey": "test-key",
            "model": "deepseek/deepseek-v4.1-flash",
        }), encoding="utf-8")
        error_ctx = launch_fixture(exe, output, {"AURORA_AUTOCOMPLETE_SETTINGS": str(bad_settings)}, "error-check")
        error_port = error_ctx["port"]
        assert request(error_port, "status")["renderer"] == "Vulkan"
        request(error_port, "restoreWindow")
        request(error_port, "setText", node="editor", text="Hello world", notify=True)
        until(lambda: json.loads(error_ctx["state_path"].read_text(encoding="utf-8")).get("error")
              if error_ctx["state_path"].exists() else False, 15, .08, "unreachable provider error")
        error_state = json.loads(error_ctx["state_path"].read_text(encoding="utf-8"))
        assert "Can't reach DeepSeek" in error_state["error"], error_state["error"]
        until(lambda: "Can't reach DeepSeek" in tree_text(error_port, "status"), 5, .05, "error status")
        assert ghost_text(error_port) == ""
        assert tree_text(error_port, "suggestion-meta") == "DeepSeek unavailable"
        assert editor_text(error_port) == "Hello world"
        click_node(error_port, "clear")
        until(lambda: editor_text(error_port) == "", 5, .05, "clear after error")
        until(lambda: tree_text(error_port, "status").startswith("Start typing"), 5, .05, "status after error clear")
        close_fixture(error_ctx)
        error_ctx = None
        bad_settings.unlink(missing_ok=True)
    finally:
        if error_ctx is not None:
            close_fixture(error_ctx)
        if ctx is not None:
            close_fixture(ctx)
    print(
        "PASS DeepSeek Autocomplete: Vulkan host, layout audit min/default/large, empty state, "
        "tooltip overlay + pixels, live DeepSeek suggestion, Tab word/sentence/paragraph acceptance, "
        "buttons + menu actions, dismiss/refresh, persistence, scene/app reload + broken-edit recovery, "
        "provider error path, contrast + ghost pixel evidence, clean exit; one host PID"
    )
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except LiveWorkflowViolation as error:
        print(f"verify refused: {error}", file=sys.stderr)
        raise SystemExit(2)
