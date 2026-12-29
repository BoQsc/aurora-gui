module queued_reorder_contracts;

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core;
import auroraopencode.queuedprompts : queuePrompt, moveQueuedPrompt;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.conv : to;
import std.file : exists, mkdirRecurse, readText, rmdirRecurse, tempDir;
import std.json : parseJSON;
import std.path : buildPath;
import std.stdio : writeln;
import std.string : indexOf;

int main()
{
    // Storage-level reorder keeps prompt contexts aligned with their texts.
    ChatSession queued;
    ChatPromptContext firstCtx, secondCtx;
    firstCtx.text = "first context";
    secondCtx.text = "second context";
    queuePrompt(queued, "first prompt", firstCtx, false);
    queuePrompt(queued, "second prompt", secondCtx, false);
    assert(queued.queuedFollowUps == ["first prompt", "second prompt"]);
    assert(moveQueuedPrompt(queued, false, 0, 1));
    assert(queued.queuedFollowUps == ["second prompt", "first prompt"]);
    assert(queued.queuedFollowUpContext.length == 2 &&
        queued.queuedFollowUpContext[0].text == "second context" &&
        queued.queuedFollowUpContext[1].text == "first context",
        "moving a queued prompt lost its saved context");

    // Legacy text-only additions can leave the context list shorter than the
    // text list; moving across that boundary still preserves each context.
    ChatSession legacy;
    ChatPromptContext legacyCtx;
    legacyCtx.text = "legacy context";
    queuePrompt(legacy, "plain first", ChatPromptContext.init, false);
    queuePrompt(legacy, "context second", legacyCtx, false);
    assert(legacy.queuedFollowUpContext.length == 2 &&
        legacy.queuedFollowUpContext[0].text.length == 0 &&
        legacy.queuedFollowUpContext[1].text == "legacy context");
    assert(moveQueuedPrompt(legacy, false, 1, 0));
    assert(legacy.queuedFollowUps == ["context second", "plain first"] &&
        legacy.queuedFollowUpContext[0].text == "legacy context" &&
        legacy.queuedFollowUpContext[1].text.length == 0,
        "legacy queued context alignment broke on reorder");

    const stateDir = buildPath(tempDir(),
        "aurora-opencode-pro-queued-reorder-state");
    if (exists(stateDir)) rmdirRecurse(stateDir);
    mkdirRecurse(stateDir);
    setOpencodeStateDirectoryForTesting(stateDir);
    Settings settings;
    settings.baseUrl = "http://127.0.0.1:9";
    settings.apiKey = "fixture";
    settings.model = "fixture";
    settings.quickTitle = false;
    saveSettings(settings);

    WindowOptions options;
    options.title = "Aurora OpenCode Pro queued reorder contracts";
    options.width = 1200;
    options.height = 800;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window);
    window.setRoot(root);
    scope (exit) root.shutdownClient();
    auto driver = new UiTestDriver(window);
    void pump()
    {
        window.onNativeTick(0.02);
        root.projectTranscriptForTesting();
        assert(driver.paint());
    }
    const ready = MonoTime.currTime + 8.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < ready)
    {
        pump();
        Thread.sleep(5.msecs);
    }
    assert(!root.startupPendingForTesting(), "startup history did not finish");
    root.pauseToolContinuationForTesting();

    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["long running job"]);
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.streamReasoningForTesting("working");
    root.queueFollowUpForTesting("first queued");
    root.queueFollowUpForTesting("second queued");
    root.queueFollowUpForTesting("third queued");
    pump();
    pump();
    assert(root.turnBusyForTesting() && root.queuedFollowUpCountForTesting() == 3,
        "queued reorder fixture did not stay pending");
    assert(root.queuedPromptBubbleCountForTesting() == 3 &&
        root.queuedPromptBubbleTextForTesting(0).indexOf("first queued") == 0 &&
        root.queuedPromptBubbleTextForTesting(1).indexOf("second queued") == 0 &&
        root.queuedPromptBubbleTextForTesting(2).indexOf("third queued") == 0,
        "queued prompts were not shown in submission order");

    // Drag the last queued message above the first.
    const source = root.queuedPromptPanelCenterForTesting(2);
    const firstPanel = root.queuedPromptPanelBoundsForTesting(0);
    assert(source.x >= 0 && source.y >= 0 && firstPanel.height > 0,
        "queued prompt panels did not lay out");
    driver.moveTo(source);
    driver.mouseDown();
    driver.moveTo(Point(source.x, source.y - 8));
    pump();
    assert(root.queuedPromptDragActiveForTesting(),
        "dragging a queued message did not begin a reorder");
    driver.moveTo(Point(source.x, firstPanel.y - 4));
    pump();
    assert(root.queuedPromptDragActiveForTesting() &&
        root.queuedPromptDragSlotForTesting() == 0,
        "dragged message did not target the top insertion slot: slot=" ~
        to!string(root.queuedPromptDragSlotForTesting()));
    assert(root.queuedPromptDragLabelForTesting().indexOf("third queued") == 0,
        "drag label did not name the dragged queued message: " ~
        root.queuedPromptDragLabelForTesting());
    driver.mouseUp();
    pump();
    pump();
    assert(!root.queuedPromptDragActiveForTesting(),
        "queued reorder drag stayed active after release");
    assert(root.queuedFollowUpCountForTesting() == 3 &&
        root.queuedPromptBubbleTextForTesting(0).indexOf("third queued") == 0 &&
        root.queuedPromptBubbleTextForTesting(1).indexOf("first queued") == 0 &&
        root.queuedPromptBubbleTextForTesting(2).indexOf("second queued") == 0,
        "dragging the queued message up did not reorder it: " ~
        root.queuedPromptBubbleTextForTesting(0) ~ " | " ~
        root.queuedPromptBubbleTextForTesting(1) ~ " | " ~
        root.queuedPromptBubbleTextForTesting(2));

    // Drag it back down past the last message.
    const lastPanel = root.queuedPromptPanelBoundsForTesting(2);
    const downFrom = root.queuedPromptPanelCenterForTesting(0);
    driver.moveTo(downFrom);
    driver.mouseDown();
    driver.moveTo(Point(downFrom.x, downFrom.y + 8));
    pump();
    assert(root.queuedPromptDragActiveForTesting(),
        "second queued reorder drag did not begin");
    driver.moveTo(Point(downFrom.x, lastPanel.y + lastPanel.height + 4));
    pump();
    assert(root.queuedPromptDragSlotForTesting() == 3,
        "downward drag did not target the last insertion slot: slot=" ~
        to!string(root.queuedPromptDragSlotForTesting()));
    driver.mouseUp();
    pump();
    pump();
    assert(root.queuedFollowUpCountForTesting() == 3 &&
        root.queuedPromptBubbleTextForTesting(0).indexOf("first queued") == 0 &&
        root.queuedPromptBubbleTextForTesting(1).indexOf("second queued") == 0 &&
        root.queuedPromptBubbleTextForTesting(2).indexOf("third queued") == 0,
        "dragging the queued message down did not reorder it: " ~
        root.queuedPromptBubbleTextForTesting(0) ~ " | " ~
        root.queuedPromptBubbleTextForTesting(1) ~ " | " ~
        root.queuedPromptBubbleTextForTesting(2));

    root.persistForTesting();
    bool persisted;
    foreach (saved; parseJSON(readText(buildPath(stateDir,
        "threads.index.json")))["sessions"].array)
        if (auto savedQueue = "queuedFollowUps" in saved.object)
            if (savedQueue.array.length == 3 &&
                savedQueue.array[0].str == "first queued" &&
                savedQueue.array[1].str == "second queued" &&
                savedQueue.array[2].str == "third queued")
                persisted = true;
    assert(persisted, "reordered queued messages were not durably stored in order");
    writeln("PASS queued messages reorder by dragging up and down and persist in the new order");

    // Steering messages reorder within their own group and do not cross into
    // follow-ups when dragged over them.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["another running job"]);
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.queueGuidanceForTesting("steer one");
    root.queueGuidanceForTesting("steer two");
    root.queueFollowUpForTesting("follow one");
    pump();
    pump();
    assert(root.queuedPromptBubbleCountForTesting() == 3,
        "steering fixture did not render all queued bubbles");
    const steerFrom = root.queuedPromptPanelCenterForTesting(0);
    const steerSecond = root.queuedPromptPanelBoundsForTesting(1);
    driver.moveTo(steerFrom);
    driver.mouseDown();
    driver.moveTo(Point(steerFrom.x, steerFrom.y + 8));
    pump();
    assert(root.queuedPromptDragActiveForTesting(),
        "steering reorder drag did not begin");
    driver.moveTo(Point(steerFrom.x, steerSecond.y + steerSecond.height + 4));
    pump();
    assert(root.queuedPromptDragSlotForTesting() == 2,
        "steering drag did not clamp to its own group end: slot=" ~
        to!string(root.queuedPromptDragSlotForTesting()));
    driver.mouseUp();
    pump();
    pump();
    assert(root.queuedGuidanceCountForTesting() == 2 &&
        root.queuedFollowUpCountForTesting() == 1,
        "steering reorder changed the queue kinds");
    assert(root.queuedPromptBubbleTextForTesting(0).indexOf("steer two") == 0 &&
        root.queuedPromptBubbleTextForTesting(1).indexOf("steer one") == 0 &&
        root.queuedPromptBubbleTextForTesting(2).indexOf("follow one") == 0,
        "steering reorder failed or crossed the queue boundary: " ~
        root.queuedPromptBubbleTextForTesting(0) ~ " | " ~
        root.queuedPromptBubbleTextForTesting(1) ~ " | " ~
        root.queuedPromptBubbleTextForTesting(2));
    writeln("PASS steering queue reorders within itself without promoting to a follow-up");
    return 0;
}
