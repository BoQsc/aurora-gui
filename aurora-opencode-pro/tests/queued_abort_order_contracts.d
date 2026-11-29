module auroraopencode_pro_queued_abort_order_contracts;

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core : Settings, saveSettings, opencodeTheme, setOpencodeStateDirectoryForTesting;
import auroraopencode.outputguard : outputRecoveryMarker;
import auroraopencode.outputrecovery : maxOutputRecoveries;
import core.thread : Thread;
import core.time : msecs, seconds;
import std.conv : to;
import std.datetime : Clock;
import std.file : exists, mkdirRecurse, rmdirRecurse, tempDir;
import std.path : buildPath;
import std.stdio : writeln;

/// Ordinary messages stay queued through output recovery. Explicitly promoted
/// messages still preserve their order relative to legacy/control guidance.
int main()
{
    const stateDir = buildPath(tempDir(),
        "aurora-opencode-pro-queued-abort-order-state");
    if (exists(stateDir)) rmdirRecurse(stateDir);
    mkdirRecurse(stateDir);
    setOpencodeStateDirectoryForTesting(stateDir);
    Settings settings; settings.baseUrl = "http://127.0.0.1:9"; settings.apiKey = "fixture";
    settings.model = "fixture"; settings.quickTitle = false;
    saveSettings(settings);

    WindowOptions options;
    options.title = "Aurora OpenCode Pro queued abort order contracts";
    options.width = 1200;
    options.height = 800;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window);
    window.setRoot(root);

    const startupDeadline = Clock.currTime + 5.seconds;
    while (root.startupPendingForTesting() && Clock.currTime < startupDeadline)
    {
        root.tickTree(0.02);
        Thread.sleep(20.msecs);
    }
    assert(!root.startupPendingForTesting(), "startup history did not finish");

    int indexOf(string content)
    {
        foreach (i; 0 .. root.messageCountForTesting())
            if (root.messageContentForTesting(i) == content) return i;
        return -1;
    }

    // Crossing the historical escalation threshold must not end the turn or
    // send pending messages while the original work is still recovering.
    void exhaustRecovery()
    {
        foreach (_; 0 .. maxOutputRecoveries)
            root.addInternalNoteForTesting(
                outputRecoveryMarker ~ " seeded recovery budget");
    }

    void checkWaiting(string first, string second, string original, string site)
    {
        assert(root.turnBusyForTesting(), site ~ " parked unfinished recovery");
        assert(root.queuedGuidanceCountForTesting() == 0 && root.queuedFollowUpCountForTesting() == 2,
            site ~ " consumed the next-turn messages during recovery");
        assert(indexOf(first) < 0 && indexOf(second) < 0,
            site ~ " injected a later message into the unfinished turn");
        assert(root.queuedPromptBubbleTextForTesting(0) == first && root.queuedPromptBubbleTextForTesting(1) == second,
            site ~ " changed the pending message order");
        assert(root.lastSubmittedUserMessageForTesting() == original,
            site ~ " replaced the recovering user request");
    }

    // 1. Repeated provider/output failure still belongs to the current turn.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["Fix the failing test."]);
    root.startTurnClockForTesting();
    exhaustRecovery();
    root.setInputForTesting("NEXT A: keep the change small."); root.sendForTesting();
    root.setInputForTesting("NEXT B: summarize the result."); root.sendForTesting();
    root.projectTranscriptForTesting();
    assert(root.queuedGuidanceCountForTesting() == 0 && root.queuedFollowUpCountForTesting() == 2,
        "normal submission did not populate the next-turn queue");
    assert(root.queuedPromptBubbleCountForTesting() == 2,
        "both pending prompts must be visible before the abort");

    root.injectOutputFailureForTesting("provider_error");
    root.projectTranscriptForTesting();

    checkWaiting("NEXT A: keep the change small.", "NEXT B: summarize the result.", "Fix the failing test.", "output recovery");
    assert(root.queuedPromptBubbleCountForTesting() == 2, "Recovery lost the visible pending messages");
    root.stopActiveTurnForTesting();

    // 2. A stalled-work audit does not manufacture a completed turn either.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["Audit the unfinished task."]);
    root.startTurnClockForTesting();
    exhaustRecovery();
    root.setInputForTesting("NEXT C: record what is left."); root.sendForTesting();
    root.setInputForTesting("NEXT D: then stop."); root.sendForTesting();
    root.projectTranscriptForTesting();
    assert(root.queuedGuidanceCountForTesting() == 0 && root.queuedFollowUpCountForTesting() == 2,
        "the audit fixture did not preserve next-turn submission");

    root.injectOutputFailureForTesting("task_audit_stalled");
    root.projectTranscriptForTesting();

    checkWaiting("NEXT C: record what is left.", "NEXT D: then stop.", "Audit the unfinished task.", "stalled-work recovery");
    root.stopActiveTurnForTesting();

    // 3. Promoted prompt: "Send now" on an earlier steering entry must not let
    // later steering jump ahead of it. The later entry stays queued for the new
    // turn instead of being drained into the turn being interrupted.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["Start the work."]);
    root.startTurnClockForTesting();
    root.queueGuidanceForTesting("STEER A: promote me.");
    root.queueGuidanceForTesting("STEER B: typed later.");
    root.projectTranscriptForTesting();
    assert(root.queuedPromptBubbleCountForTesting() == 2,
        "both steering entries must be pending before the promotion");
    assert(root.clickQueuedPromptActionForTesting(0),
        "the Send now action did not fire");

    assert(indexOf("STEER A: promote me.") == -1,
        "the promoted prompt was applied to the stopped turn instead of opening the next turn");
    assert(indexOf("STEER B: typed later.") == -1 &&
        root.queuedGuidanceCountForTesting() == 1,
        "guidance typed after the promoted prompt was drained ahead of it");
    assert(root.queuedFollowUpCountForTesting() == 1,
        "the promoted prompt did not become the queued next turn");

    // Release the stopped turn and let the promotion open; the later guidance
    // then applies inside it, after the promoted prompt in the transcript.
    root.cancelStreamForTesting();
    const promoteDeadline = Clock.currTime + 2.seconds;
    while (root.lastSubmittedUserMessageForTesting() != "STEER A: promote me." &&
        Clock.currTime < promoteDeadline)
    {
        root.tickTree(0.02);
        Thread.sleep(10.msecs);
    }
    assert(root.lastSubmittedUserMessageForTesting() == "STEER A: promote me.",
        "the promoted prompt did not open the next turn");
    const promoted = indexOf("STEER A: promote me.");
    assert(promoted >= 0, "the promoted prompt is missing from the transcript");
    assert(root.queuedGuidanceCountForTesting() == 1,
        "later guidance was not kept for the new turn");
    assert(root.consumeGuidanceForTesting(), "kept guidance could not be applied");
    const later = indexOf("STEER B: typed later.");
    assert(later > promoted,
        "typed order was inverted after the promotion: promoted=" ~
        to!string(promoted) ~ " later=" ~ to!string(later));
    root.stopActiveTurnForTesting();

    // 4. Promoted follow-up: same rule when the promoted entry is a follow-up.
    // Pending guidance cannot be drained ahead of the prompt that now opens
    // the next turn; it stays queued for that turn.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["Keep working."]);
    root.startTurnClockForTesting();
    root.queueGuidanceForTesting("STEER C: applies to the next turn.");
    root.queueFollowUpForTesting("FOLLOW D: promoted.");
    root.projectTranscriptForTesting();
    assert(root.queuedPromptBubbleCountForTesting() == 2,
        "both pending prompts must be visible before the follow-up promotion");
    assert(root.clickQueuedPromptActionForTesting(1),
        "the Send now action on the follow-up did not fire");
    assert(indexOf("STEER C: applies to the next turn.") == -1 &&
        root.queuedGuidanceCountForTesting() == 1,
        "guidance was drained ahead of the promoted follow-up");

    root.cancelStreamForTesting();
    const followDeadline = Clock.currTime + 2.seconds;
    while (root.lastSubmittedUserMessageForTesting() != "FOLLOW D: promoted." &&
        Clock.currTime < followDeadline)
    {
        root.tickTree(0.02);
        Thread.sleep(10.msecs);
    }
    assert(root.lastSubmittedUserMessageForTesting() == "FOLLOW D: promoted.",
        "the promoted follow-up did not open the next turn");
    const followPromoted = indexOf("FOLLOW D: promoted.");
    assert(followPromoted >= 0);
    assert(root.consumeGuidanceForTesting(), "kept guidance could not be applied");
    const followLater = indexOf("STEER C: applies to the next turn.");
    assert(followLater > followPromoted,
        "typed order was inverted after the follow-up promotion: promoted=" ~
        to!string(followPromoted) ~ " guidance=" ~ to!string(followLater));
    root.stopActiveTurnForTesting();

    writeln("PASS next-turn messages wait through output/audit recovery; explicit promotions preserve pending guidance order");
    return 0;
}
