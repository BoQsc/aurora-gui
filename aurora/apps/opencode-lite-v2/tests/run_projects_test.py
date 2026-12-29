#!/usr/bin/env python3
"""Compare project, chat and editor behaviour in a disposable Windows profile."""
import json
import tempfile
import time
from pathlib import Path

from run_compact_workflows_test import HOST, Fixture, answer, host, wait

NAMES = ["sandbox 1","Aurora Studio","Backend","Design system","Tests","Website","Playground","Command Line Conversations"]
TITLES = ["Refine the greeting","Polish project switching","Add an offline mode","Fix a flaky build","Improve keyboard shortcuts","Review project documentation","Split the startup path","Add a test for copying","Create layout snapshots","Clean up the release","Update the icons","Add retry and continue","Tune message density","Help with readme","Prepare a review","Investigate a long title name here","Investigate text rendering","Support Unicode","More projects","Large sessions"]


def read(path):
    return json.loads(path.read_text(encoding="utf-8"))


def write(path, **entries):
    path.write_text(json.dumps(entries), encoding="utf-8")


def setup(root, server):
    state = root / "AuroraOpenCodeLiteV2"
    pro = root / "Aurora OpenCode"
    (pro / "threads").mkdir(parents=True)
    state.mkdir()
    projects = []
    for i, name in enumerate(NAMES):
        folder = root / "Work" / name
        folder.mkdir(parents=True)
        projects.append(dict(id=f"proj-{i}", path=str(folder), name=name))
    write(pro / "projects.json", active="proj-1", projects=projects, projectsCollapsed=True,
          sessionsRatio=.303)
    write(pro / "settings.json", baseUrl="https://invalid.example", apiKey="never-use-this")
    entries = []
    for i, title in enumerate(TITLES):
        entries.append(dict(id=f"thread-{i}", title=title, project="proj-1",
                            updatedAt=1798325820-60*i, taskContract={"extra": "never-cache-this"}))
    entries += [dict(id="other", title="Other project", project="proj-2", updatedAt=1798316100),
                dict(id="../unrelated", title="Invalid", project="proj-1"),
                dict(id="old", title="Old", project="proj-1", archived=True)]
    entries[0].update(activeLeaf="accepted", draft="My unsent follow-up",
                      taskSteps=[dict(text="Check the result", status="completed")],
                      queue=["never-run"], goal="never-inherit", providerBaseUrl="https://invalid.example")
    write(pro / "threads.index.json", sessions=entries)
    # Only the first chat exists on disk. Building a list must not open other threads.
    write(pro / "threads/thread-0.json",
          messages=[dict(id="base", role="system", content="never-import-this"),
                    dict(id="ask", parentId="base", role="user", content="Refine the greeting", time="00:56"),
                    dict(id="hidden", parentId="ask", role="user", content="not visible", internal=True),
                    dict(id="accepted", parentId="hidden", role="assistant", content="Done.",
                         totalTokens=1104, time="00:57", createdAt=1798325820),
                    dict(id="other", parentId="ask", role="assistant", content="Abandoned answer")])
    write(state / "window.json", width=1200, height=800)
    write(state / "settings.json", baseUrl=f"http://127.0.0.1:{server.server_port}/v1",
          keylessLocal=True, toolsOn=True, commandsOn=True, allowWrites=True, thinkingOn=True,
          model="deepseek/deepseek-v4.1-flash", effort="high", planOn=False)
    return state, pro, projects


def drag(app, x, y, end_x, end_y):
    for kind, a, b in (("move", x, y), ("down", x, y),
                       ("move", end_x, end_y), ("up", end_x, end_y)):
        app.ask("pointer", kind=kind, x=a, y=b)


def exercise(app, state, server, folders):
    def tap(x, y):
        app.ask("uiClick", x=x, y=y)

    def projects():
        return read(state / "projects.json")

    wait(lambda: (state / "pro-titles.json").exists(), "Pro title index")
    titles = state / "pro-titles.json"
    assert len(read(titles)["titles"]) == len(TITLES) + 1
    assert b"never-cache" not in titles.read_bytes()
    assert b"My unsent" not in titles.read_bytes() and b"Check the result" not in titles.read_bytes()
    assert len(app.read()["sessions"]) == 1
    assert app.get("workspace-menu") == NAMES[1]
    assert app.bounds("projects-panel")["width"] == 48
    wait(lambda: abs(app.bounds("chat-panel")["x"] - 400) <= 1, "saved sidebar ratio")
    assert not read(state / "settings.json")["allowWrites"]
    app.shot("projects")
    tap(22, 64)
    wait(lambda: app.bounds("projects-panel")["width"] == 150, "expanded project labels")
    app.shot("projects-expanded")
    tap(25, 187)
    assert app.get("workspace-menu") == NAMES[2]
    app.set("Keep this draft")
    app.press("2", ctrl=True)
    assert app.get("workspace-menu") == NAMES[1] and not app.get()
    app.press("3", ctrl=True)
    assert app.get() == "Keep this draft"
    app.press("2", ctrl=True)
    app.set("refine the greeting", "lite-search")
    wait(lambda: "1 match" in app.get("search-results"), "linked title search")
    time.sleep(.2)
    area = app.bounds("session-list")
    tap(area["x"] + 40, area["y"] + 43)
    wait(lambda: app.chat().get("proSource") == "thread-0", "local Pro chat copy")
    assert [m["content"] for m in app.chat()["messages"]] == ["Refine the greeting", "Done."]
    assert app.get() == "My unsent follow-up"
    assert app.get("plan-summary") == "1/1 steps" and app.chat()["plan"][0]["step"] == "Check the result"
    assert not app.chat().get("queue") and not app.chat().get("goal")
    assert len(app.chat()["messages"][-1]["timestamp"]) > 10
    app.set("")
    assert app.chat()["name"] == TITLES[0]
    assert len(app.read()["sessions"]) == 3 and not server.requests
    app.trigger("clear-search")
    app.shot("linked")
    server.reply(answer("I can continue that work."))
    app.send("Continue from the local copy.")
    app.complete()
    request = str(server.last())
    assert "Refine the greeting" in request and "Done." in request
    assert "never-import" not in request and "never-use" not in request and "not visible" not in request
    assert "never-run" not in request and "never-inherit" not in request and "My unsent" not in request
    assert "Abandoned answer" not in request
    app.trigger("toggle-reminders")
    app.set("Keep explanations to one paragraph.", "reminder-input")
    app.click("reminder-save")
    app.until("Reminder saved for this chat")
    assert app.chat()["reminder"].startswith("Keep explanations")
    server.reply(answer("Saved."))
    app.send("Apply this instruction")
    app.complete()
    assert "Keep explanations to one paragraph." in str(server.last()["messages"][0])
    assert "Keep explanations" not in str(app.chat()["messages"])
    app.trigger("toggle-reminders")
    app.click("reminder-clear")
    app.until("Reminder cleared")
    assert not app.chat().get("reminder")
    app.trigger("project-linked")
    assert not projects()["showPro"]
    app.set("offline mode", "lite-search")
    wait(lambda: "No matches" in app.get("search-results"), "hidden Pro chats")
    app.trigger("project-linked")
    wait(lambda: "1 match" in app.get("search-results"), "visible Pro chats")
    app.trigger("clear-search")
    app.trigger("project-archive")
    assert app.read()["archiveView"]
    app.click("new-session")
    assert not app.read().get("archiveView")
    tap(24, 64)
    wait(lambda: app.bounds("projects-panel")["width"] == 48, "collapsed project labels")
    drag(app, 24, 107, 24, 203)
    assert [p["name"] for p in projects()["projects"][:3]] == [NAMES[1], NAMES[2], NAMES[0]]
    split = app.bounds("rail-divider")
    drag(app, split["x"] + 1, 250, 286, 250)
    wait(lambda: abs(app.bounds("sidebar")["width"] - 238) <= 1, "resized sidebar")
    assert .20 < projects()["sessionsRatio"] < .21
    tap(24, 756)
    assert app.get("workspace-menu") == "sandbox 2"
    new = projects()["active"]
    sandbox = Path(app.chat()["workspace"])
    assert sandbox.is_dir() and sandbox.parent.parent == state
    app.trigger(f"project-rename:{new}")
    app.set("Utilities", "project-name")
    app.click("project-save")
    assert app.get("workspace-menu") == "Utilities"
    tap(24, 715)
    assert app.get("workspace-menu") == NAMES[-1]
    assert projects()["projects"][-1]["name"] == NAMES[-1]
    app.press("8", ctrl=True)
    assert app.get("workspace-menu") == "Utilities"
    app.trigger(f"project-remove:{new}")
    app.click("project-save")
    assert sandbox.exists() and len(projects()["projects"]) == len(folders)
    app.press("2", ctrl=True)
    assert app.get() == "Keep this draft"
    tap(24, 64)
    assert not projects()["projectsCollapsed"]


def exercise_chat_drags(root):
    """Move, pin and attach local chats using the real pointer hit targets."""
    state = root / "state"
    state.mkdir()
    folders = [root / title for title in NAMES[:3]]
    for folder in folders:
        folder.mkdir()
    projects = [dict(id=f"proj-{i}", name=folder.name, path=str(folder))
                for i, folder in enumerate(folders)]
    write(state / "projects.json", active="proj-1", projects=projects,
          projectsCollapsed=True, sessionsRatio=.303)
    write(state / "settings.json", workspace=str(folders[1]), toolsOn=True,
          commandsOn=True, allowWrites=True, planOn=False)
    write(state / "window.json", width=1200, height=800)
    sessions = [
        dict(id=f"chat-{i}", name=title, updatedAt=f"2026-Dec-27 00:{57-i:02d}:00",
             workspace=str(folders[1]),
             messages=[dict(id=f"m-{i}", role="assistant", content=f"Answer number {i}",
                            reasoning="private thinking", timestamp="2026-Dec-27 00:57:00")])
        for i, title in enumerate(TITLES)]
    write(state / "sessions.json", activeId="chat-0", projectOnly=True, sessions=sessions)
    with host(HOST, state) as app:
        wait(lambda: abs(app.bounds("chat-panel")["x"] - 400) <= 1, "project layout")
        time.sleep(.2)
        area = app.bounds("session-list")
        x, y = area["x"] + 50, area["y"] + 44
        app.set("Unsent text")
        drag(app, x, y + 32, 610, 510)
        reference, = app.chat()["attachments"]
        assert reference["name"] == "Chat reference.md" and app.get() == "Unsent text"
        blob = (state / "attachments" / (reference["id"] + ".blob")).read_bytes()
        assert b"Answer number 1" in blob and b"private thinking" not in blob
        drag(app, x, y, 23, 186)
        assert app.chat()["id"] == "chat-0" and app.get("workspace-menu") == NAMES[2]
        assert app.chat()["workspace"] == str(folders[2]) and app.get() == "Unsent text"
        settings = read(state / "settings.json")
        assert not settings["allowWrites"] and not settings["commandsOn"]
        app.press("2", ctrl=True)
        wait(lambda: app.chat()["id"] == "chat-1", "previous project's most recent chat")
        time.sleep(.2)
        drag(app, x, y + 32, x, area["y"] + 4)
        assert [s["id"] for s in app.read()["sessions"] if s.get("pinned")] == ["chat-2"]
        moved = root / "New place"
        moved.mkdir()
        app.trigger("project-folder:proj-1")
        assert app.ask("fileDialogState")["open"]
        app.ask("fileDialogSetText", field="path", text=str(moved))
        app.ask("fileDialogSubmit")
        app.ask("fileDialogAccept")
        assert app.chat()["workspace"] == str(moved)
        assert all(s["workspace"] == str(folders[2] if s["id"] == "chat-0" else moved)
                   for s in app.read()["sessions"])
        assert folders[1].exists()
    # Check the transition from compact to full-width caption actions. A
    # layout audit alone misses buttons that deliberately allow ellipses.
    for width in (980, 1090, 1106, 1200):
        write(state / "window.json", width=width, height=680)
        with host(HOST, state) as app:
            bar = app.bounds("chat-toolbar")
            status = app.bounds("connection-details")
            assert status["width"] >= 55
            assert status["x"] + status["width"] <= bar["x"] + bar["width"], (width, status, bar)
            if width == 980:
                split = app.bounds("rail-divider")
                drag(app, split["x"] + 1, 260, width - 10, 260)
                wait(lambda: app.bounds("chat-panel")["width"] == 548, "minimum editor width")
            assert app.bounds("chat-panel")["width"] >= 548
            app.audit("caption", workspace=True)


def main():
    with tempfile.TemporaryDirectory(prefix="lite-projects-") as directory, Fixture() as server:
        root = Path(directory)
        state, pro, projects = setup(root, server)
        def original():
            return {p: p.read_bytes() for p in pro.rglob("*") if p.is_file()}
        before = original()
        with host(HOST, state, simulated_home=root) as app:
            exercise(app, state, server, projects)
        with host(HOST, state, simulated_home=root) as app:
            wait(lambda: app.bounds("projects-panel")["width"] == 150, "saved width")
            assert app.get() == "Keep this draft" and app.get("workspace-menu") == NAMES[2]
            assert .20 < read(state / "projects.json")["sessionsRatio"] < .21
            assert len([c for c in app.read()["sessions"] if c.get("proSource")]) == 1
        assert before == original()
        assert not server.unexpected
    with tempfile.TemporaryDirectory(prefix="lite-project-drags-") as directory:
        exercise_chat_drags(Path(directory))
    print("Project rail, resize, reorder, folder isolation, chat drags, search, linked copy, "
          "restart and pristine Pro state passed")


if __name__ == "__main__":
    main()
