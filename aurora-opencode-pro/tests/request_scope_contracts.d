module request_scope_contracts;

import auroraopencode.core;
import auroraopencode.taskflow;
import auroraopencode.taskcontinuation;
import auroraopencode.requestintent;
import auroraopencode.systemprompt : renderSystemPrompt, SystemPromptContext;
import auroraopencode.contextpolicy : durableTaskPrompt, latestActualUserRequest;
import auroraopencode.taskpolicy : requiredEvidence;
import auroraopencode.turnpolicy;
import std.conv : to;
import std.stdio : writeln;
import std.string : indexOf;

void request(ref ChatSession s, string text)
{
    ChatMessage m; m.id = "request-" ~ to!string(s.messages.length);
    m.parentId = s.activeLeafId; m.role = "user"; m.content = text;
    s.messages ~= m; s.activeLeafId = m.id;
    acceptTaskRequest(s, text, m.id);
}

int main()
{
    // Reduced from the real trading/fullscreen chat, retaining the conflicting
    // ownership and acceptance rather than unrelated private tool output.
    ChatSession s;
    request(s, "Ensure 1 on 1 exactness to mockup");
    s.objective = "Make the production trading panel match the standalone mockup with a fresh render";
    s.contract.id = s.contract.startMessageId = "request-0";
    s.contract.intent = s.contract.currentIntent = "implementation";
    s.contract.requestedOutcome = "Ensure 1 on 1 exactness to mockup";
    s.contract.constraints = ["1:1 mockup; trade_scrap and trade_all_items regressions"];
    s.taskSteps = [TaskStep("Match the production panel 1:1 to the mockup with custom rows and fresh evidence", "in_progress", "exact", "edit")];
    s.goal = "Ensure 1 on 1 exactness to mockup"; s.goalStatus = "paused";
    s.contract.goal = s.goal;
    s.contract.contextRevision = 1;
    s.turnStatus = "completed"; s.verificationStatus = "required";
    const old = activeTaskStateJson(s);
    request(s, "Fix fullscreen switching immediately, globally across the running world and map selector.");
    writeln("Fullscreen request objective: ", s.objective);
    writeln("Inherited checklist rows: ", s.taskSteps.length);
    writeln("Inherited verification categories: ", requiredEvidence(s));
    assert(s.objective == s.messages[$-1].content && !s.taskSteps.length,
        "A new action inherited the paused trading task");
    assert(s.taskArchive.length == 1 && s.taskArchive[0] == old,
        "Suspending old work must preserve its exact recoverable state");
    assert(requiredEvidence(s) == ["tests"], "Old mockup categories contaminated the fullscreen repair");
    assert(s.goalStatus == "paused", "New work resumed the paused goal");
    auto context = durableTaskPrompt(s, true);
    assert(context.indexOf("Background") >= 0 && context.indexOf("mockup") >= 0,
        "Compaction lost the background work needed to interpret later references");
    assert(taskContinuation(s, true).action == TaskContinuationAction.continueWork,
        "The rewrite stopped enforcing useful action on the current request");
    const current = s.contract.id;
    request(s, "Why is it still not switching immediately?");
    assert(s.contract.id == current && s.contract.currentIntent == "diagnosis");
    assert(taskContinuation(s, true).action == TaskContinuationAction.continueWork,
        "A why-question settled instead of investigating and resolving the failure");
    request(s, "continue");
    assert(s.contract.id == current && taskContinuation(s, true).action != TaskContinuationAction.settle);
    ChatSession restored; restoreActiveTaskState(restored, activeTaskStateJson(s));
    assert(restored.contract == s.contract && restored.objective == s.objective);
    s.taskStatus = "completed"; s.taskSteps = null; s.verificationStatus = "passed";
    request(s, "continue");
    assert(s.contract.id == current && s.contract.currentIntent == "conversation",
        "Continue resurrected an arbitrary unfinished archived task");
    request(s, "Thanks");
    assert(taskContinuation(s, true).action == TaskContinuationAction.settle);

    // Recovery, plan-review and goal guidance are control state for the running
    // turn. They may be appended as user-role messages, but they must not
    // become a new objective or replace the latest human request.
    ChatSession recovering;
    request(recovering, "Implement the parser fix and verify it.");
    const recoveringId = recovering.contract.id;
    const recoveringObjective = recovering.objective;
    acceptTaskRequest(recovering,
        "Execution recovery did not resolve the recorded outcome. Verify the reported behavior on the current deliverable and actual execution path.",
        "control-recovery");
    assert(recovering.contract.id == recoveringId && recovering.objective == recoveringObjective,
        "An execution-recovery instruction became a new task");
    acceptTaskRequest(recovering,
        "Plan review reminder: {\"phase\":0,\"results\":5}",
        "control-review");
    assert(recovering.contract.id == recoveringId && recovering.objective == recoveringObjective,
        "A plan-review reminder became a new task");
    recovering.queuedGuidance ~= "The user updated the persistent goal:\nPublish the parser fix";
    assert(latestActualUserRequest(recovering) == "Implement the parser fix and verify it.",
        "Queued goal control guidance replaced the latest actual user request");
    import auroraopencode.worktracking : readPlanText;
    assert(readPlanText(s, `{"task_id":"request-0","view":"details"}`).indexOf("exact") >= 0);
    import auroraopencode.goalmutation : restoreGoalTask;
    restoreGoalTask(s);
    assert(s.contract.goal == s.goal && s.taskSteps.length == 1 && s.taskSteps[0].id == "exact",
        "Explicit goal resume failed to restore its own archived work");

    ChatSession goal;
    request(goal, "Build the billing package, preserving its API and refund rules.");
    goal.goal = goal.objective; goal.goalStatus = "active";
    goal.contract.constraints = ["Refunds use the original UTC month"];
    goal.taskSteps = [TaskStep("Deliver invoices", "pending", "invoice")];
    const goalId = goal.contract.id;
    request(goal, "Change IDs to be unique per account and add CSV; preserve the original goal.");
    assert(goal.contract.id == goalId && goal.taskSteps.length == 1 && goal.contract.constraints.length == 1,
        "A requirement change discarded the active long-horizon goal");
    goal.taskStatus = "waiting_input";
    request(goal, "The customer rate is 0.0175.");
    assert(goal.contract.id == goalId && goal.taskStatus == "active");

    // A completed standing goal must not turn an actionable project command into
    // an explanation. "do what's asked" reactivates the goal and keeps working.
    ChatSession completed;
    request(completed, "Implement the Lite session view.");
    completed.goal = "complete everything and ensure no limitations. Always look at what's next.";
    completed.goalStatus = "completed";
    completed.contract.goal = completed.goal;
    completed.taskStatus = "completed";
    completed.verificationStatus = "passed";
    completed.taskSteps = [TaskStep("Session view", "completed", "view", "edit", "", [])];
    request(completed, "do what's asked");
    assert(completed.goalStatus == "active",
        "a project command did not reactivate the completed goal");
    assert(completed.contract.currentIntent != "conversation" &&
        completed.taskStatus == "active",
        "a project command after a completed goal became an explanation");

    // A status question must not become a new implementation task whose
    // objective is the question itself.
    ChatSession status;
    request(status, "Implement the panel drag fix.");
    const statusObjective = status.objective;
    request(status, "so is all done and complete?");
    assert(status.objective == statusObjective &&
        status.contract.currentIntent == "clarification",
        "a status question replaced the task objective");

    // Corrections and failure reports continue the work, including after a
    // completed turn with a passing check, and invalidate that passing check.
    ChatSession corrective;
    request(corrective, "Fix the second panel drag.");
    corrective.taskStatus = "completed";
    corrective.verificationStatus = "passed";
    const correctiveObjective = corrective.objective;
    request(corrective, "you are not fixing what was asked");
    assert(corrective.objective == correctiveObjective &&
        corrective.contract.currentIntent == "continuation" &&
        corrective.taskStatus == "active" &&
        corrective.verificationStatus == "required",
        "a correction did not resume and invalidate the completed work");
    corrective.taskStatus = "active";
    corrective.verificationStatus = "passed";
    request(corrective, "I said second time dragging of panel");
    assert(corrective.contract.currentIntent == "continuation" &&
        corrective.taskStatus == "active" &&
        corrective.verificationStatus == "required",
        "a terse clarification stopped the work");
    // A suffix fragment continues the correction it belongs to instead of
    // becoming the whole current request.
    corrective.taskStatus = "completed";
    corrective.verificationStatus = "passed";
    request(corrective, "at all");
    assert(corrective.contract.currentIntent == "continuation" &&
        corrective.taskStatus == "active" &&
        corrective.verificationStatus == "required",
        "a suffix fragment replaced the correction");
    assert(latestActualUserRequest(corrective) ==
        "I said second time dragging of panel\nat all",
        "a suffix fragment hid the correction it continues");

    assert(requestIntent("so is all done and complete?") == RequestIntent.clarification);
    assert(requestIntent("I said second time dragging of panel") == RequestIntent.continuation);
    assert(requestIntent("you are not fixing what was asked") == RequestIntent.continuation);
    assert(requestIntent("check latest messages and you will see that it keeps failing too") ==
        RequestIntent.continuation);
    assert(requestIntent("so why you are not doing anythign about it") == RequestIntent.continuation);
    assert(requestIntent("Why is it still not switching immediately?") == RequestIntent.diagnosis,
        "a genuine why-question must remain a diagnosis");
    assert(requestIntent("Can you complete it?") == RequestIntent.implementation);
    assert(requestIntent("So how will we progress, i do not see live notepad changed") ==
        RequestIntent.continuation,
        "visibility/progress feedback must continue the active work, not ask for another command");
    assert(requestIntent("I do not see the live notepad changed") == RequestIntent.continuation);
    assert(requestIntent("still looks the same, nothing changed in the app") == RequestIntent.continuation);
    assert(requestIntent("why are you waiting on me to do things") == RequestIntent.continuation);
    assert(requestIntent("I constantly have to tell you to do the thing I expect you to do.") ==
        RequestIntent.continuation);
    assert(requestIntent("Why is it still not switching immediately?") == RequestIntent.diagnosis,
        "a genuine why-question must remain diagnosis");
    assert(requestIntent("Why don't I see the live notepad changed?") != RequestIntent.continuation,
        "a genuine diagnostic question must not silently resume action");

    ChatSession progressFeedback;
    request(progressFeedback, "Rework the Live Notepad visual theme.");
    const progressObjective = progressFeedback.objective;
    progressFeedback.taskStatus = "completed";
    progressFeedback.verificationStatus = "passed";
    request(progressFeedback, "So how will we progress, i do not see live notepad changed");
    assert(progressFeedback.objective == progressObjective &&
        progressFeedback.contract.currentIntent == "continuation" &&
        progressFeedback.taskStatus == "active" &&
        progressFeedback.verificationStatus == "required",
        "visibility feedback on completed work did not resume it and invalidate stale verification");

    const prompt = renderSystemPrompt(SystemPromptContext.init);
    assert(prompt.indexOf("Treat the user's report that requested work is missing, unchanged, invisible, wrong, or not progressing as corrective action") >= 0,
        "system prompt lost corrective-action intent guidance");
    assert(prompt.indexOf("do not hand routine technical steps to the user") >= 0,
        "system prompt allows offloading routine work to the user");
    assert(prompt.indexOf("complete all feasible steps") >= 0,
        "system prompt lacks feasible-progress guidance for blocked optional paths");

    writeln("PASS current-request ownership; exact background preservation; pause, explanation, resume, restart, completed-continue, casual reply and active-goal amendment");
    return 0;
}
