module continuation_button_contracts;
import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.conv : to;
import std.file : mkdirRecurse, tempDir;
import std.path : buildPath;
import std.string : indexOf;
import std.stdio : writeln;

/// The idle Send button is the explicit Continue action while recorded plan work
/// remains, and a finished answer needs no Continue action. This must not depend
/// on a provider or on the turn being interrupted.
int main()
{
    const state = buildPath(tempDir(),
        "continuation-button-" ~ to!string(MonoTime.currTime.ticks));
    mkdirRecurse(state);
    setOpencodeStateDirectoryForTesting(state);
    Settings settings;
    settings.baseUrl = "http://127.0.0.1:9";
    settings.apiKey = "fixture";
    settings.model = "continuation-fixture";
    settings.quickTitle = false;
    settings.workspace = state;
    settings.autoGoalFromFirstMessage = false;
    saveSettings(settings);
    WindowOptions options;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window);
    window.setRoot(root);
    scope(exit) { root.shutdownClient(); window.close(); }
    const ready = MonoTime.currTime + 5.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < ready)
    {
        window.onNativeTick(0.02);
        Thread.sleep(5.msecs);
    }
    assert(!root.startupPendingForTesting());

    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["What does the pending plan mean?", "Partial work is done."]);
    root.setTaskStateForTesting("Implement the fixture plan", "active", "not_required");
    root.applyPlanForTesting(`{"plan":[{"step":"First outcome","status":"in_progress"}]}`);
    const sessionIndex = root.currentSessionForTesting();
    // Settle through the same done-event path that builds the reply pill.
    root.completeTurnInSessionForTesting(sessionIndex);
    window.onNativeTick(0.02);
    assert(root.turnStatusForTesting() == "completed");
    // A recorded outcome left open is unfinished work of this task, so the idle
    // Send button offers Continue instead of parking silently.
    assert(root.taskStatusForTesting() == "active",
        "Open recorded plan work was recorded as finished");
    assert(root.sendButtonTextForTesting() == "Continue",
        "The idle Send button did not offer Continue for unfinished plan work");
    assert(root.sendEnabledForTesting(),
        "Continue was visible but the Send button stayed disabled");
    assert(root.lastAssistantBubbleSecondaryActionForTesting() == "Continue",
        "The transcript's reply pill did not offer Continue for unfinished plan work");
    const before = root.sessionMessageCountForTesting(sessionIndex);
    root.clickSendButtonForTesting();
    assert(root.sessionMessageCountForTesting(sessionIndex) > before,
        "Clicking Continue did not append a continuation turn");
    const continuation = root.messageContentForTesting(before);
    assert(continuation.indexOf("Continuation request: resume the current task") >= 0,
        continuation);

    // A completed plan has nothing left to resume, so the finished answer needs
    // no Continue action.
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["What does the finished plan mean?", "The outcome is delivered."]);
    root.setTaskStateForTesting("Implement the fixture plan", "active", "not_required");
    root.applyPlanForTesting(`{"plan":[{"step":"First outcome","status":"completed"}]}`);
    const finishedIndex = root.currentSessionForTesting();
    root.completeTurnInSessionForTesting(finishedIndex);
    window.onNativeTick(0.02);
    assert(root.turnStatusForTesting() == "completed");
    assert(root.taskStatusForTesting() == "completed" &&
        root.sendButtonTextForTesting() != "Continue",
        "A finished plan required Continue after the answer finished");
    // A paused goal whose turn was interrupted still offers the explicit
    // Continue control, and pressing it must resume the cut-short turn while
    // leaving the goal paused (the rebuild-resume contract). Offering Continue
    // that silently refuses the click was the reported "unable to press
    // continue" in a paused-goal conversation.
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["Finish the cached investigation.", "Partial work is done."]);
    const pausedIndex = root.currentSessionForTesting();
    root.setGoalForTesting("Finish the cached investigation.", "paused");
    root.setTaskStateForTesting("Finish the cached investigation.", "active",
        "required");
    root.applyPlanForTesting(
        `{"plan":[{"step":"Finish the remaining checks","status":"in_progress"}]}`);
    root.setSessionTurnStatusForTesting(pausedIndex, "interrupted");
    // Rebuild the transcript after the state changed so the reply pill is
    // recomputed from the same path the restored conversation uses.
    root.setMessageTimeForTesting(1, "21:25");
    window.onNativeTick(0.02);
    assert(root.sessionCanContinueForTesting(),
        "An interrupted turn with a paused goal lost its Continue affordance");
    assert(root.sendButtonTextForTesting() == "Continue",
        "The idle Send button did not offer Continue for the interrupted turn");
    assert(root.lastAssistantBubbleSecondaryActionForTesting() == "Continue",
        "The reply pill did not offer Continue for the interrupted turn");
    const pausedBefore = root.sessionMessageCountForTesting(pausedIndex);
    root.clickSendButtonForTesting();
    assert(root.sessionMessageCountForTesting(pausedIndex) > pausedBefore,
        "Pressing Continue did not resume the interrupted turn of a paused goal");
    assert(root.messageContentForTesting(pausedBefore)
            .indexOf("Continuation request: resume the current task") >= 0,
        "Continue did not append the state-aware continuation instruction");
    assert(root.goalStatusForTesting() == "paused",
        "Continuing the interrupted turn resurrected the paused goal");
    writeln("PASS an interrupted turn with a paused goal offers and accepts Continue");

    writeln("PASS recorded plan work offers Continue; a finished answer needs none");
    return 0;
}
