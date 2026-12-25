module transcript_rebuild_responsiveness_contracts;

// Long and medium histories must stay responsive while their transcript is
// rebuilt or freshly loaded. The visible page is materialized lazily once the
// history reaches the virtualization threshold, and a cold chat switch must
// paint a loading row instead of a blank column until its history lands.

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core : OpenCodeToolCall, setOpencodeStateDirectoryForTesting, opencodeTheme;
import core.memory : GC;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.array : replicate;
import std.conv : to;
import std.file : mkdirRecurse, write;
import std.path : buildPath;
import std.stdio : writeln;

private long micros(MonoTime began)
{
    return (MonoTime.currTime - began).total!"usecs";
}

int main()
{
    const state = buildPath("transcript-rebuild-responsiveness-state-" ~
        to!string(MonoTime.currTime.ticks));
    mkdirRecurse(state);
    setOpencodeStateDirectoryForTesting(state);
    write(buildPath(state, "settings.json"),
        `{"baseUrl":"http://127.0.0.1:9","apiKey":"fixture","model":"fixture",` ~
        `"toolsEnabled":false,"quickTitle":false,"emergencyReport":false,` ~
        `"composerSuggestion":false,"experimentalFollowUpSuggestions":false,` ~
        `"experimentalChatRedesign":false}`);
    WindowOptions options;
    options.width = 1200;
    options.height = 800;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window);
    window.setRoot(root);
    scope (exit) root.shutdownClient();
    auto driver = new UiTestDriver(window);
    const ready = MonoTime.currTime + 5.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < ready)
    {
        root.tickTree(0.02);
        Thread.sleep(2.msecs);
    }
    assert(!root.startupPendingForTesting(), "startup restore did not finish");

    const reasoningText =
        "A realistic reasoning paragraph with enough words to wrap across several lines and exercise shaping. ".replicate(45);
    const replyText =
        "A concise implementation summary with **formatting**, `inline code`, and a short list:\n" ~
        "- inspect the existing flow\n- preserve the user's state\n- verify the rendered result\n";

    // Medium histories used to materialize every bubble eagerly below 80
    // messages, making the rebuild grow sharply as the visible page expanded.
    foreach (count; [60, 120, 300])
    {
        root.newChatForTesting();
        string[] roles, bodies, reasoning;
        roles.length = count;
        bodies.length = count;
        reasoning.length = count;
        foreach (i; 0 .. count)
        {
            roles[i] = i % 2 == 0 ? "user" : "assistant";
            bodies[i] = i % 2 == 0 ? "Please continue with step " ~ to!string(i / 2) : replyText;
            reasoning[i] = i % 2 == 0 ? "" : reasoningText;
        }
        const cold = MonoTime.currTime;
        root.addConversationForTestingWithReasoning(roles, bodies, reasoning);
        const coldUs = micros(cold);
        long[] warm;
        foreach (_; 0 .. 4)
        {
            const started = MonoTime.currTime;
            root.rebuildForTesting();
            warm ~= micros(started);
        }
        const paint = MonoTime.currTime;
        assert(driver.paint(), "transcript paint failed");
        const paintUs = micros(paint);
        const materialized = root.materializedTranscriptRowsForTesting();
        writeln("count=", count, " cold_rebuild_us=", coldUs, " warm=", warm,
            " paint_us=", paintUs, " materialized=", materialized,
            " visuals=", root.messageColumnVisualCountForTesting());
        assert(materialized < 40,
            "medium history materialized its whole page instead of deferring rows");
        assert(coldUs < 150_000,
            "cold transcript rebuild stalled a medium history");
        foreach (value; warm)
            assert(value < 60_000, "warm transcript rebuild stalled a frame");
        assert(paintUs < 300_000, "first transcript paint stalled a frame");
    }

    // Tool-heavy round histories used to force a full-page rebuild to
    // deep-compare every retained message payload (large tool results included)
    // on each foreground update, stalling 120-row chats for ~150-200 ms.
    root.newChatForTesting();
    root.addConversationForTesting(["user"],
        ["Investigate a long tool-round transcript without dropping frames."]);
    const toolOutput =
        "Detailed tool result line with source context and verification detail.\n"
            .replicate(12_000);
    const roundReasoning =
        "Checking each source region carefully before the next edit. ".replicate(12);
    enum toolRounds = 59;
    foreach (i; 0 .. toolRounds)
    {
        const callId = "read-" ~ to!string(i);
        const args = `{"filePath":"source-` ~ to!string(i) ~ `.d"}`;
        root.appendToolRequestBatchForTesting(
            [OpenCodeToolCall(callId, "read", args)],
            roundReasoning, "", false);
        root.appendToolMessageForTesting("read", toolOutput, args, 0, 0, "",
            12, callId, false);
    }
    const coldMissesBefore = root.cacheMissesForTesting();
    const coldAllocatedBefore = GC.allocatedInCurrentThread();
    const toolCold = MonoTime.currTime;
    root.addConversationForTesting(["assistant"],
        ["All tool rounds are complete and verified."]);
    const toolColdUs = micros(toolCold);
    const toolColdAllocated = GC.allocatedInCurrentThread() - coldAllocatedBefore;
    const coldMissesAfter = root.cacheMissesForTesting();
    const toolColdMisses = [
        coldMissesAfter[0] - coldMissesBefore[0],
        coldMissesAfter[1] - coldMissesBefore[1],
        coldMissesAfter[2] - coldMissesBefore[2]
    ];
    assert(root.messageCountForTesting() == 120,
        "tool-round fixture did not create the measured 120-message page");
    long[] toolWarm;
    ulong[] toolAllocated;
    ulong[][] toolMisses;
    foreach (_; 0 .. 5)
    {
        const allocatedBefore = GC.allocatedInCurrentThread();
        const missesBefore = root.cacheMissesForTesting();
        const started = MonoTime.currTime;
        root.rebuildForTesting();
        toolWarm ~= micros(started);
        toolAllocated ~= GC.allocatedInCurrentThread() - allocatedBefore;
        const missesAfter = root.cacheMissesForTesting();
        toolMisses ~= [
            missesAfter[0] - missesBefore[0],
            missesAfter[1] - missesBefore[1],
            missesAfter[2] - missesBefore[2]
        ];
    }
    assert(driver.paint(), "tool-round transcript paint failed");
    writeln("tool_rounds cold_us=", toolColdUs,
        " cold_allocated_bytes=", toolColdAllocated,
        " cold_cache_misses=", toolColdMisses, " warm=", toolWarm,
        " allocated_bytes=", toolAllocated,
        " cache_misses=", toolMisses,
        " messages=", root.messageCountForTesting(),
        " visuals=", root.messageColumnVisualCountForTesting(),
        " materialized=", root.materializedTranscriptRowsForTesting());
    assert(toolColdMisses[0] < 10,
        "cold tool-heavy page eagerly built offscreen tool-request bubbles");
    assert(toolColdUs < 80_000,
        "cold tool-heavy transcript rebuild stalled the foreground");
    foreach (value; toolWarm)
        assert(value < 60_000,
            "tool-heavy transcript rebuild stalled a foreground frame");
    foreach (misses; toolMisses)
        assert(misses == [0UL, 0UL, 0UL],
            "warm transcript rebuild recreated retained tool-round widgets");

    // A large cold conversation stays off the UI thread. Its click must paint
    // an immediate loading row, then replace it with the real history.
    root.newChatForTesting();
    const bigId = root.sessionIdForTesting(root.currentSessionForTesting());
    const bigCount = 2000;
    string[] bigRoles, bigBodies;
    bigRoles.length = bigCount;
    bigBodies.length = bigCount;
    foreach (i; 0 .. bigCount)
    {
        bigRoles[i] = i % 2 == 0 ? "user" : "assistant";
        bigBodies[i] = "Large history turn " ~ to!string(i / 2) ~ "\n\n" ~
            "A realistic paragraph with **formatting** and enough prose to make " ~
            "the persisted thread comfortably larger than the synchronous preview limit.\n";
    }
    root.addConversationForTesting(bigRoles, bigBodies);
    root.persistForTesting();
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"], ["Small chat", "Still here"]);
    root.persistForTesting();
    root.reloadSessionsForTesting();
    const bigIndex = root.sessionIndexForTesting(bigId);
    assert(bigIndex >= 0, "large cold conversation missing after reload");
    const clickStart = MonoTime.currTime;
    root.selectSessionForTesting(bigIndex);
    const clickUs = micros(clickStart);
    assert(root.historyPendingForTesting(),
        "large cold conversation loaded synchronously on the UI thread");
    assert(root.messageColumnVisualCountForTesting() > 0,
        "cold switch rendered a blank transcript while large history loaded");
    const deadline = MonoTime.currTime + 10.seconds;
    while (root.historyPendingForTesting() && MonoTime.currTime < deadline)
    {
        root.tickTree(0.02);
        Thread.sleep(2.msecs);
    }
    assert(!root.historyPendingForTesting(), "large cold history never finished loading");
    assert(root.messageCountForTesting() == bigCount,
        "large cold history did not replace the loading row with the full thread");
    root.projectTranscriptForTesting();
    assert(driver.paint(), "large cold transcript paint failed");
    writeln("large_cold_switch click_us=", clickUs,
        " messages=", root.messageCountForTesting(),
        " visuals=", root.messageColumnVisualCountForTesting(),
        " materialized=", root.materializedTranscriptRowsForTesting());
    assert(clickUs < 100_000, "large cold chat switch blocked the click handler");
    window.close();
    return 0;
}