module multichat_lag_probe;

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core : ChatMessage, opencodeTheme, setOpencodeStateDirectoryForTesting;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.algorithm : sort;
import std.conv : to;
import std.file : mkdirRecurse, write;
import std.path : buildPath;
import std.stdio : stdout, writeln;

private void addHistory(OpenCodeRoot root, int messages, string label, bool rich,
    int richScale = 1)
{
    enum chunk = 64;
    for (int start = 0; start < messages; start += chunk)
    {
        const int end = start + chunk < messages ? start + chunk : messages;
        string[] roles;
        string[] bodies;
        roles.length = end - start;
        bodies.length = end - start;
        foreach (i; start .. end)
        {
            const slot = i - start;
            roles[slot] = i % 2 ? "assistant" : "user";
            if (rich)
            {
                string body = label ~ " turn " ~ to!string(i / 2) ~ "\n\n" ~
                    "Representative implementation note with **formatting**, `inline code`, " ~
                    "a [link](https://example.com), and a short list:\n" ~
                    "- inspect the existing flow\n- preserve the user's state\n" ~
                    "- verify the rendered result\n\n" ~
                    "```d\nvoid example" ~ to!string(i) ~ "() {}\n```\n\n" ~
                    "Additional prose keeps the message representative of a long history. " ~
                    "Files, commands and outcomes are described so markdown layout and wrapping " ~
                    "exercise the normal path.";
                foreach (section; 0 .. richScale)
                    body ~= "\n\n### Review section " ~ to!string(section) ~ "\n\n" ~
                        "A detailed paragraph explaining the change, constraints, and " ~
                        "verification with **emphasis**, `inline code`, and a " ~
                        "[reference](https://example.com). Line wrapping and markdown " ~
                        "layout must exercise the normal path with enough text to span " ~
                        "several visual lines in the transcript.\n\n" ~
                        "```d\nvoid example" ~ to!string(i) ~ "_" ~
                        to!string(section) ~ "() {\n" ~
                        "    // inspect, change and verify the implementation\n" ~
                        "    writeln(\"verification section " ~ to!string(section) ~ "\");\n" ~
                        "}\n```";
                bodies[slot] = body;
            }
            else
                bodies[slot] = label ~ " history " ~ to!string(i) ~
                    ": recorded tool result and implementation note.";
        }
        root.addConversationForTesting(roles, bodies);
        root.flushJournalForTesting();
    }
}

private double msSince(MonoTime start)
{
    return cast(double) (MonoTime.currTime - start).total!"msecs";
}

private long usSince(MonoTime start)
{
    return (MonoTime.currTime - start).total!"usecs";
}

int main(string[] args)
{
    if (args.length < 6)
    {
        writeln("usage: probe <stateDir> <backgroundChats> <backgroundHistory> <visibleMessages> <streamMs> [finishRepeats] [richScale]");
        return 2;
    }
    const state = args[1];
    const int backgroundCount = to!int(args[2]);
    const int backgroundHistory = to!int(args[3]);
    const int visibleMessages = to!int(args[4]);
    const long streamMs = to!long(args[5]);
    const int finishRepeats = args.length > 6 ? to!int(args[6]) : 2;
    const int richScale = args.length > 7 ? to!int(args[7]) : 1;
    writeln("CONFIG bg_chats=", backgroundCount,
        " bg_history=", backgroundHistory,
        " visible_messages=", visibleMessages,
        " stream_ms=", streamMs,
        " finish_repeats=", finishRepeats,
        " rich_scale=", richScale,
        " chat_message_sizeof=", ChatMessage.sizeof);
    stdout.flush();

    mkdirRecurse(state);
    setOpencodeStateDirectoryForTesting(state);
    write(buildPath(state, "settings.json"),
        `{"baseUrl":"http://127.0.0.1:9/v1","apiKey":"fixture","model":"fixture",` ~
        `"toolsEnabled":false,"quickTitle":false,"composerSuggestion":false,` ~
        `"emergencyReport":false,"experimentalFollowUpSuggestions":false,` ~
        `"smartFileContext":false,"experimentalChatRedesign":false}`);
    WindowOptions options;
    options.width = 1000;
    options.height = 700;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window);
    window.setRoot(root);
    scope (exit) root.shutdownClient();
    auto driver = new UiTestDriver(window);

    const startupDeadline = MonoTime.currTime + 10.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < startupDeadline)
    {
        root.tickTree(0.02);
        Thread.sleep(2.msecs);
    }
    assert(!root.startupPendingForTesting(), "startup restore did not finish");

    // Visible conversation: rich long transcript the user is reading.
    root.newChatForTesting();
    const visible = root.currentSessionForTesting();
    addHistory(root, visibleMessages, "Visible chat", true, richScale);
    root.projectTranscriptForTesting();
    foreach (_; 0 .. 3)
    {
        root.tickTree(0.016);
        assert(driver.paint());
    }

    // Background conversations: long histories whose streaming events will be
    // delivered by the real per-tick service loop.
    int[] backgrounds;
    foreach (b; 0 .. backgroundCount)
    {
        root.newChatForTesting();
        const index = root.currentSessionForTesting();
        addHistory(root, backgroundHistory, "Background " ~ to!string(b), false);
        backgrounds ~= index;
    }
    root.selectSessionForTesting(visible);

    // Settle setup through the real debounced persistence path so dirty
    // tracking starts clean, as it would after an ordinary save.
    const cleanDeadline = MonoTime.currTime + 8.seconds;
    while (root.stateDirtyForTesting() && MonoTime.currTime < cleanDeadline)
    {
        root.tickTree(0.016);
        Thread.sleep(5.msecs);
    }
    assert(!root.stateDirtyForTesting(), "setup state did not settle");
    root.flushRepositoryForTesting();
    Thread.sleep(25.msecs);

    root.tickTree(0.016);
    assert(driver.paint());
    writeln("SETUP visible_rows=", root.messageColumnVisualCountForTesting(),
        " sessions=", root.sessionCountForTesting(), " state_dirty=",
        root.stateDirtyForTesting());
    stdout.flush();
    const rebuildsBeforeStream = root.messageColumnRebuildCountForTesting();

    // Phase 1: three background chats stream through the real client queues
    // while the visible chat stays open. Measure every UI tick+paint frame.
    const piece = "streamed background output piece with ordinary words. ";
    long[] frameUs;
    long[] slowAtMs;
    long[] slowUs;
    const streamStart = MonoTime.currTime;
    while (msSince(streamStart) < streamMs)
    {
        foreach (index; backgrounds)
            root.queueContentInSessionForTesting(index, piece);
        const frameStart = MonoTime.currTime;
        root.tickTree(0.016);
        root.projectTranscriptForTesting();
        assert(driver.paint(), "frame paint failed");
        const frame = usSince(frameStart);
        frameUs ~= frame;
        const at = msSince(streamStart);
        if (frame >= 15_000)
        {
            slowAtMs ~= cast(long) at;
            slowUs ~= frame;
        }
        Thread.sleep(2.msecs);
    }
    const dirtyAfterStream = root.stateDirtyForTesting();
    frameUs.sort();
    long over20, over50, over100;
    foreach (sample; frameUs)
    {
        if (sample >= 20_000) ++over20;
        if (sample >= 50_000) ++over50;
        if (sample >= 100_000) ++over100;
    }
    writeln("STREAM frames=", frameUs.length,
        " median_ms=", frameUs[frameUs.length / 2] / 1000.0,
        " p95_ms=", frameUs[cast(size_t) ((frameUs.length * 95) / 100)] / 1000.0,
        " p99_ms=", frameUs[cast(size_t) ((frameUs.length * 99) / 100)] / 1000.0,
        " max_ms=", frameUs[$ - 1] / 1000.0,
        " over20ms=", over20, " over50ms=", over50, " over100ms=", over100,
        " state_dirty_end=", dirtyAfterStream);
    writeln("VISIBLE_REBUILDS stream_delta=",
        root.messageColumnRebuildCountForTesting() - rebuildsBeforeStream);
    stdout.flush();
    foreach (i; 0 .. slowAtMs.length)
        if (slowAtMs[i] >= 0 && i < 24)
            writeln("SLOW_FRAME at_ms=", slowAtMs[i], " duration_ms=", slowUs[i] / 1000.0);
    stdout.flush();

    // Phase 2: background turn-completion events while the visible transcript
    // is on screen. The old code rebuilt the visible column for each one.
    const rebuildsBeforeFinish = root.messageColumnRebuildCountForTesting();
    long[] finishTotals;
    foreach (round; 0 .. finishRepeats)
    {
        foreach (index; backgrounds)
        {
            const finishStart = MonoTime.currTime;
            root.finishStreamInSessionForTesting(index);
            const finishUs = usSince(finishStart);
            const frameStart = MonoTime.currTime;
            root.tickTree(0.016);
            root.projectTranscriptForTesting();
            assert(driver.paint());
            const frameUsValue = usSince(frameStart);
            const totalUs = finishUs + frameUsValue;
            finishTotals ~= totalUs;
            writeln("FINISH round=", round, " bg=", index,
                " finish_ms=", finishUs / 1000.0,
                " frame_ms=", frameUsValue / 1000.0,
                " total_ms=", totalUs / 1000.0);
            stdout.flush();
        }
    }
    finishTotals.sort();
    writeln("VISIBLE_REBUILDS finish_delta=",
        root.messageColumnRebuildCountForTesting() - rebuildsBeforeFinish);
    writeln("FINISH_SUMMARY samples=", finishTotals.length,
        " median_ms=", finishTotals[finishTotals.length / 2] / 1000.0,
        " max_ms=", finishTotals[$ - 1] / 1000.0);
    stdout.flush();
    return 0;
}
