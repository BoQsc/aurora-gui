module live_thinking_phase_contracts;

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core : opencodeTheme, setOpencodeStateDirectoryForTesting;
import core.thread : Thread;
import core.time : MonoTime, msecs;
import std.conv : to;
import std.file : mkdirRecurse, tempDir, write;
import std.path : buildPath;
import std.stdio : writeln;
import std.string : indexOf;

private static immutable string[] pulseGlyphs = ["\u258c", "\u2590"];

private bool hasPulse(string header)
{
    foreach (glyph; pulseGlyphs)
        if (header.indexOf(glyph) >= 0) return true;
    return false;
}

private Widget findWidget(Widget root, string id)
{
    if (root.id() == id) return root;
    foreach (child; root.children())
        if (auto found = findWidget(child, id)) return found;
    return null;
}

int main()
{
    const state = buildPath(tempDir(), "aurora-live-thinking-phase-" ~
        to!string(MonoTime.currTime.ticks));
    mkdirRecurse(state);
    write(buildPath(state, "settings.json"),
        `{"baseUrl":"http://127.0.0.1:1/v1","apiKey":"fixture","model":"fixture","toolsEnabled":false}`);
    setOpencodeStateDirectoryForTesting(state);
    WindowOptions options;
    options.width = 1100;
    options.height = 760;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window);
    window.setRoot(root);
    auto driver = new UiTestDriver(window);
    scope (exit) { root.shutdownClient(); window.close(); }
    foreach (_; 0 .. 30) { root.tickTree(0.02); Thread.sleep(10.msecs); }

    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["Explain the transition."]);
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.tickTree(0.02);
    assert(root.activityVisibleForTesting(),
        "A fresh stream did not show its pre-token activity row");

    root.streamReasoningForTesting("Considering the request before answering.");
    root.tickTree(0.02);
    const thinkingHeader = root.streamThinkingHeaderTextForTesting();
    assert(thinkingHeader.indexOf("Thinking") >= 0,
        "Reasoning phase lost its Thinking header: [" ~ thinkingHeader ~ "]");
    assert(hasPulse(thinkingHeader),
        "Reasoning phase did not show the ongoing Thinking pulse: [" ~
        thinkingHeader ~ "]");
    assert(root.liveThinkingTailForTesting().indexOf("Considering") >= 0,
        "Reasoning phase hid the live reasoning tail: [" ~
        root.liveThinkingTailForTesting() ~ "]");

    root.streamContentForTesting("Answer text starts now.");
    root.tickTree(0.02);
    const answerHeader = root.streamThinkingHeaderTextForTesting();
    assert(answerHeader.indexOf("Thinking") >= 0 &&
        answerHeader.indexOf("tokens") >= 0,
        "Thinking header lost its settled stats after answer text appeared: [" ~
        answerHeader ~ "]");
    assert(!hasPulse(answerHeader),
        "Thinking still looked ongoing after answer text appeared: [" ~
        answerHeader ~ "]");
    assert(answerHeader.indexOf("no new output") < 0,
        "Quiet clock appeared immediately after answer text: [" ~ answerHeader ~ "]");
    assert(root.liveThinkingTailForTesting().length == 0,
        "Reasoning tail survived into the answer text: [" ~
        root.liveThinkingTailForTesting() ~ "]");

    // Ticking the UI must not resume the thinking pulse or quiet clock while
    // answer text streams; the token counter still paces.
    foreach (_; 0 .. 10) root.tickTree(0.02);
    const tickedHeader = root.streamThinkingHeaderTextForTesting();
    assert(!hasPulse(tickedHeader),
        "Thinking pulse resumed while answer text streamed: [" ~ tickedHeader ~ "]");
    assert(tickedHeader.indexOf("no new output") < 0,
        "Quiet clock appeared while answer text streamed: [" ~ tickedHeader ~ "]");
    assert(root.streamLiveTokensForTesting() > 0,
        "Live token count stopped while answer text streamed");

    // Reasoning that arrives after text appeared must not re-enter the live
    // thinking phase above the text either.
    root.streamReasoningForTesting(" A late thought arrives after the text.");
    root.tickTree(0.02);
    const lateHeader = root.streamThinkingHeaderTextForTesting();
    assert(lateHeader.indexOf("Thinking") >= 0,
        "Late reasoning lost the Thinking header: [" ~ lateHeader ~ "]");
    assert(!hasPulse(lateHeader),
        "Late reasoning re-enabled the ongoing Thinking pulse after text: [" ~
        lateHeader ~ "]");

    root.streamContentForTesting(" The rest of the answer.");
    root.finishStreamForTesting();
    root.tickTree(0.02);
    assert(root.thinkingHeaderCountForTesting() == 1,
        "Settled reply did not keep one Thinking header, got " ~
        to!string(root.thinkingHeaderCountForTesting()));
    const settledHeader = root.lastAssistantThinkingHeaderTextForTesting();
    assert(settledHeader.indexOf("Thinking") >= 0 && !hasPulse(settledHeader),
        "Settled Thinking header still looked ongoing: [" ~ settledHeader ~ "]");

    // Compact mode keeps the settled flow: prose text followed by its compact
    // activity disclosure containing the round's Thinking.
    root.setExperimentalChatRedesignForTesting(true);
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["Do the work"]);
    root.appendToolRequestTurnForTesting("First thought", "call-1", "read",
        `{"filePath":"a.txt"}`, "Reading the file now.");
    root.appendOwnedToolResultForTesting("call-1", "read", "file body",
        `{"filePath":"a.txt"}`, 0, 0, "");
    root.rebuildForTesting();
    foreach (_; 0 .. 3) { root.tickTree(0.02); assert(driver.paint()); }
    auto batch = findWidget(root, "oc-activity-batch");
    assert(batch !is null, "Compact transcript did not create its activity Thinking batch");
    size_t proseRow = size_t.max;
    foreach (i, line; root.columnDebugForTesting())
        if (line.indexOf(`txt="Reading the file now."`) >= 0)
        {
            proseRow = i;
            break;
        }
    assert(proseRow != size_t.max, "Compact transcript lost its prose row");
    assert(batch.bounds().y > root.bubbleBoundsForTesting(cast(int) proseRow).y,
        "Compact transcript did not keep prose before its activity Thinking batch");

    writeln("PASS Thinking stops looking ongoing once answer text appears; compact order intact");
    return 0;
}
