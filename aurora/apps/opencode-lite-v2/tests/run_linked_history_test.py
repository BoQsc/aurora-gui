"""Import a large, branched Pro conversation in a disposable Windows profile."""
import argparse
import json
from pathlib import Path
import tempfile
import time

from run_projects_test import HOST, Fixture, answer, host, read, setup, wait, write


def seed(pro, turns):
    thread = pro / "threads/thread-0.json"
    index = read(pro / "threads.index.json")
    index["sessions"][0].update(activeLeaf=str(turns * 6 - 1), draft="")
    write(pro / "threads.index.json", **index)
    with thread.open("w", encoding="utf-8") as out:
        out.write('{"messages":[')
        for i in range(turns * 6):
            row = dict(id=str(i), parentId=str(i - 1) if i else "", createdAt=1798325820 + i)
            step = i // 6
            if i % 6 == 0:
                row.update(role="user", content=f"Check step {step}")
            elif i % 6 in (1, 3):
                row.update(role="assistant", toolCalls=[dict(id=str(i))], content="",
                           reasoning="hidden data " * 480, taskStateJson="hidden state " * 48)
            elif i % 6 in (2, 4):
                row.update(role="tool", toolName="read", content="output " * 302, toolArgs="x" * 1000)
            else:
                row.update(role="assistant", content=f"Passed check {step}. " + "Result. " * 35,
                           totalTokens=100, reasoning="sensitive " * 310)
            if i:
                out.write(",")
            out.write(json.dumps(row, separators=(",", ":")))
        out.write(',{"id":"other","parentId":"0","role":"assistant","content":"unused branch"}]}')
    return thread


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--large", action="store_true", help="Exercise a 30,001-record source.")
    turns = 5000 if parser.parse_args().large else 1500
    with tempfile.TemporaryDirectory(prefix="lite-linked-history-") as directory, Fixture() as server:
        root = Path(directory)
        state, pro, _ = setup(root, server)
        thread = seed(pro, turns)
        size = thread.stat().st_size
        assert 32 * 1024**2 < size <= 128 * 1024**2, size
        original = thread.stat().st_mtime_ns
        with host(HOST, state, simulated_home=root) as app:
            wait(lambda: (state / "pro-titles.json").is_file(), "title cache")
            # Searching the rail confirms that the background handoff finished.
            app.set("Refine the greeting", "lite-search")
            wait(lambda: "1 match" in app.get("search-results"), "indexed title")
            app.trigger("clear-search")
            started = time.monotonic()
            app.trigger("session-select:pro/thread-0", "session-list")
            app.until("Local copy · Pro original unchanged", timeout=30)
            duration = time.monotonic() - started
            assert not server.requests
            path = state / "sessions.json"
            dest = path.stat().st_size
            assert dest < size / 8, (dest, size)
            saved = path.read_bytes()
            assert not any(word in saved for word in
                           (b"unused branch", b"hidden data", b"sensitive", b"hidden state"))
            messages = app.chat()["messages"]
            assert len(messages) == 2 * turns and messages[0]["content"] == "Check step 0"
            assert messages[-1]["content"].startswith(f"Passed check {turns - 1}.")
            assert len(messages[1]["activity"]) == 2 and not messages[1]["activity"][0]["result"]
            assert messages[-1]["activity"][0]["result"].startswith("output ")
            app.press("f", True)
            app.set(f"Passed check {turns - 1}.", "find-input")
            app.until("1 / 1", "find-count")
            assert app.read()["highlight"][0] == messages[-1]["id"]
            app.press("escape")
            server.reply(answer("Continuing the latest check."))
            app.send("Continue from the last check")
            app.complete()
            sent = json.dumps(server.last()["messages"])
            assert f"Passed check {turns - 1}." in sent and "unused branch" not in sent
            assert "output output" not in sent and "sensitive" not in sent
            print(f"PASS {turns * 6 + 1:,} Pro records ({size / 1e6:.1f} MB) to "
                  f"{turns * 2:,} visible messages ({dest / 1e6:.1f} MB), {duration:.2f} s")
        assert thread.stat().st_mtime_ns == original


if __name__ == "__main__":
    main()
