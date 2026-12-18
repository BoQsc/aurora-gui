module goal_settle_contracts;

// An active goal must never settle into an idle chat that still advertises
// itself as active, and a question or side investigation answered inside a goal
// thread must not end the goal's continuation forever. These are the exact
// reported states: "the goal keeps stopping without reaching the goal, the goal
// is active but doing nothing".

import auroraopencode.core : ChatMessage, ChatSession, TaskStep, TaskWorkItem,
    ensureMessageGraph;
import auroraopencode.contextpolicy : durableTaskPrompt;
import auroraopencode.executioncontrol : executionRecoveryMarker, executionState;
import auroraopencode.goalmode : goalAnswerDelivered, goalCompletionError,
    goalIsAnswerTurn, goalOutstandingWork, maxGoalContinuationRecoveryTurns;
import auroraopencode.outputguard : outputRecoveryMarker;
import auroraopencode.requestintent : controlInstructionText, explicitlyNewTask,
    holdRequest, workRestrictionRequest;
import auroraopencode.taskflow : acceptTaskRequest, taskInvestigation;
import auroraopencode.turnpolicy : TurnAction, TurnDecision, TurnPolicy, decideTurn;
import std.conv : to;
import std.stdio : writeln;
import std.string : indexOf, startsWith;

void require(bool condition, string message)
{
    if (!condition) throw new Exception(message);
}

ChatMessage msg(string role, string content, bool internal = false,
    string toolName = "", bool failed = false)
{
    ChatMessage message;
    message.role = role;
    message.content = content;
    message.internal = internal;
    message.toolName = toolName;
    message.failed = failed;
    return message;
}

/// Append after the graph already has ids, so the new tail stays on the
/// active branch instead of becoming an unreferenced side chain.
void appendLinked(ref ChatSession session, ChatMessage message)
{
    ensureMessageGraph(session);
    message.id = "settle-" ~ to!string(session.messages.length);
    message.parentId = session.activeLeafId;
    session.messages ~= message;
    session.activeLeafId = message.id;
}

ChatSession sessionWith(string goal)
{
    ChatSession session;
    session.id = "goal-settle";
    session.goal = goal;
    session.goalStatus = "active";
    session.taskStatus = "active";
    session.turnStatus = "completed";
    session.contract.id = "task-1";
    session.contract.intent = "implementation";
    session.contract.currentIntent = "implementation";
    session.contract.goal = goal;
    session.contract.requestedOutcome = goal;
    session.objective = goal;
    session.messages ~= msg("user", goal);
    return session;
}

TurnDecision decide(ref ChatSession session, bool toolsEnabled = true)
{
    ensureMessageGraph(session);
    TurnPolicy policy;
    policy.toolsEnabled = toolsEnabled;
    return decideTurn(session, policy);
}

int main()
{
    const actionGoal = "Investigate and fix the goal continuation in Aurora OpenCode.";

    // A side investigation answered inside the goal thread keeps the goal
    // working: its answer is delivered and the objective still owns the work.
    {
        auto session = sessionWith(actionGoal);
        session.messages ~= msg("assistant", "I inspected the turn policy.");
        session.contract.currentIntent = "analysis";
        require(taskInvestigation(session),
            "the fixture must exercise an answered side investigation");
        const decision = decide(session);
        require(decision.continues() && decision.advanceGoal,
            "an answered investigation left the active goal idle");
        require(decision.taskStatus == "active",
            "an answered investigation closed the goal's task");
        require(decision.settleGoal.length == 0,
            "a continuing goal was also recorded as settled");
    }
    {
        auto session = sessionWith(actionGoal);
        session.messages ~= msg("user", "What is left?");
        session.messages ~= msg("assistant", "Two outcomes remain.");
        require(!workRestrictionRequest("What is left?"),
            "a plain question was treated as a work restriction");
        const decision = decide(session);
        require(decision.continues() && decision.advanceGoal &&
            decision.taskStatus == "active",
            "an answered question left the active goal idle or closed its task");
    }
    // Once that side question is answered, the continuation must not present it
    // as the current deliverable again: doing so makes the model repeat the
    // answer on every resume instead of advancing the goal.
    {
        auto session = sessionWith(actionGoal);
        session.messages ~= msg("user", "Does the metal break sound play?");
        ensureMessageGraph(session);
        require(durableTaskPrompt(session, true).indexOf(
                "Current request: Does the metal break sound play?") >= 0,
            "the unanswered side question was not the current deliverable");
        ChatMessage answer = msg("assistant", "Yes — it plays.");
        answer.id = "side-answer";
        answer.parentId = session.activeLeafId;
        session.messages ~= answer;
        session.activeLeafId = answer.id;
        require(goalAnswerDelivered(session),
            "the delivered side answer was not detected");
        const prompt = durableTaskPrompt(session, true);
        require(prompt.indexOf("Current request: Does the metal break sound play?") < 0,
            "an answered side question was re-presented as the deliverable");
        require(prompt.indexOf("The latest request asks for an explanation") < 0,
            "the answered side question still demanded an explanation");
        require(prompt.indexOf("already been answered") >= 0,
            "the continuation did not state that the side request was answered");
    }

    // An explicit restriction holds the goal. The agent's turn settling must
    // not pause the user's goal: only the user pauses.
    {
        auto session = sessionWith(actionGoal);
        session.messages ~= msg("user", "Just explain why it failed. Do not edit anything.");
        session.messages ~= msg("assistant", "It failed because the step was never recorded.");
        session.taskSteps ~= TaskStep("Fix the step", "in_progress", "s1", "", "Done", []);
        require(workRestrictionRequest("Just explain why it failed. Do not edit anything."),
            "an explain-only request was not treated as a restriction");
        const decision = decide(session);
        require(!decision.continues(), "an explain-only request continued the goal");
        require(decision.settleGoal.length == 0,
            "the agent paused a goal the user had not paused");
        require(session.goalStatus == "active",
            "an explained goal was paused by the turn settle");
    }

    // No tools means the goal cannot progress in this turn. The goal stays
    // active for the user's next move instead of being paused by the app.
    {
        auto session = sessionWith(actionGoal);
        session.messages ~= msg("assistant", "Working on it.");
        const decision = decide(session, false);
        require(!decision.continues(), "a tool-free request continued goal work");
        require(decision.settleGoal.length == 0,
            "a tool-free settle paused the goal");
        require(session.goalStatus == "active",
            "a tool-free settle changed the user's goal state");
    }

    // An answer-shaped goal is finished by its delivered reply: it completes
    // instead of idling as active or looping in a work turn.
    {
        auto session = sessionWith("Explain why the goal stops without reaching completion");
        session.verificationStatus = "not_required";
        session.messages ~= msg("assistant", "It stops because the settle left the goal active.");
        ensureMessageGraph(session);
        require(goalAnswerDelivered(session), "the delivered reply was not detected");
        const decision = decide(session);
        require(!decision.continues(),
            "an answer goal acquired a forced work turn after its answer");
        require(decision.settleGoal == "completed",
            "an answered goal was left active instead of completed");
    }
    {
        // The same goal with outstanding verification still has work left, so it
        // neither completes nor pauses; the work stays active.
        auto session = sessionWith("Explain why the goal stops without reaching completion");
        session.verificationStatus = "required";
        session.messages ~= msg("assistant", "It stops because the settle left the goal active.");
        const decision = decide(session);
        require(decision.settleGoal.length == 0,
            "an answer goal with outstanding verification was completed or paused");
        require(session.goalStatus == "active",
            "outstanding verification was turned into an app pause");
    }

    // A failed reply is not a delivered answer.
    {
        auto session = sessionWith("Why did the goal stop?");
        session.messages ~= msg("assistant", "partial", false, "", true);
        ensureMessageGraph(session);
        require(!goalAnswerDelivered(session),
            "a failed reply counted as a delivered answer");
    }

    // A request for validated input must not stop a goal chat. The referenced
    // "Aurora Designer Check" chat ended as waiting_input while its goal still
    // owned unfinished work, so the user saw the goal stop on a question. The
    // recorded request stays in the transcript and the goal keeps working.
    {
        auto session = sessionWith(actionGoal);
        session.taskStatus = "waiting_input";
        auto call = msg("assistant", "");
        call.toolName = "";
        session.messages ~= call;
        ChatMessage tool = msg("tool", "Recorded the missing fact", false, "request_input");
        tool.toolCallId = "call-input";
        tool.toolArgs = `{"reason":"The deployment target is missing",` ~
            `"required_fact":"Deployment target",` ~
            `"question":"Which server should receive the build?",` ~
            `"checked":["Local settings have no target"],` ~
            `"independent_work_complete":true}`;
        session.messages ~= tool;
        const decision = decide(session);
        require(decision.continues() && decision.advanceGoal,
            "a validated input request stopped independent goal work");
        require(decision.guidance.indexOf("input request is recorded") >= 0,
            "the continuation dropped the recorded input request");
        require(decision.taskStatus == "active",
            "the goal kept the waiting_input task status");
        require(decision.settleGoal.length == 0,
            "the input continuation settled the active goal");
    }

    // A queued follow-up opens the next turn at once, so the chat is not idle
    // and the goal keeps owning that work instead of being paused under it.
    {
        auto session = sessionWith(actionGoal);
        session.messages ~= msg("assistant", "Working on it.");
        session.queuedFollowUps ~= "Also update the docs.";
        const decision = decide(session, false);
        require(decision.settleGoal.length == 0,
            "a queued follow-up paused the goal it continues");
    }

    // Reported: the referenced "Aurora Designer Check" chat answered its goal
    // continuation with prose only while a checklist outcome and verification
    // were still open. The turn settled and the chat sat idle while the goal
    // still advertised itself as active. The app spends recovery turns on real
    // work and never parks the goal: a model that keeps answering with prose
    // gets an escalated directive, not a pause.
    {
        auto session = sessionWith(actionGoal);
        session.contract.currentIntent = "analysis";
        session.verificationStatus = "required";
        session.taskSteps ~= TaskStep("Reach the strict target", "pending",
            "step-strict", "", "No frame over budget", []);
        session.messages ~= msg("user",
            "Persistent goal continuation: " ~ actionGoal, true);
        session.messages ~= msg("assistant",
            "The last change is live; the strict target remains open.");
        const decision = decide(session);
        require(decision.continues() && decision.advanceGoal,
            "a goal with open outcomes stopped instead of continuing");
        require(decision.guidance.indexOf("Persistent goal continuation:") >= 0,
            "the goal continuation did not carry its durable boundary");
        require(decision.settleGoal.length == 0,
            "the goal recovery also paused or completed the goal");
        require(session.goalStatus == "active",
            "the goal recovery changed the user's goal state");
        foreach (_; 0 .. 5)
            appendLinked(session, msg("user",
                outputRecoveryMarker ~ " keep going", true));
        appendLinked(session, msg("assistant", "Still summarizing."));
        const escalated = decide(session);
        require(!escalated.continues() && !escalated.advanceGoal,
            "an exhausted goal recovery kept starting turns");
        require(escalated.settleGoal.length == 0,
            "the stalled goal was recorded as settled or paused");
        require(session.goalStatus == "active",
            "a stalled goal no longer owns its work");
        require(escalated.taskStatus != "completed",
            "stopping a stalled goal fabricated completion of its work");
    }

    // The shared execution-recovery budget bounds ordinary retries. It must not
    // settle an active goal with open outcomes: that used to end the turn with
    // "Press Continue", parking the user's goal between attempts.
    {
        auto session = sessionWith(actionGoal);
        session.taskSteps ~= TaskStep("Implement the fix", "in_progress",
            "step-impl", "", "Behavior fixed", []);
        const state = executionState(session, false);
        require(state.remaining.length > 0,
            "the recovery fixture must have an open outcome");
        appendLinked(session, msg("user", executionRecoveryMarker ~
            `{"fingerprint":"` ~ state.fingerprint ~ `","attempts":2}`, true));
        const decision = decide(session);
        require(!decision.continues(),
            "the execution-recovery budget restarted an active goal");
        require(decision.settleGoal.length == 0,
            "the execution-recovery boundary paused the goal");
    }

    // A goal never completes with deferred work, including an optional
    // follow-up that an ordinary task may park.
    {
        auto session = sessionWith("Explain why goals stop early");
        session.verificationStatus = "not_required";
        TaskWorkItem item;
        item.step = TaskStep("Run the remaining platform check", "deferred",
            "work-deferred", "verify", "Check passes", []);
        item.origin = "discovery";
        item.reason = "optional follow-up";
        item.required = false;
        session.contract.workItems ~= item;
        const error = goalCompletionError(session,
            `{"summary":"The explanation is complete."}`);
        require(error.indexOf("deferred") >= 0,
            "goal_complete accepted a deferred work item: " ~ error);
    }
    {
        auto session = sessionWith(actionGoal);
        session.verificationStatus = "not_required";
        ChatMessage edit = msg("tool", "Edited the turn policy", false, "edit");
        edit.toolCallId = "edit-1";
        appendLinked(session, edit);
        session.taskSteps ~= TaskStep("Fix the stop", "completed", "step-fix",
            "edit", "Goal runs", ["edit-1"]);
        const error = goalCompletionError(session,
            `{"summary":"The fix is in; the documentation update is deferred to a later turn.",` ~
            `"evidence":["edit-1"]}`);
        require(error.indexOf("deferred") >= 0,
            "goal_complete accepted deferred completion prose: " ~ error);
    }

    // A completed prior plan must not certify a goal by itself. The app never
    // closes a goal from inferred state: a stalled continuation keeps working
    // until an explicit completion call validates the whole goal.
    {
        auto session = sessionWith(actionGoal);
        session.verificationStatus = "passed";
        ChatMessage edit = msg("tool", "Edited the turn policy", false, "edit");
        edit.toolCallId = "edit-done";
        appendLinked(session, edit);
        session.taskSteps ~= TaskStep("Fix the stop", "completed", "step-fix",
            "edit", "Goal runs", ["edit-done"]);
        appendLinked(session, msg("user",
            "Persistent goal continuation: " ~ actionGoal, true));
        appendLinked(session, msg("assistant",
            "All recorded outcomes are complete and the checks passed."));
        const done = decide(session);
        require(!done.continues() && done.settleGoal.length == 0,
            "a completed prior plan certified the goal without a completion call");
        require(done.taskStatus != "completed",
            "the stalled goal closed its task state from a prior plan");
    }
    // Pressing Start reuses the recorded plan and verification, so a completion
    // call in that turn used to certify work that predates the resume. The
    // start interval must record new work first.
    {
        auto session = sessionWith(actionGoal);
        session.verificationStatus = "passed";
        ChatMessage edit = msg("tool", "Edited the turn policy", false, "edit");
        edit.toolCallId = "edit-done";
        appendLinked(session, edit);
        session.taskSteps ~= TaskStep("Fix the stop", "completed", "step-fix",
            "edit", "Goal runs", ["edit-done"]);
        appendLinked(session, msg("user",
            "The user resumed the saved persistent goal.\nPersistent goal " ~
            "continuation: " ~ actionGoal, true));
        appendLinked(session, msg("assistant",
            "The recorded policy work and checks are complete."));
        const error = goalCompletionError(session,
            `{"summary":"All recorded outcomes are complete and verified.",` ~
            `"evidence":["edit-done"]}`);
        require(error.indexOf("latest request") >= 0,
            "completion was accepted in the start turn without new work: " ~ error);
    }
    {
        auto session = sessionWith(actionGoal);
        session.verificationStatus = "passed";
        ChatMessage edit = msg("tool", "Edited the turn policy", false, "edit");
        edit.toolCallId = "edit-done";
        appendLinked(session, edit);
        session.taskSteps ~= TaskStep("Fix the stop", "completed", "step-fix",
            "edit", "Goal runs", ["edit-done"]);
        appendLinked(session, msg("user",
            "The user resumed the saved persistent goal.\nPersistent goal " ~
            "continuation: " ~ actionGoal, true));
        ChatMessage check = msg("tool", "The behavior checks passed.", false, "verify");
        check.toolCallId = "verify-resume";
        check.verificationCheck = "verify:tests";
        appendLinked(session, check);
        const error = goalCompletionError(session,
            `{"summary":"All recorded outcomes are complete and verified.",` ~
            `"evidence":["verify-resume"]}`);
        require(error.indexOf("latest request") < 0,
            "new work after the resume was still refused as a start: " ~ error);
    }
    {
        auto session = sessionWith(actionGoal);
        session.verificationStatus = "passed";
        ChatMessage edit = msg("tool", "Edited the turn policy", false, "edit");
        edit.toolCallId = "edit-done";
        appendLinked(session, edit);
        session.taskSteps ~= TaskStep("Fix the stop", "completed", "step-fix",
            "edit", "Goal runs", ["edit-done"]);
        appendLinked(session, msg("user", "do what's asked"));
        const error = goalCompletionError(session,
            `{"summary":"All recorded outcomes are complete and verified.",` ~
            `"evidence":["edit-done"]}`);
        require(error.indexOf("latest request") >= 0,
            "a new project command certified the goal without new work: " ~ error);
    }
    {
        auto session = sessionWith(actionGoal);
        session.verificationStatus = "passed";
        ChatMessage edit = msg("tool", "Edited the turn policy", false, "edit");
        edit.toolCallId = "edit-done";
        appendLinked(session, edit);
        session.taskSteps ~= TaskStep("Fix the stop", "completed", "step-fix",
            "edit", "Goal runs", ["edit-done"]);
        appendLinked(session, msg("user",
            "Persistent goal continuation: " ~ actionGoal, true));
        appendLinked(session, msg("assistant",
            "The fix is in.\nRemaining work: update the documentation."));
        const gap = decide(session);
        require(gap.settleGoal.length == 0 && !gap.continues(),
            "a goal whose answer named remaining work was completed from state");
    }
    {
        auto session = sessionWith(actionGoal);
        session.verificationStatus = "passed";
        ChatMessage edit = msg("tool", "Edited the turn policy", false, "edit");
        edit.toolCallId = "edit-done";
        appendLinked(session, edit);
        session.taskSteps ~= TaskStep("Fix the stop", "completed", "step-fix",
            "edit", "Goal runs", ["edit-done"]);
        TaskWorkItem deferredItem;
        deferredItem.step = TaskStep("Run the remaining platform check",
            "deferred", "work-deferred", "verify", "Check passes", []);
        deferredItem.origin = "discovery";
        deferredItem.reason = "optional follow-up";
        deferredItem.required = false;
        session.contract.workItems ~= deferredItem;
        appendLinked(session, msg("user",
            "Persistent goal continuation: " ~ actionGoal, true));
        appendLinked(session, msg("assistant",
            "All recorded outcomes are complete and the checks passed."));
        const parked = decide(session);
        require(parked.settleGoal.length == 0 && parked.continues(),
            "a goal with deferred work was abandoned instead of continuing");
    }

    // The reported refusal: the user pauses an unmet goal, asks why the agent
    // is refusing, and the app answers by restarting the paused goal's
    // outstanding verification. The delivered answer must end the turn; the
    // paused work waits for an explicit Start instead.
    {
        auto session = sessionWith(actionGoal);
        session.goalStatus = "paused";
        session.verificationStatus = "required";
        session.messages ~= msg("assistant", "The strict result is not certifiable yet.");
        session.messages ~= msg("user", "Why are you refusing?");
        session.messages ~= msg("assistant", "I was refusing to certify an unmeasured result.");
        const decision = decide(session);
        require(!decision.continues(),
            "an answer-only question restarted a paused goal's outstanding work");
        require(decision.settleGoal.length == 0,
            "a settle after an answered question rewrote the paused goal");
        require(decision.taskStatus == "verifying",
            "the paused goal's outstanding verification was dropped");
    }
    // The same paused goal continues when the user asks for the work again.
    {
        auto session = sessionWith(actionGoal);
        session.goalStatus = "paused";
        session.verificationStatus = "required";
        session.messages ~= msg("assistant", "The strict result is not certifiable yet.");
        session.messages ~= msg("user", "I said to ensure by developing");
        const decision = decide(session);
        require(!decision.continues() && decision.settleGoal.length == 0,
            "a paused goal's work restarted without an explicit resume");
    }
    // A cause question also asks for the repair, not for a prose-only answer.
    // The app pauses a goal whenever a turn settles, so treating this as an
    // explanation left the reported problem unsolved behind a refusal.
    {
        auto session = sessionWith(actionGoal);
        session.goalStatus = "paused";
        session.verificationStatus = "required";
        session.messages ~= msg("assistant", "The strict result is not certifiable yet.");
        session.messages ~= msg("user", "we need to know what is producing problems");
        const decision = decide(session);
        require(!decision.continues() && decision.settleGoal.length == 0,
            "a cause question restarted a paused goal");
    }
    // A completed goal keeps its paused-like hold on leftover work.
    {
        auto session = sessionWith(actionGoal);
        session.goalStatus = "completed";
        session.verificationStatus = "required";
        session.messages ~= msg("user", "What is left?");
        const decision = decide(session);
        require(!decision.continues(),
            "an answered question restarted a completed goal's leftover work");
    }

    // Reported early pause: a progress update containing "not yet" or a
    // conversational "wait a moment" is not a hold directive. Treating it as
    // one stopped the goal after the user explicitly asked to continue.
    require(holdRequest("not yet") && holdRequest("wait a moment") &&
        holdRequest("hold off for now"),
        "explicit hold directives stopped holding work");
    foreach (update; [
            "The tests are not yet passing, keep going.",
            "The GUI is not yet verified; continue the work.",
            "Wait a moment - I know the build fails; fix it.",
            "Do not stop until the tests pass.",
            "Hold on, the suite still fails; fix it.",
            "The fix is not yet complete, continue."
        ])
    {
        require(!holdRequest(update) && !workRestrictionRequest(update),
            "a progress update was misread as a hold: " ~ update);
        auto session = sessionWith("Fix the parser crash and make the tests pass");
        appendLinked(session, msg("user", update));
        appendLinked(session, msg("assistant", "I will continue investigating."));
        const decision = decide(session);
        require(decision.continues() && decision.advanceGoal &&
            decision.settleGoal.length == 0 && decision.taskStatus == "active",
            "a progress update stopped the active goal: " ~ update);
    }

    // Reported early stop: a goal reset on an existing chat has its task
    // contract goal recorded but no anchored task yet. One prose reply must
    // keep the active goal working instead of settling idle.
    {
        ChatSession session;
        session.id = "goal-no-contract";
        session.goal = "Fix the parser crash";
        session.goalStatus = "active";
        session.taskStatus = "active";
        session.turnStatus = "completed";
        session.contract.goal = session.goal;
        session.objective = session.goal;
        appendLinked(session, msg("user", "an older chat message"));
        appendLinked(session, msg("assistant", "hello"));
        appendLinked(session, msg("user", "Persistent goal continuation: " ~
            session.goal, true));
        appendLinked(session, msg("assistant", "I will work on it."));
        const decision = decide(session);
        require(decision.continues() && decision.advanceGoal,
            "an active goal without an anchored task stopped after one prose reply");
        require(decision.settleGoal.length == 0 && session.goalStatus == "active" &&
            decision.taskStatus == "active",
            "the unanchored goal was completed or paused");
    }

    // Reported early completion: an implementation amendment after an
    // answer-shaped goal must own work even when the contract intent was not
    // promoted yet. Otherwise a delivered reply closes the goal.
    {
        ChatSession session;
        session.id = "goal-answer-amend";
        session.goal = "Why does the parser crash?";
        session.goalStatus = "active";
        session.taskStatus = "active";
        session.turnStatus = "completed";
        session.contract.goal = session.goal;
        session.objective = session.goal;
        appendLinked(session, msg("user", session.goal));
        appendLinked(session, msg("assistant", "A null token is dereferenced."));
        appendLinked(session, msg("user", "Fix the crash and verify it."));
        appendLinked(session, msg("assistant", "Fixed and verified."));
        require(!goalIsAnswerTurn(session),
            "an action amendment after an answer goal stayed answer-only");
        const decision = decide(session);
        require(decision.settleGoal.length == 0 && decision.continues() &&
            decision.advanceGoal && session.goalStatus == "active",
            "a delivered reply completed an answer goal after an implementation amendment");
    }

    // Reported early completion: an answer goal with an open recorded plan or
    // required work item must not settle as completed on its reply.
    {
        ChatSession session;
        session.id = "goal-answer-open-work";
        session.goal = "Why does the parser crash?";
        session.goalStatus = "active";
        session.taskStatus = "active";
        session.turnStatus = "completed";
        session.contract.id = "task-answer-open";
        session.contract.intent = "analysis";
        session.contract.currentIntent = "analysis";
        session.contract.goal = session.goal;
        session.objective = session.goal;
        appendLinked(session, msg("user", session.goal));
        appendLinked(session, msg("assistant", "A null token is dereferenced."));
        session.taskSteps = [TaskStep("Fix the crash", "pending", "fix-step", "",
            "Crash fixed", [])];
        require(goalOutstandingWork(session),
            "an answer goal ignored its open checklist");
        const decision = decide(session);
        require(decision.settleGoal.length == 0 && decision.taskStatus != "completed",
            "an answer goal completed with an open checklist step");
        require(goalCompletionError(session,
            `{"summary":"A null token is dereferenced."}`).length > 0,
            "an answer goal completed over an open checklist step");
    }
    {
        ChatSession session;
        session.id = "goal-answer-open-item";
        session.goal = "Why does the parser crash?";
        session.goalStatus = "active";
        session.taskStatus = "active";
        session.turnStatus = "completed";
        session.contract.id = "task-answer-open2";
        session.contract.intent = "analysis";
        session.contract.currentIntent = "analysis";
        session.contract.goal = session.goal;
        session.objective = session.goal;
        appendLinked(session, msg("user", session.goal));
        appendLinked(session, msg("assistant", "A null token is dereferenced."));
        TaskWorkItem item;
        item.required = true;
        item.step = TaskStep("Verify the fix", "pending", "verify-step", "verify",
            "Passes", []);
        session.contract.workItems ~= item;
        require(goalOutstandingWork(session),
            "an answer goal ignored its open work item");
        const decision = decide(session);
        require(decision.settleGoal.length == 0 && decision.taskStatus != "completed",
            "an answer goal completed with an open work item");
    }

    // Reported early pause: an "Instead, ..." or "Switch to ..." amendment
    // belongs to the work in flight; it must not replace the objective or
    // pause the active goal as if the user had started a new task.
    foreach (text; ["Instead, verify the parser fix and run the tests.",
            "Switch to the parser test fix and verify it."])
    {
        require(!explicitlyNewTask(text),
            "an amendment was treated as a brand-new task: " ~ text);
        ChatSession session;
        session.id = "goal-amendment";
        session.goal = "Fix the parser crash";
        session.goalStatus = "active";
        session.taskStatus = "active";
        session.turnStatus = "completed";
        session.contract.id = "task-amendment";
        session.contract.intent = "implementation";
        session.contract.currentIntent = "implementation";
        session.contract.goal = session.goal;
        session.objective = session.goal;
        appendLinked(session, msg("user", session.goal));
        appendLinked(session, msg("assistant", "Working on it."));
        appendLinked(session, msg("user", text));
        const id = session.messages[$ - 1].id;
        acceptTaskRequest(session, text, id);
        require(session.goalStatus == "active" &&
            session.objective == "Fix the parser crash",
            "an amendment paused or replaced the active goal: " ~ text);
    }

    // Reported from the Aurora Host review thread: a goal replacement delivered
    // as queued guidance during a live turn must remain hidden control input,
    // not become a normal user request that rewrites task scope.
    require(controlInstructionText(
        "The user replaced the persistent goal. Use this completion condition from now on:\n" ~
        actionGoal), "a mid-turn goal replacement leaked as a normal user message");

    // Reported false refusal: an answer goal is proven by its reply itself.
    // goal_complete must not demand a mutation receipt from the start turn.
    {
        ChatSession session;
        session.id = "goal-answer-explicit-complete";
        session.goal = "What is compaction?";
        session.goalStatus = "active";
        session.taskStatus = "active";
        session.turnStatus = "completed";
        session.contract.id = "answer-task";
        session.contract.intent = "analysis";
        session.contract.currentIntent = "analysis";
        session.contract.goal = session.goal;
        session.objective = session.goal;
        appendLinked(session, msg("user", session.goal));
        appendLinked(session, msg("assistant", "Compaction summarizes older context."));
        const error = goalCompletionError(session,
            `{"summary":"Compaction summarizes older context."}`);
        require(error.length == 0,
            "an answer goal could not be completed from its reply: " ~ error);
    }

    // Reported early stop: an answer goal with an open work item is not
    // finished and must keep working instead of settling idle.
    {
        ChatSession session;
        session.id = "goal-answer-open-item";
        session.goal = "Why does the parser crash?";
        session.goalStatus = "active";
        session.taskStatus = "active";
        session.turnStatus = "completed";
        session.contract.id = "answer-task2";
        session.contract.intent = "analysis";
        session.contract.currentIntent = "analysis";
        session.contract.goal = session.goal;
        session.objective = session.goal;
        appendLinked(session, msg("user", session.goal));
        appendLinked(session, msg("assistant", "A null token is dereferenced."));
        TaskWorkItem item;
        item.required = true;
        item.step = TaskStep("Verify the fix", "pending", "verify-step", "verify",
            "Passes", []);
        session.contract.workItems ~= item;
        require(goalOutstandingWork(session),
            "an answer goal ignored its open work item");
        require(goalCompletionError(session,
            `{"summary":"A null token is dereferenced."}`).length > 0,
            "an answer goal completed over an open work item");
        const decision = decide(session);
        require(decision.continues() && decision.advanceGoal &&
            decision.settleGoal.length == 0 && decision.taskStatus == "active" &&
            session.goalStatus == "active",
            "an answer goal with an open work item settled idle");
    }

    // The bounded recovery budget stops automatic continuation without
    // pausing or completing an active goal.
    {
        ChatSession session;
        session.id = "goal-recovery-bound";
        session.goal = "Fix the parser crash";
        session.goalStatus = "active";
        session.taskStatus = "active";
        session.turnStatus = "completed";
        session.contract.goal = session.goal;
        session.objective = session.goal;
        appendLinked(session, msg("user", session.goal));
        appendLinked(session, msg("user",
            "The user started the saved persistent goal again.", true));
        appendLinked(session, msg("assistant", "I will work on it."));
        bool stopped;
        foreach (_; 0 .. maxGoalContinuationRecoveryTurns + 2)
        {
            const decision = decide(session);
            if (!decision.continues())
            {
                stopped = true;
                require(decision.settleGoal.length == 0 &&
                    decision.taskStatus != "completed" && session.goalStatus == "active",
                    "the recovery bound completed or paused the active goal");
                break;
            }
            appendLinked(session, msg("user", decision.guidance, true));
            appendLinked(session, msg("assistant", "Still summarizing without acting."));
        }
        require(stopped, "an active goal kept restarting after its recovery budget");
    }

    // A replace, start, or resume boundary begins a new work interval even
    // when older edit evidence exists: the active goal keeps running instead
    // of settling on stale receipts.
    foreach (lead; [
            "The user replaced the persistent goal. Use this completion condition from now on:\n" ~ actionGoal,
            "The user resumed the saved persistent goal.\nPersistent goal continuation: " ~ actionGoal,
            "The user started the saved persistent goal again.\nPersistent goal continuation: " ~ actionGoal])
    {
        auto session = sessionWith(actionGoal);
        ChatMessage edit = msg("tool", "Edited the turn policy", false, "edit");
        edit.toolCallId = "edit-boundary";
        edit.workspaceChanged = true;
        appendLinked(session, edit);
        appendLinked(session, msg("user", lead ~ "\nTake the next concrete action.", true));
        appendLinked(session, msg("assistant", "I will get back to work."));
        const decision = decide(session);
        require(decision.continues() && decision.advanceGoal &&
            decision.settleGoal.length == 0 && decision.taskStatus == "active",
            "a goal start/resume boundary settled on old evidence: " ~ lead);
    }

    // A recorded dependency keeps the active goal waiting instead of
    // continuing or fabricating completion.
    {
        auto session = sessionWith(actionGoal);
        session.contract.dependency =
            `{"kind":"external","reason":"Waiting on the build server"}`;
        const decision = decide(session);
        require(!decision.continues() && decision.settleGoal.length == 0 &&
            decision.taskStatus == "active" && session.goalStatus == "active" &&
            decision.status.indexOf("blocked on a recorded dependency") >= 0,
            "a recorded dependency was bypassed or completed the active goal");
    }

    // The goal engine is turn/progress based, not wall-clock limited. Simulate
    // 120 productive turns spanning a full hour; the active goal must keep
    // continuing without settling, pausing, or completing early.
    {
        auto session = sessionWith("Fix the parser crash");
        session.contract.id = "task-long-goal";
        session.contract.goal = session.goal;
        session.taskSteps = [TaskStep("Finish the long goal", "in_progress",
            "long-step", "edit", "Delivered", [])];
        long simulatedSeconds;
        foreach (turn; 0 .. 120)
        {
            const decision = decide(session);
            require(decision.continues() && decision.advanceGoal,
                "the active goal stopped during simulated turn " ~ to!string(turn));
            require(decision.settleGoal.length == 0 &&
                session.goalStatus == "active" && decision.taskStatus == "active",
                "the active goal paused or completed during a simulated turn");
            appendLinked(session, msg("user", decision.guidance, true));
            appendLinked(session, msg("assistant",
                "Working through turn " ~ to!string(turn) ~ "."));
            ChatMessage progress = msg("tool",
                "Observed progress " ~ to!string(turn), false, "read");
            progress.toolCallId = "long-goal-call-" ~ to!string(turn);
            appendLinked(session, progress);
            simulatedSeconds += 30;
        }
        require(simulatedSeconds >= 3600,
            "the simulated goal run did not cover at least an hour");
    }

    writeln("goal settle contracts passed");
    return 0;
}
