module conversation_switch_responsiveness_contracts;

// Switching conversations through the sidebar must stay responsive even when
// the conversations being switched between have long histories. Measure the
// real click path, the synchronous selection work, and the following frame.

import aurora;
import auroraopencode.appui : OpenCodeRoot, SessionListView;
import auroraopencode.core : opencodeTheme, setOpencodeStateDirectoryForTesting;
import auroraopencode.restorestore : readThreadHistoryPreview;
import core.memory : GC;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.algorithm : sort;
import std.conv : to;
import std.datetime : Clock;
import std.file : mkdirRecurse, timeLastModified, write;
import std.path : buildPath;
import std.process : environment;
import std.stdio : writeln;
import std.string : indexOf;

private Widget findWidget(Widget root, string id)
{
    if (root.id() == id) return root;
    foreach (child; root.children())
        if (auto found = findWidget(child, id)) return found;
    return null;
}

private int rowForSession(OpenCodeRoot root, SessionListView list, int session)
{
    foreach (row; 0 .. cast(int) list.items().length)
        if (root.visibleSessionIndexAtRowForTesting(row) == session) return row;
    return -1;
}

private long micros(MonoTime began)
{
    return (MonoTime.currTime - began).total!"usecs";
}

private void fillConversation(OpenCodeRoot root, int messageCount, string label)
{
    // Feed the fixture in bounded chunks and let the journal owner drain it
    // between chunks. Enqueuing all messages in one tight loop overflowed the
    // journal queue and triggered durability recovery, which legitimately
    // marks state dirty and would contaminate the read-only-switch assertion.
    enum chunkSize = 64;
    foreach (chunkStart; 0 .. messageCount / chunkSize + 1)
    {
        const start = chunkStart * chunkSize;
        if (start >= messageCount) break;
        const end = start + chunkSize < messageCount ? start + chunkSize : messageCount;
        string[] roles, bodies;
        roles.length = end - start;
        bodies.length = end - start;
        foreach (i; start .. end)
        {
            const slot = i - start;
            roles[slot] = i % 2 == 0 ? "user" : "assistant";
            bodies[slot] = label ~ " turn " ~ to!string(i / 2) ~
                "\n\nA realistic implementation note with **formatting**, `inline code`, " ~
                "and a short list:\n- inspect the existing flow\n- preserve the user's state\n" ~
                "- verify the rendered result\n\n" ~
                "Some more prose keeps the message representative of a long chat rather " ~
                "than a tiny stress string. " ~
                "The actual details mention files, commands and outcomes so the markdown " ~
                "layout and wrapping take the same path as normal work.\n\n" ~
                "```d\nvoid example" ~ to!string(i) ~ "() {}\n```\n";
        }
        root.addConversationForTesting(roles, bodies);
        root.flushJournalForTesting();
    }
}

private void verifyPreviewParser(string state)
{
    const dir = buildPath(state, "preview-unit");
    mkdirRecurse(buildPath(dir, "threads"));
    const valid = `{"messages":[` ~
        `{"id":"m1","role":"user","content":"one"},` ~
        `{"id":"m2","parentId":"m1","role":"assistant","content":"brace } bracket ] inside"},` ~
        `{"id":"m3","parentId":"m2","role":"user","content":"three"},` ~
        `{"id":"m4","parentId":"m3","role":"assistant","content":"four"},` ~
        `{"id":"m5","parentId":"m4","role":"assistant","content":"five"}]}`;
    write(buildPath(dir, "threads", "valid.json"), valid);
    auto preview = readThreadHistoryPreview(dir, "valid", "m5", 3);
    assert(preview.messages.length == 3 && preview.messages[0].id == "m3" &&
        preview.messages[$ - 1].id == "m5",
        "bounded preview did not return the requested active tail");
    assert(readThreadHistoryPreview(dir, "valid", "m2", 3).messages.length == 0,
        "preview returned a tail that does not end on the active leaf");
    auto older = readThreadHistoryPreview(dir, "valid", "m5", 2);
    assert(older.messages.length == 2 && older.messages[0].id == "m4" &&
        older.hasOlder, "preview did not report the older active tail");

    const branched = `{"messages":[` ~
        `{"id":"b1","role":"user","content":"one"},` ~
        `{"id":"b2","parentId":"b1","role":"assistant","content":"two"},` ~
        `{"id":"b3","parentId":"b1","role":"assistant","content":"abandoned"},` ~
        `{"id":"b4","parentId":"b2","role":"user","content":"three"},` ~
        `{"id":"b5","parentId":"b4","role":"assistant","content":"four"}]}`;
    write(buildPath(dir, "threads", "branched.json"), branched);
    auto branchTail = readThreadHistoryPreview(dir, "branched", "b5", 3);
    assert(branchTail.messages.length == 3 &&
        branchTail.messages[0].id == "b2" &&
        branchTail.messages[1].id == "b4" &&
        branchTail.messages[2].id == "b5" && branchTail.hasOlder,
        "preview did not resolve the active branch tail");
    auto fullBranch = readThreadHistoryPreview(dir, "branched", "b5", 4);
    assert(fullBranch.messages.length == 4 && !fullBranch.hasOlder &&
        fullBranch.messages[0].id == "b1" && fullBranch.messages[2].id == "b4",
        "preview did not stop at the oldest active branch message");

    const broken = `{"messages":[` ~
        `{"id":"x1","role":"user","content":"one"},` ~
        `{"id":"x2","parentId":"wrong","role":"assistant","content":"two"}]}`;
    write(buildPath(dir, "threads", "broken.json"), broken);
    assert(readThreadHistoryPreview(dir, "broken", "x2", 3).messages.length == 0,
        "preview accepted a non-contiguous message chain");
    write(buildPath(dir, "threads", "invalid.json"), "{broken");
    assert(readThreadHistoryPreview(dir, "invalid", "x2", 3).messages.length == 0,
        "preview accepted malformed JSON");
    write(buildPath(dir, "threads", "cycle.json"),
        `{"messages":[{"id":"a","parentId":"b"},{"id":"unused"},{"id":"b","parentId":"a"}]}`);
    assert(!readThreadHistoryPreview(dir, "cycle", "b", 3).messages.length,
        "preview accepted a cyclic branch");
}

int main()
{
    const state = buildPath(environment.get("TEMP", "."),
        "aurora-switch-probe-" ~ to!string(Clock.currTime.stdTime));
    mkdirRecurse(state);
    verifyPreviewParser(state);
    write(buildPath(state, "settings.json"),
        `{"baseUrl":"http://127.0.0.1:9/v1","apiKey":"fixture","model":"fixture",` ~
        `"toolsEnabled":false,"quickTitle":false,"emergencyReport":false,` ~
        `"composerSuggestion":true,` ~
        `"experimentalFollowUpSuggestions":false,"experimentalChatRedesign":false}`);
    setOpencodeStateDirectoryForTesting(state);

    WindowOptions options;
    options.width = 1200;
    options.height = 800;
    options.renderer = RendererPreference.software;
    options.startNoActivate = true;
    options.parallelRendererStartup = true;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window);
    window.setRoot(root);
    scope (exit) root.shutdownClient();
    root.isolateClipboardForTesting(true);
    root.pauseToolContinuationForTesting();
    auto driver = new UiTestDriver(window);

    // With AURORA_RENDERER=vulkan the backend can defer submission while
    // an earlier frame is in flight. Include that wait in click-to-frame
    // timings and keep the software fixture's single-attempt contract.
    size_t deferrals;
    scope (exit) writeln("renderer=", window.rendererName(), " deferrals=", deferrals);
    bool submitFrame()
    {
        const first = MonoTime.currTime;
        while (!driver.paint())
        {
            ++deferrals;
            if (!window.hardwareAccelerated() || MonoTime.currTime - first > 100.msecs)
                return false;
            Thread.yield();
        }
        return true;
    }

    const startup = MonoTime.currTime + 10.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < startup)
    {
        root.tickTree(0.02);
        root.projectTranscriptForTesting();
        assert(submitFrame());
    }
    assert(!root.startupPendingForTesting(), "startup restore did not finish");

    auto list = cast(SessionListView) findWidget(root, "oc-sessions");
    assert(list !is null, "conversation list is missing");

    const countA = environment.get("SWITCH_MESSAGES_A", "600").to!int;
    const countB = environment.get("SWITCH_MESSAGES_B", "300").to!int;
    root.newChatForTesting();
    const indexA = root.currentSessionForTesting();
    fillConversation(root, countA, "Chat A");
    root.newChatForTesting();
    const indexB = root.currentSessionForTesting();
    fillConversation(root, countB, "Chat B");
    root.tickTree(0.02);
    assert(submitFrame(), "fixture paint failed");

    void settleFrame()
    {
        root.tickTree(0.02);
        root.projectTranscriptForTesting();
        assert(submitFrame(), "switch frame failed to paint");
    }

    // Warm both conversations through real sidebar clicks so the list's own
    // selected row stays in sync and the caches can be reused by the measured
    // repeated back-and-forth.
    void clickSession(int wanted)
    {
        const row = rowForSession(root, list, wanted);
        assert(row >= 0, "warm-up conversation is not listed");
        driver.click(list.rowCenterForTesting(row));
        settleFrame();
        assert(root.currentSessionForTesting() == wanted,
            "warm-up sidebar click did not open the target conversation");
    }
    clickSession(indexA);
    clickSession(indexB);
    clickSession(indexA);
    // First open of each synthetic fixture may run one-time legacy task
    // initialization. Persist that migration before measuring steady-state
    // browsing so the assertion below covers only read-only switches.
    root.persistForTesting();
    assert(!root.stateDirtyForTesting(), "persistForTesting left state dirty");
    const indexBeforeBrowsing = timeLastModified(buildPath(state, "threads.index.json"));

    long[] selectSamples, clickSamples, frameSamples, totalSamples;
    int target = indexA;
    foreach (iteration; 0 .. 8)
    {
        target = target == indexA ? indexB : indexA;
        const row = rowForSession(root, list, target);
        assert(row >= 0, "target conversation is not listed");
        const center = list.rowCenterForTesting(row);

        const clickStart = MonoTime.currTime;
        driver.click(center);
        const clickUs = micros(clickStart);
        assert(!root.stateDirtyForTesting(),
            "sidebar click dirtied state on iteration " ~ to!string(iteration));
        assert(root.currentSessionForTesting() == target,
            "sidebar click did not open the target conversation");

        const frameStart = MonoTime.currTime;
        settleFrame();
        const frameUs = micros(frameStart);
        assert(!root.stateDirtyForTesting(),
            "switch frame dirtied state on iteration " ~ to!string(iteration));
        clickSamples ~= clickUs;
        frameSamples ~= frameUs;
        totalSamples ~= clickUs + frameUs;
        writeln("switch ", iteration, " -> ", target == indexA ? "A" : "B",
            " click_us=", clickUs, " frame_us=", frameUs,
            " total_us=", clickUs + frameUs);
    }

    selectSamples.sort();
    clickSamples.sort();
    frameSamples.sort();
    totalSamples.sort();
    writeln("switch median click_us=", clickSamples[clickSamples.length / 2],
        " frame_us=", frameSamples[frameSamples.length / 2],
        " total_us=", totalSamples[totalSamples.length / 2],
        " max_total_us=", totalSamples[$ - 1],
        " rows=", root.messageColumnVisualCountForTesting());
    assert(totalSamples[totalSamples.length / 2] < 50_000,
        "warm chat switching stopped feeling instant");
    assert(totalSamples[$ - 1] < 150_000,
        "warm chat switching stalled a frame");

    // Opening chats is a read. It must not dirty either conversation or
    // schedule the debounced full-conversation snapshot, which copies long
    // message arrays on the UI thread a few seconds after browsing.
    const idleStart = MonoTime.currTime;
    while ((MonoTime.currTime - idleStart).total!"msecs" < 5_300)
    {
        settleFrame();
        Thread.sleep(5.msecs);
    }
    assert(timeLastModified(buildPath(state, "threads.index.json")) ==
        indexBeforeBrowsing,
        "read-only chat switching scheduled a delayed snapshot/write");
    assert(!root.stateDirtyForTesting(),
        "read-only chat switching dirtied state during idle wait");

    // Switching must stay instant while another conversation streams in the
    // background. Its queued events share the tick/service path with the
    // sidebar click and must not delay opening the selected chat.
    root.newChatForTesting();
    const background = root.currentSessionForTesting();
    root.addConversationForTesting(["user"], ["background work"]);
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.selectSessionForTesting(indexA);
    root.refreshSessionListForTesting();
    root.persistForTesting();
    assert(!root.stateDirtyForTesting(), "background switch setup left state dirty");
    long[] backgroundTotals;
    int backgroundTarget = indexA;
    const backgroundSamples = environment.get("SWITCH_BACKGROUND_SAMPLES", "4").to!int;
    assert(backgroundSamples > 0);
    foreach (iteration; 0 .. backgroundSamples)
    {
        backgroundTarget = backgroundTarget == indexA ? indexB : indexA;
        root.queueContentInSessionForTesting(background,
            " background piece " ~ to!string(iteration));
        const row = rowForSession(root, list, backgroundTarget);
        assert(row >= 0, "background switch target is not listed");
        const center = list.rowCenterForTesting(row);
        const before = GC.allocatedInCurrentThread();
        const pauses = GC.profileStats.totalPauseTime;
        const clickStart = MonoTime.currTime;
        driver.click(center);
        const clickUs = micros(clickStart);
        assert(root.currentSessionForTesting() == backgroundTarget,
            "background chat delayed the sidebar switch");
        const frameStart = MonoTime.currTime;
        root.tickTree(0.02);
        const tickUs = micros(frameStart);
        root.projectTranscriptForTesting();
        const projectedUs = micros(frameStart);
        assert(submitFrame(), "background switch frame failed to paint");
        const frameUs = micros(frameStart);
        const allocated = GC.allocatedInCurrentThread() - before;
        const pauseUs = (GC.profileStats.totalPauseTime - pauses).total!"usecs";
        backgroundTotals ~= clickUs + frameUs;
        writeln("switch with background ", iteration, " click_us=", clickUs,
            " frame_us=", frameUs, " total_us=", clickUs + frameUs,
            " tick_us=", tickUs, " project_us=", projectedUs - tickUs,
            " scene_us=", window.lastSceneMicros(), " render_us=", window.lastRenderMicros(),
            " pause_us=", pauseUs, " alloc_bytes=", allocated);
    }
    backgroundTotals.sort();
    writeln("switch_with_background median_us=",
        backgroundTotals[backgroundTotals.length / 2],
        " max_us=", backgroundTotals[$ - 1]);
    assert(backgroundTotals[backgroundTotals.length / 2] < 50_000,
        "background work made chat switching stop feeling instant");
    assert(backgroundTotals[$ - 1] < 150_000,
        "background work stalled a chat switch frame");
    root.selectSessionForTesting(background);
    root.stopActiveTurnForTesting();
    root.selectSessionForTesting(indexA);
    root.refreshSessionListForTesting();

    // Cold lazy load: after a relaunch only the current conversation's
    // messages are loaded. Opening another large chat reads its history from
    // disk, then repairs its graph and rebuilds the transcript on the UI
    // thread. Measure the whole click-to-visible interaction.
    clickSession(indexB);
    root.persistForTesting();
    root.reloadSessionsForTesting();
    root.refreshSessionListForTesting();
    settleFrame();
    assert(root.currentSessionForTesting() == indexB,
        "reload did not restore the selected chat");
    const coldRow = rowForSession(root, list, indexA);
    assert(coldRow >= 0, "cold-load target is not listed after reload");
    const coldStart = MonoTime.currTime;
    driver.click(list.rowCenterForTesting(coldRow));
    const coldClickUs = micros(coldStart);
    assert(root.currentSessionForTesting() == indexA,
        "cold sidebar click did not switch to the target");
    assert(root.historyPendingForTesting(),
        "cold fixture unexpectedly avoided asynchronous history load");
    assert(root.messageColumnVisualCountForTesting() > 0,
        "cold switch rendered no last-page preview while history was loading");
    assert(root.messageCountForTesting() < countA,
        "cold switch did not start from a bounded last-page preview");
    long coldMaxFrameUs;
    const coldDeadline = MonoTime.currTime + 15.seconds;
    while (root.historyPendingForTesting() && MonoTime.currTime < coldDeadline)
    {
        const frameStart = MonoTime.currTime;
        settleFrame();
        const frameUs = micros(frameStart);
        if (frameUs > coldMaxFrameUs) coldMaxFrameUs = frameUs;
    }
    assert(!root.historyPendingForTesting(), "cold history never loaded");
    assert(root.messageCountForTesting() == countA,
        "full verified history did not replace the bounded preview");
    settleFrame();
    writeln("cold switch click_us=", coldClickUs,
        " max_frame_us=", coldMaxFrameUs,
        " total_us=", micros(coldStart),
        " visual_rows=", root.messageColumnVisualCountForTesting());
    assert(coldClickUs < 100_000,
        "cold chat switch blocked the click handler");
    assert(coldMaxFrameUs < 150_000,
        "cold chat switch stalled while loading history");
    assert(micros(coldStart) < 500_000,
        "cold chat switch did not settle promptly");

    // Full-history rendering: complete histories keep every message in the
    // transcript column while virtualization bounds materialized rows and
    // scrolling to the top reveals the first prompt.
    assert(root.hiddenHistoryCountForTesting() == 0,
        "a complete large history still hid earlier messages");
    assert(root.messageColumnVisualCountForTesting() >= countA,
        "the complete large history was not preserved in the transcript");

    long[] rebuildSamples;
    foreach (_; 0 .. 8)
    {
        const start = MonoTime.currTime;
        root.rebuildForTesting();
        root.projectTranscriptForTesting();
        assert(submitFrame(), "large-history rebuild frame failed to paint");
        rebuildSamples ~= micros(start);
    }
    rebuildSamples.sort();
    writeln("large_rebuild_paint_us median=", rebuildSamples[rebuildSamples.length / 2],
        " max=", rebuildSamples[$ - 1]);

    const topStart = MonoTime.currTime;
    root.scrollToForTesting(0);
    settleFrame();
    const topUs = micros(topStart);
    assert(root.bubbleVisibleForTesting(0) && root.bubbleHeightForTesting(0) > 0,
        "scrolling to the top of the large history did not show the first message");
    assert(root.materializedTranscriptRowsForTesting() < 160,
        "scrolling the large history materialized every row");
    writeln("large_history_scroll_top_us=", topUs,
        " rows=", root.messageColumnVisualCountForTesting());
    assert(root.beginExitCheckpointForTesting(), "Switch test could not begin closing");
    const closeDeadline = MonoTime.currTime + 15.seconds;
    while (root.exitCheckpointPendingForTesting() && MonoTime.currTime < closeDeadline)
    { window.onNativeTick(0.01); Thread.sleep(2.msecs); }
    assert(root.exitCheckpointCommittedForTesting(), "Switch test failed to close cleanly");
    window.onNativeShutdown();
    return 0;
}
