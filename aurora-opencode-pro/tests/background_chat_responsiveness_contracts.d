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
import std.file : mkdirRecurse, write;
import std.path : buildPath;
import std.process : environment;
import std.stdio : writeln;

private void addHistory(OpenCodeRoot root, int messages, string label)
{
    string[] roles, bodies;
    roles.length = messages;
    bodies.length = messages;
    foreach (i; 0 .. messages)
    {
        roles[i] = i % 2 ? "assistant" : "user";
        bodies[i] = label ~ " message " ~ to!string(i) ~
            "\n\nRepresentative history text with **markdown**, `code`, " ~
            "and enough prose to wrap across a couple of lines.\n";
    }
    root.addConversationForTesting(roles, bodies);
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
    writeln("PASS background conversations do not rebuild or dirty the visible chat");
    return 0;
}
