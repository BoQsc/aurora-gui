module exit_checkpoint_contracts;

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core : opencodeTheme, setOpencodeStateDirectoryForTesting;
import core.sync.semaphore : Semaphore;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.conv : text;
import std.datetime : Clock;
import std.file : mkdirRecurse, write, readText, rmdir;
import std.json : parseJSON;
import std.path : absolutePath, buildPath;
import std.string : indexOf;
import std.stdio : writeln;

private void verifySelectiveExitSnapshot()
{
    const state = absolutePath(text("exit-checkpoint-selective-", Clock.currTime.stdTime));
    const threads = buildPath(state, "threads");
    mkdirRecurse(threads);
    write(buildPath(state, "settings.json"),
        `{"baseUrl":"http://127.0.0.1:9/v1","apiKey":"fixture","model":"fixture",` ~
        `"toolsEnabled":false,"quickTitle":false,"emergencyReport":false,` ~
        `"composerSuggestion":false,"experimentalFollowUpSuggestions":false}`);
    const indexPath = buildPath(state, "threads.index.json");
    write(indexPath, `{"version":2,"current":0,"currentId":"unchanged","sessions":[
        {"id":"unchanged","title":"Unchanged","model":"fixture","activeLeaf":"u2","turnStatus":"completed","thinkingMode":"high"},
        {"id":"edited","title":"Edited","model":"fixture","activeLeaf":"e2","turnStatus":"completed","thinkingMode":"high"}
    ]}`);
    // Preserve distinctive whitespace so even a rewrite with identical messages is detected.
    const unchangedPath = buildPath(threads, "unchanged.json");
    const original = `{"messages":[
        {"id":"u1","role":"user","content":"Keep this"},
        {"id":"u2","parentId":"u1","role":"assistant","content":"Unchanged reply"}
    ]}`;
    write(unchangedPath, original);
    const editedPath = buildPath(threads, "edited.json");
    write(editedPath, `{"messages":[
        {"id":"e1","role":"user","content":"Original prompt"},
        {"id":"e2","parentId":"e1","role":"assistant","content":"Original reply"}
    ]}`);

    setOpencodeStateDirectoryForTesting(state);
    WindowOptions options; options.width = 900; options.height = 600;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window); window.setRoot(root);
    scope (exit) root.shutdownClient();
    void waitUntil(bool delegate() ready, string failure)
    {
        const deadline = MonoTime.currTime + 15.seconds;
        while (!ready() && MonoTime.currTime < deadline)
        { window.onNativeTick(0.01); Thread.sleep(2.msecs); }
        assert(ready(), failure);
    }
    waitUntil(() => !root.startupPendingForTesting(), "startup did not finish");
    assert(root.sessionMessageCountForTesting(0) == 2, "unchanged chat was not loaded");
    root.selectSessionForTesting(1);
    waitUntil(() => !root.historyPendingForTesting(), "edited chat did not finish loading");
    assert(root.sessionMessageCountForTesting(1) == 2, "edited chat was not loaded");

    // Make both edits immediately before exit, without an intervening autosave.
    root.addConversationForTesting(["user"], ["Follow-up"]);
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["New prompt"]);
    const newId = root.sessionIdForTesting(2);
    assert(newId.length);
    assert(root.beginExitCheckpointForTesting());
    waitUntil(() => !root.exitCheckpointPendingForTesting(), "exit checkpoint did not finish");
    assert(root.exitCheckpointCommittedForTesting(), "exit checkpoint did not commit");

    const savedIndex = parseJSON(readText(indexPath));
    assert(savedIndex["currentId"].str == newId && savedIndex["sessions"].array.length == 3,
        "exit checkpoint lost the current chat or a saved session");
    assert(readText(unchangedPath) == original, "exit rewrote an unchanged loaded chat");
    const edited = parseJSON(readText(editedPath))["messages"].array;
    assert(edited.length == 3 && edited[0]["content"].str == "Original prompt" &&
        edited[1]["content"].str == "Original reply" && edited[2]["content"].str == "Follow-up" &&
        edited[2]["parentId"].str == "e2", "exit lost saved history or its new reply");
    const created = parseJSON(readText(buildPath(threads, newId ~ ".json")))["messages"].array;
    assert(created.length == 1 && created[0]["content"].str == "New prompt",
        "exit dropped the new chat");
    writeln("PASS exit saves edited and new chats without rewriting unchanged loaded chats");
}

int main()
{
    verifySelectiveExitSnapshot();
    const state = absolutePath("exit-checkpoint-state");
    mkdirRecurse(state);
    write(buildPath(state, "settings.json"),
        `{"baseUrl":"http://127.0.0.1:9","apiKey":"fixture","model":"fixture","toolsEnabled":false,"quickTitle":false}`);
    setOpencodeStateDirectoryForTesting(state);
    WindowOptions options; options.width = 900; options.height = 600;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window); window.setRoot(root);
    scope(exit) root.shutdownClient();
    auto driver = new UiTestDriver(window);
    const ready = MonoTime.currTime + 5.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < ready)
    { window.onNativeTick(0.01); Thread.sleep(2.msecs); }
    assert(!root.startupPendingForTesting());
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"], ["Preserve this", "Accepted answer"]);
    root.setInputForTesting("Unsent draft survives restart");
    root.persistForTesting();

    void waitCheckpoint()
    {
        const deadline = MonoTime.currTime + 5.seconds;
        while (root.exitCheckpointPendingForTesting() && MonoTime.currTime < deadline)
        { window.onNativeTick(0.01); Thread.sleep(2.msecs); }
        assert(!root.exitCheckpointPendingForTesting());
    }

    foreach (snapshotOwner; [false, true])
    {
        auto entered = new Semaphore(), release = new Semaphore();
        auto stall = { entered.notify(); release.wait(); };
        assert(snapshotOwner ? root.queueSnapshotWorkForTesting(stall) : root.queueRepositoryWorkForTesting(stall));
        entered.wait();
        auto rescue = new Thread({ Thread.sleep(1500.msecs); release.notify(); });
        rescue.start();
        scope(exit) rescue.join();
        bool launched;
        const started = MonoTime.currTime;
        assert(root.beginExitCheckpointForTesting({
            assert(readText(buildPath(state, "threads.index.json")).indexOf("Unsent draft survives restart") >= 0);
            launched = true;
            throw new Exception("Fixture helper unavailable");
        }));
        foreach (i; 0 .. 100)
        {
            window.onNativeTick(0.001);
            if (i % 10 == 0) assert(driver.paint());
        }
        const elapsed = (MonoTime.currTime - started).total!"msecs";
        assert(elapsed < 1000 && root.exitCheckpointPendingForTesting() && !launched,
            "Exit waited on storage or launched its effect before saving");
        release.notify();
        waitCheckpoint();
        assert(launched && root.exitCheckpointFailedForTesting() && root.enabled());
        assert(root.lastAssistantContentForTesting() == "Accepted answer");
        writeln("PASS responsive exit behind ", snapshotOwner ? "snapshot" : "journal", " owner; elapsed_ms=", elapsed);
    }

    // A physical snapshot failure must never launch the replacement helper.
    const badTemporary = buildPath(state, "threads.index.json.tmp");
    mkdirRecurse(badTemporary);
    bool launched;
    assert(root.beginExitCheckpointForTesting({ launched = true; }));
    waitCheckpoint();
    assert(root.exitCheckpointFailedForTesting() && !launched && root.enabled());
    rmdir(badTemporary);
    assert(root.beginExitCheckpointForTesting());
    waitCheckpoint();
    assert(root.exitCheckpointCommittedForTesting());
    assert(readText(buildPath(state, "threads.index.json")).indexOf("Unsent draft survives restart") >= 0);
    writeln("PASS failed snapshots gate helper launch; recovery closes only after a durable final snapshot");
    return 0;
}
