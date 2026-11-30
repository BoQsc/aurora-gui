module composer_turn_queue_contracts;

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core;
import auroraopencode.logging : setLogDirectory, flushLogs;
import core.thread : Thread;
import core.sync.semaphore : Semaphore;
import core.time : MonoTime, msecs, seconds;
import std.file : getcwd, mkdirRecurse, readText;
import std.json : parseJSON;
import std.path : buildPath;
import std.stdio : writeln;
import std.string : indexOf;

Widget find(Widget widget, string id)
{
    if (widget.id() == id) return widget;
    foreach (child; widget.children()) if (auto result = find(child, id)) return result;
    return null;
}

int main()
{
    const state = buildPath(getcwd(), "composer-turn-queue-state"); mkdirRecurse(state);
    setOpencodeStateDirectoryForTesting(state); setLogDirectory(buildPath(state, "logs"));
    scope (exit) flushLogs();
    Settings settings; settings.baseUrl = "http://127.0.0.1:9"; settings.apiKey = "fixture";
    settings.model = "fixture"; settings.quickTitle = false;
    saveSettings(settings);
    WindowOptions options; options.width = 1100; options.height = 780; options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window); root.isolateClipboardForTesting(true); window.setRoot(root);
    scope (exit) root.shutdownClient();
    auto driver = new UiTestDriver(window);
    void pump() { window.onNativeTick(0.02); root.projectTranscriptForTesting(); assert(driver.paint()); }
    const ready = MonoTime.currTime + 8.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < ready) { pump(); Thread.sleep(5.msecs); }
    assert(!root.startupPendingForTesting()); root.pauseToolContinuationForTesting();
    root.newChatForTesting(); root.addConversationForTesting(["user"], ["Implement and verify the parser."]);
    root.setTaskStateForTesting("Implement and verify the parser.", "active", "not_required");
    root.setGoalForTesting("Deliver the parser and its checks", "active");
    root.applyPlanForTesting(`{"plan":[{"step":"Implement parser","status":"in_progress"},{"step":"Verify parser","status":"pending"}]}`);
    const objective = root.taskObjectiveForTesting();
    const session = root.currentSessionForTesting();
    root.startTurnClockForTesting(); root.beginStreamForTesting(); pump();

    root.setInputForTesting("Say NEXT_ONE.");
    assert(root.sendButtonTextForTesting() == "Queue", "Typing during a turn still exposes Stop as the submission button");
    auto input = find(root, "oc-input"); assert(input !is null); input.requestFocus();
    driver.pressKey(Key.enter); pump();
    assert(root.turnBusyForTesting() && root.queuedFollowUpCountForTesting() == 1 && root.queuedGuidanceCountForTesting() == 0);
    assert(root.inputTextForTesting().length == 0 && root.sendButtonTextForTesting() == "Stop");
    assert(root.lastSubmittedUserMessageForTesting() == "Implement and verify the parser.", "Enter injected the queued message into current work");

    root.setInputForTesting("Research the follow-up after the parser finishes.");
    root.clickSendButtonForTesting(); pump();
    assert(root.turnBusyForTesting() && root.queuedFollowUpCountForTesting() == 2 && root.queuedGuidanceCountForTesting() == 0,
        "The send button interrupted or steered current work");
    root.setInputForTesting("Review the follow-up after that."); root.queueComposerForTesting(); pump();
    root.setInputForTesting("/btw Explain the result later."); root.sendForTesting(); pump();
    assert(root.currentSessionForTesting() == session && root.queuedFollowUpCountForTesting() == 4,
        "An ongoing-chat message bypassed the next-turn queue");
    assert(root.queuedGuidanceCountForTesting() == 0 && root.taskObjectiveForTesting() == objective &&
        root.goalStatusForTesting() == "active" && root.verificationStatusForTesting() == "not_required",
        "Queuing changed the active task, goal or verification requirements");
    assert(root.queuedPromptBubbleTextForTesting(0) == "Say NEXT_ONE." &&
        root.queuedPromptBubbleTextForTesting(1).indexOf("Research the follow-up") == 0 &&
        root.queuedPromptBubbleTextForTesting(2).indexOf("Review the follow-up") == 0 &&
        root.queuedPromptBubbleTextForTesting(3).indexOf("/btw Explain") == 0,
        "The pending messages are out of submission order");
    writeln("PASS real Enter, send-button, Alt+Enter and questions queue a separate turn without changing active work");

    foreach (reply; ["The parser source is inspected.", "Implementation is in progress; checks remain."])
    {
        root.addConversationForTesting(["assistant"], [reply]);
        assert(root.completionWouldContinueForTesting(), "Pending work acquired a premature turn boundary");
        root.settleTaskAfterDoneForTesting();
        assert(root.turnBusyForTesting() && root.queuedFollowUpCountForTesting() == 4 && root.queuedGuidanceCountForTesting() == 0);
        assert(root.lastSubmittedUserMessageForTesting() == "Implement and verify the parser.",
            "An intermediate assistant message consumed the next-turn queue");
    }
    assert(root.clickQueuedPromptEditForTesting(2));
    root.setInputForTesting("Review the updated follow-up after that."); root.sendForTesting(); pump();
    assert(root.queuedFollowUpCountForTesting() == 4 && root.queuedGuidanceCountForTesting() == 0,
        "Editing and resending a queued message became steering");
    assert(root.queuedPromptBubbleTextForTesting(3).indexOf("Review the updated") == 0);
    writeln("PASS queued messages survive intermediate replies and automatic continuations; edits rejoin the next-turn queue");

    root.applyPlanForTesting(`{"plan":[{"step":"Implement parser","status":"completed"},{"step":"Verify parser","status":"completed"}]}`);
    root.appendOwnedToolResultForTesting("implementation", "edit", "Applied the implementation.", "{}", 1, 0, "+implemented");
    root.setTaskStateForTesting(objective, "completed", "passed");
    root.setGoalForTesting("Deliver the parser and its checks", "completed");
    root.injectToolResultForTesting("verify","Checked",false,"{}",0,0,"",null,"verify:tests");
    import auroraopencode.core : ChatSession;
    import auroraopencode.conversationcodec : decodeSessionMetadata;
    import task_delivery_support : deliveryAssessment;
    ChatSession assessed; decodeSessionMetadata(parseJSON(root.sessionMetadataJsonForTesting(root.currentSessionForTesting())), assessed);
    root.injectToolResultForTesting("task", "Delivered", false, deliveryAssessment(assessed,"implementation").toString());
    assert(root.lastToolResultForTesting().indexOf("requires")<0,root.lastToolResultForTesting());
    root.addConversationForTesting(["assistant"], ["The implementation and checks are complete."]);
    assert(!root.completionWouldContinueForTesting(), "The completed task did not reach its terminal boundary");
    // Replay the previously intermittent ordering: the promoted queued turn
    // has entered its durable callback but has not started the transport.
    auto entered=new Semaphore(), release=new Semaphore();
    bool released;
    scope(exit) if(!released) release.notify();
    root.beforeProviderStartForTesting(delegate(){entered.notify();release.wait();});
    root.settleTaskAfterDoneForTesting();
    assert(entered.wait(5.seconds),"The queued turn did not reach provider admission");
    assert(root.lastSubmittedUserMessageForTesting() == "Say NEXT_ONE." && root.queuedFollowUpCountForTesting() == 3 &&
        root.turnBusyForTesting(), "The first queued turn did not start automatically after the complete turn ended");
    root.setInputForTesting(""); root.clickSendButtonForTesting();
    assert(!root.turnBusyForTesting() && root.queuedFollowUpCountForTesting() == 3,
        "Explicit Stop failed or discarded later messages: busy=" ~ (root.turnBusyForTesting()?"yes":"no") ~
        " queue=" ~ root.queuedPromptBubbleTextForTesting(0) ~ " status=" ~ root.sendButtonTextForTesting());
    release.notify(); released=true; root.flushJournalForTesting();
    assert(!root.turnBusyForTesting() && root.queuedFollowUpCountForTesting()==3,
        "The stopped queued turn restarted after admission: " ~ root.sessionBusyDetailsForTesting(session));
    root.beforeProviderStartForTesting(null);
    root.persistForTesting();
    bool persisted;
    foreach (saved; parseJSON(readText(buildPath(state, "threads.index.json")))["sessions"].array)
        if (auto queued = "queuedFollowUps" in saved.object)
            if (queued.array.length == 3 &&
                queued.array[0].str.indexOf("Research the follow-up") == 0 &&
                queued.array[1].str.indexOf("/btw Explain") == 0 &&
                queued.array[2].str.indexOf("Review the updated") == 0) persisted = true;
    assert(persisted, "The remaining next-turn messages were not durably stored in order");
    writeln("PASS a complete turn automatically starts the first queued message; Stop and persisted FIFO messages are preserved; zero live providers");
    return 0;
}
