"""Exercise real UI DLLs against a deterministic, instrumented canvas."""
from __future__ import annotations

import argparse
import ctypes as c
import json
import os
from pathlib import Path
import statistics
import tempfile
import time

APP = Path(__file__).resolve().parents[1]
I, P, S = c.c_int, c.c_void_p, c.c_char_p
FILL = c.CFUNCTYPE(None, P, I, I, I, I, I)
ROUND = c.CFUNCTYPE(None, P, I, I, I, I, I, I, I, I)
TEXT = c.CFUNCTYPE(None, P, I, I, I, I, S, I, I, I, I, I)
MEASURE = c.CFUNCTYPE(None, P, S, I, I, I, I, c.POINTER(I), c.POINTER(I))
COPY = c.CFUNCTYPE(I, P, S)
DISPATCH = c.CFUNCTYPE(None, P, S)


class Host(c.Structure):
    _fields_ = [("context", P), ("log", P), ("copy", COPY), ("color", P),
                ("dispatch", DISPATCH), ("popupOpen", P), ("popupClose", P),
                ("openPath", P), ("chooseFolder", P), ("setCursor", P)]


class Canvas(c.Structure):
    _fields_ = [("context", P), ("fill", FILL), ("rounded", ROUND),
                ("text", TEXT), ("measure", MEASURE)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--module", type=Path, default=APP / "build/conversation.dll")
    parser.add_argument("--sessions", type=Path, default=APP / "build/sessions.dll")
    parser.add_argument("--commands", type=Path, default=APP / "build/commands.dll")
    parser.add_argument("--baseline", action="store_true", help="print counts only")
    args = parser.parse_args()
    count = 0
    drawn = []
    bounds = {}
    drawn_fonts = {}
    measured_fonts = {}
    fills = []
    copied = []
    actions = []
    api = Host(None, None, COPY(lambda _, s: copied.append(s.decode()) or 1), None,
               DISPATCH(lambda _, s: actions.append(s.decode())))

    def measure(ctx, text, size, maximum, wrap, role, width, height):
        nonlocal count
        count += 1
        measured_fonts[text.decode()] = role
        width[0], height[0] = len(text) * 7, size + 4

    def text(ctx, x, y, w, h, value, color, size, alignment, wrap, role):
        drawn.append(value.decode())
        drawn_fonts[drawn[-1]] = role
        bounds[drawn[-1]] = (x + 2, y + h // 2)

    canvas = Canvas(None, FILL(lambda _, x, y, w, h, color: fills.append((x, y, w, h, color & 0xffffffff))),
                    ROUND(lambda *_: None),
                    TEXT(text), MEASURE(measure))

    def paint(module, width=800):
        nonlocal count
        count = 0
        drawn.clear()
        fills.clear()
        bounds.clear()
        module.aurora_ui_module_paint(c.byref(canvas), width, 480)
        return count

    def settle(module):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if module.aurora_ui_module_tick(.01):
                return
            time.sleep(.005)
        raise TimeoutError("module did not accept the new snapshot")

    def load(path, needs_snapshot=True):
        module = c.CDLL(str(path.resolve()))
        module.aurora_ui_module_state.restype = S
        module.aurora_ui_module_tick.argtypes = [c.c_double]
        module.aurora_ui_module_restore.argtypes = [S]
        module.aurora_ui_module_paint.argtypes = [c.POINTER(Canvas), I, I]
        module.aurora_ui_module_input.argtypes = [I] * 9
        assert module.aurora_ui_module_init(c.byref(api)) == 0
        if not args.baseline and needs_snapshot:
            settle(module)
        return module

    with tempfile.TemporaryDirectory() as temp:
        os.environ["AURORA_LITE_STATE_DIR"] = temp
        path = Path(temp) / "sessions.json"
        (Path(temp) / "projects.json").write_text(json.dumps(dict(active="p0", projects=[
            dict(id=f"p{n}", name=f"Project {n}", path=str(Path(temp) / str(n))) for n in range(25)])))
        messages = [dict(id=str(n), content=f"row{n} **bold** and some text",
                         reasoning="additional details", role="assistant") for n in range(500)]
        data = dict(activeId="a", sessions=[
            dict(id="a", name="First", messages=messages),
            dict(id="b", name="Second", messages=[dict(id="other", content="switched")])])

        def publish(*modules):
            path.write_text(json.dumps(data), encoding="utf-8")
            time.sleep(.065)
            for module in modules:
                settle(module)

        publish()
        chat = load(args.module)
        cold = paint(chat)
        assert "row499" in drawn and "row0" not in drawn, drawn
        durations = []
        for _ in range(7):
            start = time.perf_counter()
            warm = paint(chat)
            durations.append((time.perf_counter() - start) * 1000)
        print(f"500 messages, text measurements cold={cold} warm={warm}, "
              f"median warm paint={statistics.median(durations):.3f} ms (mock canvas)")
        if args.baseline:
            return
        # Cold shaping stays within one viewport of neighbors, regardless
        # of the total length. Subsequent paints reuse all measurements.
        assert 0 < cold <= 30 and warm == 0
        data["highlight"] = ["8", 5, 9]  # "bold" in row8
        publish(chat)
        paint(chat)
        assert "row8" in drawn and "row499" not in drawn
        assert any(w == 28 and ink == 0xff685021 for _, _, w, _, ink in fills)
        del data["highlight"]
        publish(chat)
        paint(chat)
        assert not any(ink == 0xff685021 for *_, ink in fills)
        assert chat.aurora_ui_module_input(5, 0, 0, 0, 0, 800, 480, 8, 0)
        paint(chat)
        assert "row499" in drawn
        assert paint(chat, 640) > cold // 2
        assert paint(chat, 640) == warm
        messages[-1]["content"] = "streamed"
        publish(chat)
        assert paint(chat, 640) <= 1 and "streamed" in drawn
        chat.aurora_ui_module_input(5, 0, 0, 0, 0, 640, 480, 9, 0)
        assert paint(chat, 640) <= 23 and "row0" in drawn and "streamed" not in drawn
        assert paint(chat, 640) == 0
        chat.aurora_ui_module_input(2, *bounds["Thinking"], 1, 0, 640, 480, 0, 0)
        paint(chat, 640)
        assert "Hide thinking" in drawn
        old = chat.aurora_ui_module_state()
        rail = load(args.sessions)
        paint(rail)
        assert "First" in drawn and "Second" in drawn
        data.update(activeId="b", search="switched")
        publish(chat, rail)
        chat.aurora_ui_module_restore(S(old))
        paint(chat)
        assert "switched" in drawn and "row0" not in drawn
        assert json.loads(chat.aurora_ui_module_state())["active"] == "b"
        paint(rail)
        assert "Second" in drawn and "First" not in drawn
        # A right-click release must leave the session menu open.
        assert rail.aurora_ui_module_input(2, 45, 50, 3, 0, 800, 480, 0, 0)
        rail.aurora_ui_module_input(3, 45, 50, 3, 0, 800, 480, 0, 0)
        paint(rail)
        assert "Pin session" in drawn
        rail.aurora_ui_module_input(5, 0, 0, 0, 0, 800, 480, 4, 0)
        # The filter leaves only B in the rail. Mutations must still load
        # and preserve the complete store, including the hidden transcript.
        def click(x, y, button=1):
            assert rail.aurora_ui_module_input(2, x, y, button, 0, 800, 480, 0, 0)
            paint(rail)

        def choose(index, title):
            paint(rail)
            click(45, 50, 3)
            assert title in drawn, drawn
            click(65, 65 + 26 * index)

        def saved():
            return {s["id"]: s for s in json.loads(path.read_text(encoding="utf-8"))["sessions"]}

        def rail_key(key):
            assert rail.aurora_ui_module_input(5, 0, 0, 0, 0, 800, 480, key, 0)
            paint(rail)

        rail_key(53)
        assert "Rename session" in drawn
        rail_key(4)
        rail_key(15)
        assert "Delete this session?" in drawn and "b" in saved()
        rail_key(4)
        click(45, 50, 3)
        click(*bounds["Copy chat ID"])
        assert copied.pop() == "b"
        click(45, 50, 3)
        click(*bounds["Move to project  ›"])
        assert "Project 0" in drawn and "Project 24" not in drawn
        rail_key(8)  # End and Enter choose the last visible destination.
        assert "Project 24" in drawn and "Project 0" not in drawn
        rail_key(3)
        assert actions.pop() == "session-move:p24:b"
        choose(0, "Pin session")
        assert saved()["b"]["pinned"]
        choose(1, "Archive session")
        assert saved()["b"]["archived"]
        choose(3, "Rename session")
        for key, modifiers in ((26, 2), (51, 0)):
            assert rail.aurora_ui_module_input(5, 0, 0, 0, 0, 800, 480, key, modifiers)
        click(265, 275)
        assert saved()["b"]["name"] == "z"
        choose(4, "Delete session")
        click(265, 275)
        assert "Undo" in drawn and "b" not in saved()
        newer = json.loads(path.read_text(encoding="utf-8"))
        newer["sessions"][0]["draft"] = "Intervening edit"
        path.write_text(json.dumps(newer), encoding="utf-8")
        click(265, 275)
        assert saved()["a"]["draft"] == "Intervening edit"
        assert saved()["b"]["messages"][0]["content"] == "switched"
        choose(2, "Duplicate session")
        assert len(saved()) == 3 and len(saved()["a"]["messages"]) == 500
        assert any(s["name"] == "z copy" for s in saved().values())
        publish(rail)
        path.write_text("{", encoding="utf-8")
        time.sleep(.065)
        for module in (chat, rail):
            assert module.aurora_ui_module_tick(c.c_double(.065)) == 0
        # Let both asynchronous attempts fail before checking the last good view.
        for _ in range(10):
            time.sleep(.005)
            for module in (chat, rail):
                assert module.aurora_ui_module_tick(.005) == 0
        paint(chat)
        assert "switched" in drawn
        data.update(activeId="a", search="")
        path.write_text(json.dumps(data), encoding="utf-8")
        time.sleep(.07)
        assert chat.aurora_ui_module_tick(.01) == 0
        # Supersede A before the UI thread takes the worker result.
        data.update(activeId="b")
        data["sessions"][1]["messages"][0]["content"] = "newest 🌏"
        publish(chat)
        paint(chat)
        assert "newest" in drawn and "streamed" not in drawn, drawn
        data.update(activeId="a", search="")
        publish(chat, rail)
        paint(chat)
        assert "streamed" in drawn
        lines = "x" * 12_000 + "🌏"
        messages[-1]["content"] = "```d\n" + lines + "\n```"
        publish(chat)
        paint(chat)
        assert lines in drawn
        assert paint(chat) == 0, "long line was remeasured"
        # Inspect actual hit targets and dispatch via the UI module's ABI.
        assert actions and all(action == "session-changed" for action in actions), actions
        actions.clear()
        data["activeId"] = "work"
        data["sessions"].append(dict(id="work", messages=[
            dict(id="u", role="user", content="Inspect",
                 attachments=[dict(id="f", name="example.png")]),
            dict(id="m", role="assistant", content="**Verified**",
                 totalTokens=321, elapsedMs=1135, status="done",
                 activity=[dict(name="verify", label="Verify tests", detail="run-tests",
                                result="Exit code: 0", elapsedMs=30)])],
            queue=[dict(id=f"q{i}", text=f"Follow-up {i}") for i in range(4)]))
        publish(chat)
        paint(chat)

        def locate(wanted):
            return next(point for text, point in bounds.items() if wanted in text)

        def pointer(kind, point, button=1, wheel=0):
            assert chat.aurora_ui_module_input(kind, *point, button, wheel, 800, 480, 0, 0)
            paint(chat)

        assert locate("example.png") and locate("321 tokens") and locate("1.1 s")
        assert drawn_fonts["Verified"] == measured_fonts["Verified"] == 2
        def copy_selection():
            assert chat.aurora_ui_module_input(5, 0, 0, 0, 0, 800, 480, 28, 2)
            return copied.pop()

        # A mocked clipboard keeps desktop clipboard data out of this test.
        x, y = bounds["Verified"]
        pointer(2, (x + 7, y))
        pointer(1, (x + 35, y))
        pointer(3, (x + 35, y))
        assert copy_selection() == "erif"
        pointer(2, (x, y), 3)
        pointer(2, locate("Copy selection"))
        assert copied.pop() == "erif"
        pointer(2, (x, y), 3)
        pointer(2, locate("Copy message ID"))
        assert copied.pop() == "m"
        pointer(2, (x, y), 3)
        pointer(2, locate("Select all"))
        assert copy_selection() == "Inspect\n\nVerified"
        pointer(2, (x + 56, y))
        pointer(1, bounds["Inspect"])
        pointer(3, bounds["Inspect"])
        assert copy_selection() == "Inspect\n\nVerified"
        assert chat.aurora_ui_module_input(5, 0, 0, 0, 0, 800, 480, 26, 2)
        assert copy_selection() == "Inspect\n\nVerified"
        assert chat.aurora_ui_module_input(5, 0, 0, 0, 0, 800, 480, 4, 0)
        pointer(2, bounds["Regenerate"])
        assert actions.pop() == "regenerate:m"
        assert "Exit code: 0" not in drawn and "Follow-up 3" not in drawn
        pointer(2, locate("1 check passed"))
        pointer(2, locate("Verify tests"))
        assert "run-tests" in drawn and "Exit code: 0" in drawn
        pointer(2, bounds["Copy"])
        assert copied.pop() == "run-tests\nExit code: 0"
        pointer(2, locate("321 tokens"), 3)
        assert "Regenerate in new chat" in drawn and "Branch from here" in drawn
        pointer(2, locate("Copy tool results"))
        assert copied == ["Verify tests\nrun-tests\nExit code: 0"], copied
        pointer(2, locate("example.png"), 3)
        pointer(2, locate("Edit in new chat"))
        assert actions.pop() == "edit-prompt:u"
        pointer(2, locate("Follow-up 0"))
        pointer(1, locate("Follow-up 2"))
        pointer(3, locate("Follow-up 2"))
        assert actions.pop() == "queue-move:q0:q2"
        pointer(4, locate("Follow-up 2"), 0, -1)
        assert "Follow-up 3" in drawn and "Follow-up 0" not in drawn
        pointer(2, bounds["Edit"])
        pointer(2, bounds["Remove"])
        assert actions == ["queue-edit:q3", "queue-remove:q3"], actions
        # An update to the last row must leave a selection in an earlier
        # message alone. Our mock measures seven pixels per UTF-8 byte.
        first, last = data["sessions"][-1]["messages"]
        first["content"] = "One e\u0301🌏Z"
        publish(chat)
        paint(chat)
        x, y = bounds["e\u0301🌏Z"]
        pointer(2, (x, y))
        pointer(1, (x + 25, y))
        pointer(3, (x + 25, y))
        assert copy_selection() == "e\u0301"
        last["content"] += " continued"
        publish(chat)
        paint(chat)
        assert copy_selection() == "e\u0301"
        pointer(2, (x + 20, y))
        pointer(3, (x + 48, y))
        assert copy_selection() == "🌏"
        # Stale offsets from a concurrently updated message cannot feed
        # malformed UTF-8 into a text measurement.
        data["highlight"] = ["u", 6, 9]
        publish(chat)
        paint(chat)
        assert "e\u0301🌏Z" in drawn
        chat.aurora_ui_module_shutdown()
        rail.aurora_ui_module_shutdown()
        palette = load(args.commands, needs_snapshot=False)
        palette.aurora_ui_module_restore(b'{"mode":1}')
        def key(code, modifiers=0):
            assert palette.aurora_ui_module_input(5, 0, 0, 0, 0, 800, 480, code, modifiers)
        key(8)  # End must scroll beyond the first page.
        paint(palette)
        assert "About Aurora OpenCode Lite" in drawn and "New chat" not in drawn
        palette.aurora_ui_module_restore(json.dumps({"mode": 1, "query": "tool🌏"}).encode())
        key(1)  # Remove a complete Unicode scalar.
        paint(palette)
        assert "Toggle Tools" in drawn and "About Aurora OpenCode Lite" not in drawn
        key(26, 2)  # Ctrl+A and replace
        key(51)
        assert json.loads(palette.aurora_ui_module_state())["query"] == "z"
        palette.aurora_ui_module_popup_reset()
        assert json.loads(palette.aurora_ui_module_state())["query"] == ""
        palette.aurora_ui_module_shutdown()
        print("PASS layout, streaming, rapid switches, recovery, tool details, branches, "
              "find, Unicode selection, queue drag/edit/remove, menus and keyboard editing")


if __name__ == "__main__":
    main()
