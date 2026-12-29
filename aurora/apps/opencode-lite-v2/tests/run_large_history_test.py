"""Stress project switching, streaming and saves with 8,000 local messages."""
import json
from pathlib import Path
import statistics
import tempfile
import time

from run_compact_workflows_test import HOST, MODEL, Fixture, host, wait


def chat(number, workspace):
    messages, history = [], []
    for turn in range(100):
        prompt = f"Review project {number}, step {turn}"
        output = f"Read {number}/{turn}/docs/notes.py\n" + "OK 12345 漢字 calculation 98\n" * 48
        answer = "The build and examples pass. " + "Check each path. " * 14
        messages.append(dict(id=f"u{number}x{turn}", role="user", content=prompt, status="done"))
        messages.append(dict(id=f"a{number}x{turn}", role="assistant", content=answer, status="done",
                             totalTokens=21000, activity=[dict(name="read_file", label="Read docs/notes.py",
                                                              result=output, detail="", failed=False,
                                                              elapsedMs=2)]))
        call = dict(id=f"tc{turn}", type="function",
                    function=dict(name="read_file", arguments='{"path":"docs/notes.py"}'))
        history.extend([dict(role="user", content=prompt),
                        dict(role="assistant", content="", toolCallsJson=json.dumps([call])),
                        dict(role="tool", toolCallId=call["id"], content=output),
                        dict(role="assistant", content=answer)])
    meta = dict(id=f"s{number}", name=f"Project notes {number}", workspace=str(workspace),
                railPreview=answer[:72], updatedAt=f"2026-11-20T08:{number:02d}:00")
    return meta, messages, json.dumps(history, ensure_ascii=False)


def seed(path, root):
    # Write Lite's indexed JSON a chat at a time to keep the test process small.
    with path.open("w", encoding="utf-8", newline="\n") as out:
        out.write('{"liteIndex":1,"activeId":"s0","search":"","sessions":[\n')
        for i in range(40):
            meta, messages, history = chat(i, root)
            if i:
                out.write(",")
            out.write(json.dumps(meta, ensure_ascii=False)[:-1])
            out.write('\n,"messages":' + json.dumps(messages, ensure_ascii=False))
            out.write('\n,"providerHistory":' + json.dumps(history, ensure_ascii=False) + '\n}')
        out.write(']}\n')


def measure(fn, *args):
    start = time.perf_counter()
    fn(*args)
    return round((time.perf_counter() - start) * 1000, 2)


def main():
    with tempfile.TemporaryDirectory(prefix="lite-many-chats-") as directory, Fixture() as server:
        root = Path(directory)
        state, work = root / "state", root / "Workspace"
        state.mkdir()
        work.mkdir()
        settings = dict(workspace=str(work), baseUrl=f"http://127.0.0.1:{server.server_port}/v1",
                        keylessLocal=True, model=MODEL, toolsOn=True)
        (state / "settings.json").write_text(json.dumps(settings))
        path = state / "sessions.json"
        seed(path, work)
        size = path.stat().st_size
        with host(HOST, state) as app:
            app.trigger("profile-usage", "profile-menu")
            app.set("Draft while opening usage")
            wait(lambda: "All chats    84,000,000 tokens" in app.get("approval-text"),
                 "recorded usage across 40 chats")
            assert app.get() == "Draft while opening usage" and not server.requests
            app.click("review-close")
            app.set("")
            switches, visited = [], {"s0"}
            for n in (3, 0, 10, 5):
                switches.append(measure(app.trigger, f"session-select:s{n}", "session-list"))
                app.until(f"Project notes {n}", "session-title")
                visited.add(f"s{n}")
            searches = []
            for query, result in [("Review project 9, step 24", "Match 1/1"),
                                  ("missing text", "No matches"), ("step 98", "Match 1/40")]:
                app.set(query, "lite-search")
                searches.append(measure(app.trigger, "session-search", "lite-search"))
                assert app.get("search-results").startswith(result)
                visited.add("s" + app.get("session-title").split()[-1])
            app.trigger("clear-search")
            app.trigger("session-select:s5", "session-list")
            app.press("f", True)
            app.set("check each path.", "find-input")
            app.until("1 / 1400", "find-count")
            assert app.read()["highlight"][0] == "a5x0"
            find = [measure(app.click, "find-previous"), measure(app.press, "enter")]
            assert app.get("find-count") == "1 / 1400"
            assert app.get("session-title") == "Project notes 5" and not server.requests
            app.click("find-close")
            assert "highlight" not in app.read() and not app.get("find-input")
            gate = server.hold()
            try:
                app.send("Review the result")
                wait(lambda: bool(server.requests) and app.get("lite-send") == "Stop",
                     "provider received the latest request")
                assert len(server.requests) == 1
                request = server.last()["messages"]
                assert request[-1]["content"] == "Review the result" and len(request) < 401
                times = []
                for i in range(16):
                    times.append(measure(app.set, f"Draft item {i}"))
                    time.sleep(.025)
                assert app.get() == "Draft item 15"
                queue = measure(app.send, "Review the tests next")
                stop = measure(app.click, "lite-send")
                app.until("Resume (1)", "queue")
            finally:
                gate.set()
            assert path.stat().st_size < size * 1.1, "Saving the chat duplicated history."
            current = app.read()
            assert len(current["sessions"]) == 40 and current["activeId"] == "s5"
            for other in current["sessions"]:
                identity = other["id"]
                _, expected, history = chat(int(identity[1:]), work)
                if identity not in visited:
                    assert other["messages"] == expected, identity
                    assert other["providerHistory"] == history, identity
                else:
                    # Visiting a chat fills default fields not present in the
                    # fixture. All original message text and tool data survive.
                    assert len(other["messages"]) == len(expected) + (2 if identity == "s5" else 0)
                    for message, original in zip(other["messages"], expected):
                        for key, value in original.items():
                            assert message[key] == value, (identity, message["id"], key)
                    actual = json.loads(other["providerHistory"])
                    for entry, original in zip(actual, json.loads(history)):
                        for key, value in original.items():
                            assert entry[key] == value, (identity, key)
                    assert len(actual) >= 400, identity
            assert not server.unexpected
            print(f"PASS 40 chats / 8,000 messages / {size / 1e6:.1f} MB. "
                  f"Chat switches {switches} ms, searches {searches} ms, Find steps {find} ms, "
                  f"median setText {statistics.median(times):.2f} ms, "
                  f"queue {queue} ms, stop {stop} ms.")


if __name__ == "__main__":
    main()
