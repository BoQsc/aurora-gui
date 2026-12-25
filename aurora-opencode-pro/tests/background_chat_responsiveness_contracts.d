module background_chat_responsiveness_contracts;

// Conversations that run in the background share the UI thread with the chat
// the user is reading. Their turn/tool events must update their own session
// and the sidebar, but must not rebuild or invalidate the visible transcript
// or schedule debounced full-transcript snapshots. With two or three chats
// open and working at once these per-event costs multiplied into the lag
// reported when several chats were active.

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core : opencodeTheme, setOpencodeStateDirectoryForTesting;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.conv : to;
import std.file : exists, mkdirRecurse, readText, write;
import std.path : buildPath;
import std.process : environment;
import std.stdio : writeln;
import std.string : indexOf;

private void addHistory(OpenCodeRoot root, int messages, string label)
{
    enum chunk = 64;
    for (int start = 0; start < messages; start += chunk)
    {
        const end = start + chunk < messages ? start + chunk : messages;
        string[] roles, bodies;
        roles.length = end - start;
        bodies.length = end - start;
        foreach (i; start .. end)
        {
            const slot = i - start;
            roles[slot] = i % 2 ? "assistant" : "user";
            bodies[slot] = label ~ " message " ~ to!string(i) ~
                "\n\nRepresentative history text with **markdown**, `code`, " ~
                "and enough prose to wrap across a couple of lines.\n";
        }
        root.addConversationForTesting(roles, bodies);
        root.flushJournalForTesting();
    }
}

int main()
{
    const state = buildPath(environment.get("TEMP", "."),
        "aurora-background-chat-responsive-" ~ to!string(MonoTime.currTime.ticks));
    mkdirRecurse(state);
    setOpencodeStateDirectoryForTesting(state);
    write(buildPath(state, "settings.json"),
        `{"baseUrl":"http://127.0.0.1:9","apiKey":"fixture","model":"fixture",` ~
        `"toolsEnabled":false,"quickTitle":false,"composerSuggestion":false,` ~
        `"emergencyReport":false,"experimentalFollowUpSuggestions":false}`);
    WindowOptions options;
    options.width = 1000;
    options.height = 700;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window);
    window.setRoot(root);
    scope (exit) root.shutdownClient();
    auto driver = new UiTestDriver(window);
    const ready = MonoTime.currTime + 10.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < ready)
    {
        root.tickTree(0.02);
        Thread.sleep(5.msecs);
    }
    assert(!root.startupPendingForTesting(), "startup restore did not finish");

    // Start two background chats that are already mid-turn, then switch to a
    // third conversation whose transcript the user is reading.
    root.newChatForTesting();
    const backgroundA = root.currentSessionForTesting();
    root.addConversationForTesting(["user"], ["work in chat A"]);
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.newChatForTesting();
    const backgroundB = root.currentSessionForTesting();
    root.addConversationForTesting(["user"], ["work in chat B"]);
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.newChatForTesting();
    const visible = root.currentSessionForTesting();
    addHistory(root, 240, "Visible chat");
    root.projectTranscriptForTesting();
    assert(driver.paint(), "visible transcript did not paint");
    assert(root.messageColumnVisualCountForTesting() > 0,
        "visible transcript has no rows");
    assert(root.currentSessionForTesting() == visible,
        "fixture is not viewing the visible chat");

    // Opening/building the chats is setup: persist it so the tracked state is
    // clean before measuring background work.
    root.persistForTesting();
    assert(!root.stateDirtyForTesting(), "setup left state dirty");

    // A streamed fragment from a background conversation is journaled through
    // its own runtime but must not schedule a debounced snapshot of every dirty
    // thread, nor touch the visible transcript.
    const rebuildsBeforeDelta = root.messageColumnRebuildCountForTesting();
    root.streamContentInSessionForTesting(backgroundA, "background answer");
    root.streamContentInSessionForTesting(backgroundB, "other background answer");
    assert(root.messageColumnRebuildCountForTesting() == rebuildsBeforeDelta,
        "background stream fragments rebuilt the visible transcript");
    assert(root.lastMessageContentInSessionForTesting(backgroundA) ==
            "background answer" &&
        root.lastMessageContentInSessionForTesting(backgroundB) ==
            "other background answer",
        "background stream fragments were lost or crossed conversations");
    assert(!root.stateDirtyForTesting(),
        "background stream fragments scheduled a debounced full snapshot");

    // The real per-tick service loop uses the same background path. The debug
    // invariant in rebuildMessageColumn must not fire and the visible column
    // must remain untouched while the queued fragment is applied.
    const rebuildsBeforeQueued = root.messageColumnRebuildCountForTesting();
    root.queueContentInSessionForTesting(backgroundA, " via service loop");
    root.tickTree(0.02);
    assert(root.firstServicedRuntimeIdForTesting() ==
            root.sessionIdForTesting(visible),
        "the viewed conversation was not serviced before background chats");
    assert(root.messageColumnRebuildCountForTesting() == rebuildsBeforeQueued,
        "queued background event rebuilt the visible transcript");
    assert(root.lastMessageContentInSessionForTesting(backgroundA) ==
            "background answer via service loop",
        "queued background stream fragment was not applied");
    assert(!root.stateDirtyForTesting(),
        "queued background stream fragment dirtied snapshot state");

    // Settling a background turn rebuilds that chat's own stored view, never
    // the transcript of the chat on screen. Two background completions are
    // exercised so the cost is shown not to scale with concurrent chats.
    const rebuildsBeforeFinish = root.messageColumnRebuildCountForTesting();
    root.completeTurnInSessionForTesting(backgroundA);
    root.tickTree(0.02);
    assert(root.messageColumnRebuildCountForTesting() == rebuildsBeforeFinish,
        "a background turn completion rebuilt the visible transcript");
    root.completeTurnInSessionForTesting(backgroundB);
    root.tickTree(0.02);
    assert(root.messageColumnRebuildCountForTesting() == rebuildsBeforeFinish,
        "a second background turn completion rebuilt the visible transcript");
    assert(root.sessionUnreadForTesting(backgroundA) &&
        root.sessionUnreadForTesting(backgroundB),
        "background completions did not mark their own conversations unread");
    assert(!root.sessionUnreadForTesting(visible),
        "background completion marked the viewed conversation unread");

    // The visible conversation still rebuilds normally for its own activity.
    const rebuildsBeforeVisible = root.messageColumnRebuildCountForTesting();
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.streamContentForTesting("visible answer");
    root.finishStreamForTesting();
    assert(root.messageColumnRebuildCountForTesting() > rebuildsBeforeVisible,
        "the visible conversation stopped rebuilding for its own turn");

    // A large debounced snapshot must copy in bounded slices, take ownership of
    // dirty state only for the snapshot it started, preserve later changes for
    // another save, and cancel cleanly when a synchronous save takes over.
    root.persistForTesting();
    assert(!root.stateDirtyForTesting(), "visible turn left setup state dirty");
    root.setSnapshotCopyBudgetForTesting(1, 16);
    root.persistAsyncForTesting();
    assert(root.snapshotCopyPendingForTesting(),
        "snapshot did not use the bounded incremental copy");
    assert(!root.stateDirtyForTesting(),
        "starting the async snapshot did not take ownership of dirty state");
    int snapshotTicks;
    while (root.snapshotCopyPendingForTesting() && snapshotTicks < 2000)
    {
        root.tickTree(0.016);
        ++snapshotTicks;
    }
    assert(!root.snapshotCopyPendingForTesting(),
        "bounded snapshot copy did not finish");
    assert(snapshotTicks >= 2, "snapshot copy did not span bounded ticks");
    root.flushRepositoryForTesting();
    const index = buildPath(state, "threads.index.json");
    assert(exists(index), "thread index was not written by the bounded snapshot");
    root.setTaskStateForTesting("Snapshot after copy", "active", "required");
    assert(root.stateDirtyForTesting(),
        "change during snapshot copy did not remain dirty");
    root.persistAsyncForTesting();
    assert(root.snapshotCopyPendingForTesting(),
        "second snapshot did not start incrementally");
    snapshotTicks = 0;
    while (root.snapshotCopyPendingForTesting() && snapshotTicks < 2000)
    {
        root.tickTree(0.016);
        ++snapshotTicks;
    }
    assert(!root.snapshotCopyPendingForTesting(),
        "second bounded snapshot copy did not finish");
    assert(!root.stateDirtyForTesting(),
        "completed second snapshot left owned state dirty");
    root.flushRepositoryForTesting();
    assert(readText(index).indexOf("Snapshot after copy") >= 0,
        "change made during the first snapshot was not saved by the next snapshot");
    root.persistAsyncForTesting();
    assert(root.snapshotCopyPendingForTesting(),
        "cancellation fixture did not start a bounded snapshot");
    root.persistForTesting();
    assert(!root.snapshotCopyPendingForTesting() &&
        !root.stateDirtyForTesting(),
        "synchronous persist did not cancel the bounded snapshot job");
    writeln("PASS background conversations do not rebuild or dirty the visible chat; " ~
        "bounded snapshot copy preserves state");
    return 0;
}
