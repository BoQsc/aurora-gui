module goal_mode_contracts;

import auroraopencode.core : ChatMessage, ChatSession, Settings, TaskStep,
    ensureMessageGraph, goalHistoryFromJson, goalHistoryToJson, newMessageId;
import auroraopencode.goalmode;
import auroraopencode.goalmutation : resetTaskForNewGoal;
import auroraopencode.outputrecovery : goalAuditStalled, goalAuditRecoveryCount;
import auroraopencode.outputguard : outputRecoveryMarker;
import auroraopencode.turnpolicy : decideTurn, TurnPolicy, TurnAction;
import std.json : JSONValue, JSONType, parseJSON;
import auroraopencode.runtime : AgentEventKind, AgentRuntimeEvent,
    projectAgentRuntimeEvents;
import auroraopencode.tools : builtinToolDefinitions, executeTool,
    nativeOnlyToolDefinitions;
import auroraopencode.core : OpenCodeToolCall, loadSettings,
    setOpencodeStateDirectoryForTesting;
import auroraopencode.opencode_client : OpenCodeEvent;
import auroraopencode.toolsettlement : ToolResultPolicy, settleToolResult;
import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
import std.path : buildPath;
import std.stdio : writeln;
import std.string : indexOf;
import std.utf : toUTF32;
import std.uuid : randomUUID;

// These legacy scenarios exercise goal guards with a real delivery assessment.
// The rewrite/actor fixtures separately exercise missing and rejected assessments.
string assessedGoalCompletion(const ref ChatSession session, string arguments)
{
    import task_delivery_support : deliveryAssessment;
    auto args = parseJSON(arguments);
    if (auto evidence = "evidence" in args.object)
        if (evidence.type == JSONType.array && evidence.array.length && evidence.array[0].type == JSONType.string)
        {
            auto assessment = deliveryAssessment(session, evidence.array[0].str);
            foreach (key; ["coverage", "review", "remaining"]) args[key] = assessment[key];
        }
    return goalCompletionError(session,args.toString());
}

void require(bool condition, string message)
{
    if (!condition) throw new Exception(message);
}

ChatMessage msg(string role, string content, bool internal = false)
{
    ChatMessage result;
    result.role = role;
    result.content = content;
    result.internal = internal;
    return result;
}

void appendLinked(ref ChatSession session, ChatMessage message)
{
    message.id = newMessageId();
    message.parentId = session.messages.length ? session.messages[$ - 1].id : "";
    session.messages ~= message;
    session.activeLeafId = message.id;
}

int main()
{
    auto set = parseGoalCommand("/goal all tests pass and lint is clean");
    require(set.kind == GoalCommandKind.set &&
        set.text == "all tests pass and lint is clean",
        "goal text was not parsed");
    require(parseGoalCommand("/goal pause").kind == GoalCommandKind.pause,
        "pause alias was not parsed");
    require(parseGoalCommand("/goal resume").kind == GoalCommandKind.resume,
        "resume alias was not parsed");
    require(parseGoalCommand("/goal clear").kind == GoalCommandKind.clear,
        "clear alias was not parsed");
    require(parseGoalCommand("/goal").kind == GoalCommandKind.show,
        "bare /goal should open/show the goal");
    require(parseGoalCommand("goals are useful").kind == GoalCommandKind.none,
        "ordinary prose must not become a goal command");
    string longGoal;
    foreach (_; 0 .. maxGoalLength + 10) longGoal ~= "é";
    const clamped = clampGoalText(longGoal);
    require(toUTF32(clamped).length == maxGoalLength,
        "goal clamp split or exceeded the character budget");
    Settings defaults;
    require(!defaults.autoGoalFromFirstMessage,
        "ordinary chat must not acquire a persistent-goal completion protocol");
    // The previous release persisted the old off default, so the settings
    // migration must turn first-message goals on once. An explicit opt-out
    // saved by the current version stays off.
    const migrationDir = buildPath(tempDir(),
        "aurora-goal-settings-" ~ randomUUID().toString());
    mkdirRecurse(migrationDir);
    scope (exit) rmdirRecurse(migrationDir);
    setOpencodeStateDirectoryForTesting(migrationDir);
    const settingsPath = buildPath(migrationDir, "settings.json");
    write(settingsPath,
        `{"settingsVersion":2,"autoGoalFromFirstMessage":false}`);
    require(!loadSettings().autoGoalFromFirstMessage,
        "an older forced automatic-goal default was not removed");
    write(settingsPath,
        `{"settingsVersion":3,"autoGoalFromFirstMessage":false}`);
    require(!loadSettings().autoGoalFromFirstMessage,
        "an explicit opt-out was overwritten");
    write(settingsPath, `{"settingsVersion":3,"autoGoalFromFirstMessage":true}`);
    require(!loadSettings().autoGoalFromFirstMessage, "Version 3 forced goals survived cleanup");
    write(settingsPath, `{"settingsVersion":4,"autoGoalFromFirstMessage":true}`);
    require(loadSettings().autoGoalFromFirstMessage, "Current explicit opt-in was lost");
    writeln("PASS ordinary chat defaults and explicit goal controls");

    ChatSession session;
    session.goal = "Ship the goal bar";
    session.goalStatus = "active";
    auto prompt = goalPromptBlock(session);
    require(goalContinuationInstruction(session).indexOf("dependencies") >= 0,
        "Goal continuation omitted recorded dependencies");
    require(prompt.indexOf("Ship the goal bar") >= 0 &&
        prompt.indexOf("Status: active") >= 0,
        "active-goal state lacks the goal or status");
    session.goalStatus = "paused";
    prompt = goalPromptBlock(session);
    require(prompt.indexOf("user paused") < 0,
        "an automatically settled goal was reported as paused by the user");
    require(prompt.indexOf("do not start another turn") < 0,
        "the paused goal still told the agent to stop working");
    require(prompt.indexOf("Status: paused") >= 0,
        "paused goal state was lost");
    writeln("PASS prompt state follows active/paused goals");

    session.goalStatus = "active";
    session.verificationStatus = "required";
    const recovery = assessedGoalCompletion(session,
        `{"summary":"Archive passed manual checks","evidence":["CRC and hashes PASS"]}`);
    require(recovery.indexOf("Call verify") >= 0 && recovery.indexOf("not a successful recorded result") < 0,
        "Completion sent the agent hunting receipt IDs before reporting the actual remaining verification work");
    session.verificationStatus = "not_required";
    require(assessedGoalCompletion(session,
        `{"summary":"done","evidence":["call-1"]}`).length > 0,
        "invented completion evidence was accepted");
    auto receipt = msg("tool", "Saved the requested change");
    receipt.toolName = "write"; receipt.toolCallId = "call-1";
    session.messages ~= receipt;
    ensureMessageGraph(session);
    require(assessedGoalCompletion(session,
        `{"summary":"done","evidence":["call-1"]}`).length == 0,
        "a verified, evidence-backed completion was rejected");
    session.messages[$ - 1].failed = true;
    require(assessedGoalCompletion(session,
        `{"summary":"done","evidence":["call-1"]}`).length > 0,
        "failed completion evidence was accepted");
    session.messages[$ - 1].failed = false;
    require(assessedGoalCompletion(session,
        `{"summary":"done","evidence":[]}`).length > 0,
        "completion without evidence was accepted");
    session.taskSteps = [TaskStep("finish the UI", "pending")];
    require(assessedGoalCompletion(session,
        `{"summary":"done","evidence":["call-1"]}`).length == 0,
        "an advisory checklist blocked an evidenced outcome");
    session.taskSteps = null;
    session.verificationStatus = "required";
    require(assessedGoalCompletion(session,
        `{"summary":"done","evidence":["call-1"]}`).length > 0,
        "completion with outstanding verification was accepted");
    session.verificationStatus = "not_required";
    writeln("PASS goal completion requires evidence and finished checks");

    // Completion must also audit the prose that declares the result. A final
    // answer that names remaining work, a limitation or a follow-up cannot be
    // followed by goal_complete: the checklist may be complete while the agent
    // itself is still reporting unfinished outcomes.
    ChatSession limited;
    limited.goal = "Fix the parser crash";
    limited.goalStatus = "active";
    limited.objective = limited.goal;
    limited.contract.id = "task-limited";
    limited.contract.intent = "implementation";
    limited.contract.currentIntent = "implementation";
    limited.taskSteps =
        [TaskStep("Fix the parser crash", "completed", "fix", "", "Parser tests pass", [])];
    limited.messages ~= msg("user", "Fix the parser crash");
    auto fix = msg("tool", "Patched the parser");
    fix.toolName = "edit";
    fix.toolCallId = "call-fix";
    fix.workspaceChanged = true;
    limited.messages ~= fix;
    limited.messages ~= msg("assistant",
        "Result: patched.\nRemaining: the suite is unverified.");
    limited.messages ~= msg("user", goalCompletionAuditMarker ~ limited.goal, true);
    ensureMessageGraph(limited);
    require(assessedGoalCompletion(limited,
        `{"summary":"Patched the parser","evidence":["call-fix"]}`)
        .indexOf("unresolved work") >= 0,
        "completion was accepted while its answer declared remaining work");
    require(assessedGoalCompletion(limited,
        `{"summary":"Patched the parser.\nLimitations: the GUI is still unverified.","evidence":["call-fix"]}`)
        .length > 0,
        "completion was accepted with a limitation in its summary");
    require(assessedGoalCompletion(limited,
        `{"summary":"Patched the parser.\nFollow-up: run the full suite.","evidence":["call-fix"]}`)
        .length > 0,
        "completion was accepted with a follow-up in its summary");
    OpenCodeEvent completion;
    completion.toolName = "goal_complete";
    completion.toolCallId = "call-done";
    ToolResultPolicy completionPolicy;
    auto settledRejection = settleToolResult(limited, completion,
        `{"summary":"Patched the parser","evidence":["call-fix"]}`, completionPolicy);
    require(settledRejection.message.failed &&
        settledRejection.message.content.indexOf("unresolved work") >= 0,
        "the completion tool accepted an answer that declared remaining work");
    // A later successful result ends the stale prose interval: work happened
    // after the declaration, so the plan and receipts decide completion.
    auto rerunCall = msg("assistant", "");
    rerunCall.id = "rerun-call";
    rerunCall.parentId = limited.activeLeafId;
    rerunCall.toolCalls = [OpenCodeToolCall("call-rerun", "write",
        `{"filePath":"parser.d","content":"fix"}`)];
    limited.messages ~= rerunCall;
    limited.activeLeafId = rerunCall.id;
    auto rerun = msg("tool", "Ran the parser suite");
    rerun.id = "rerun-result";
    rerun.parentId = rerunCall.id;
    rerun.toolName = "write";
    rerun.toolCallId = "call-rerun";
    limited.messages ~= rerun;
    limited.activeLeafId = rerun.id;
    ensureMessageGraph(limited);
    const emptyRemaining = assessedGoalCompletion(limited,
        `{"summary":"Patched the parser.\nRemaining: none.","evidence":["call-fix"]}`);
    require(emptyRemaining.length == 0,
        "a completion whose remaining section is explicitly empty was rejected: " ~
        emptyRemaining);
    require(assessedGoalCompletion(limited,
        `{"summary":"Patched the parser and reran the suite.","evidence":["call-fix"]}`)
        .length == 0,
        "completion after acting on the declared work was rejected");
    // Reported regression: an unfinished persistent goal was closed by
    // summarizing the audit result as an unmet goal or a critical failure.
    // Automatic continuation stops only through goal_complete, so that wording
    // must keep the goal active instead of recording completion.
    foreach (summary; [
            "Strict 100% stable 60 fps goal audited and found unmet. Clean in-process producer-only test: 1200 frames, 4 over 16.67 ms.",
            "The strict 100% stable 60 fps goal is not achieved and has been closed as a critical failure, not a stable-60 success.",
            "Goal remains incomplete: 15/1200 frames over 16.67 ms.",
            "The zero-over-16.67 ms acceptance fails, so the goal remains active.",
            "The hard-60 target was not met; this is recorded as a total failure."
        ])
    {
        JSONValue args;
        args["summary"] = summary;
        args["evidence"] = JSONValue(["call-fix"]);
        const error = assessedGoalCompletion(limited, args.toString());
        require(error.indexOf("unmet or failed") >= 0,
            "completion was accepted for an unmet goal (" ~ summary ~ "); result: " ~ error);
    }
    foreach (summary; [
            "Patched the parser and reran the suite.",
            "Verified: 1200 of 1200 frames were within 16.67 ms and the suite passes.",
            "The earlier critical failure in the parser is fixed and covered by a regression test."
        ])
    {
        JSONValue args;
        args["summary"] = summary;
        args["evidence"] = JSONValue(["call-fix"]);
        const error = assessedGoalCompletion(limited, args.toString());
        require(error.length == 0, "a legitimate completion was rejected (" ~ summary ~ "); result: " ~ error);
    }
    // Reported early completion: natural wording that still describes open
    // work must keep the goal active. Previously only a few exact labels were
    // recognized, so most of these summaries closed the goal.
    foreach (summary; [
            "Patched the parser; the suite still needs to be run.",
            "Patched the parser; the GUI remains unverified.",
            "Not all steps are complete.",
            "The goal is not yet complete.",
            "The goal isn't finished yet.",
            "The goal is still open.",
            "The parser fix is only partially implemented.",
            "Next step: run the full test suite.",
            "Still to do: update the docs.",
            "Patched the parser, but tests are still failing.",
            "Implemented the parser fix; verification is pending.",
            "The fix is in place, though the renderer still has issues.",
            "I couldn't verify the mouse interaction yet.",
            "The feature works except the settings page is missing.",
            "Most of the goal is done; the migration is left for the next pass.",
            "The main outcome is complete; one sub-item wasn't finished.",
            "All required changes are in, except the docs are not updated.",
            "Patched the parser; the test suite has not been run.",
            "Patched the parser; we still need to run tests.",
            "Done for now; I'll finish the remaining checks later.",
            "Finished the code; the release build failed.",
            "The build still fails.",
            "The parser fix is complete but verification failed.",
            "Not complete.",
            "Partially done.",
            "Work in progress.",
            "Still working on it.",
            "The last step is pending.",
            "Pending verification.",
            "Verification not run.",
            "Needs testing.",
            "Requires further testing.",
            "Unfinished: GUI check.",
            "One bug remains.",
            "There is still one issue to resolve.",
            "The migration was deferred before release.",
            "Still needs work.",
            "Not everything is verified yet.",
            "A couple of checks are still red.",
            "The tests fail.",
            "I have not yet run the checks.",
            "There is one unresolved item.",
            "The settings page is incomplete.",
            "The outcome is incomplete.",
            "The work remains unfinished.",
            "I haven't verified the result yet.",
            "The fix was left half-finished.",
            "Only part of the goal is done.",
            "Some steps remain.",
            "The parser crash persists.",
            "The build is still red.",
            "One check has not passed.",
            "The goal cannot be completed.",
            "Unable to verify the result.",
            "I was unable to run the tests.",
            "The build didn't pass.",
            "The tests didn't pass.",
            "The change doesn't work.",
            "The feature is broken.",
            "The UI hasn't been tested.",
            "I didn't run the tests.",
            "I didn't finish the migration.",
            "There's still a bug.",
            "More work is needed.",
            "It remains to verify the fix.",
            "Waiting on tests.",
            "Blocked on user confirmation.",
            "I haven't finished the tests.",
            "There are unresolved issues.",
            "The test suite remains red.",
            "The fix is not yet in place.",
            "The change is incomplete.",
            "Not all requirements are addressed.",
            "The app still crashes.",
            "The fix didn't resolve the issue.",
            "Could not finish the GUI check.",
            "The goal has not been met.",
            "Not met.",
            "The task is unfinished.",
            "Some checks still fail.",
            "The fix is incomplete.",
            "No verification yet.",
            "Verification hasn't happened.",
            "The UI is untested.",
            "Only the backend is done.",
            "The backend works, but the frontend doesn't work yet.",
            "I couldn't complete the task.",
            "Couldn't verify.",
            "I was not able to test it.",
            "The suite is not green.",
            "The tests have not passed yet.",
            "There are failing tests.",
            "We still have failures.",
            "I ran out of time.",
            "Not finished yet.",
            "The goal failed.",
            "The goal cannot pass.",
            "Still blocked.",
            "The implementation is only partial.",
            "The build isn't green.",
            "Tests are not green.",
            "The build isn't passing.",
            "Nothing is complete.",
            "None of the checks passed.",
            "Not yet.",
            "I couldn't get it working.",
            "It isn't working yet.",
            "Still not done.",
            "Verification is pending.",
            "The task remains incomplete.",
            "Tests still fail.",
            "The fix didn't work.",
            "The goal remains unmet.",
            "The task is not finished.",
            "The frontend is still broken.",
            "Only part of the implementation is done."
        ])
    {
        JSONValue args;
        args["summary"] = summary;
        args["evidence"] = JSONValue(["call-fix"]);
        const error = assessedGoalCompletion(limited, args.toString());
        require(error.length > 0,
            "goal_complete accepted a summary with unresolved work (" ~ summary ~ ")");
    }
    foreach (summary; [
            "Patched the parser. Remaining: none.",
            "Patched the parser.\nRemaining work: none.",
            "Patched the parser.\nLimitations: Windows-only renderer.",
            "Patched the parser; previously the tests were failing, now they pass.",
            "The goal was not achieved before this fix; it now passes and is verified.",
            "All requested outcomes are complete and verified.",
            "Fixed the crash; no known issues remain.",
            "The fix is complete. Follow-up: none.",
            "Done. Nothing is deferred.",
            "Patched the parser, reran the suite, and verified the result.",
            "Pending work: none. All checks pass.",
            "No tests failed; all checks passed.",
            "The tests are not failing.",
            "The build was failing before; it now passes.",
            "The previous build failed, but it is fixed now.",
            "I fixed the failing tests.",
            "There are no remaining checks.",
            "Still, all checks pass.",
            "No issues remain; the build passes.",
            "The feature is not missing anymore.",
            "The goal is not incomplete.",
            "Completed the migration; no known regressions.",
            "All requested outcomes are complete and verified.",
            "The earlier build failure was fixed and covered by a test.",
            "Nothing is pending; everything passes.",
            "The tests no longer fail.",
            "No build failed after the fix.",
            "The work is complete; nothing was left for later.",
            "No tests are failing.",
            "The build is green.",
            "The suite is green.",
            "All checks are green.",
            "Nothing remains.",
            "There is nothing left to do.",
            "No work remains.",
            "The fix didn't break anything; all tests pass.",
            "The build failed once, but now passes.",
            "I fixed the bug that caused the crash.",
            "All requested work is implemented and verified.",
            "Done; all deliverables are present.",
            "The goal has been fully achieved.",
            "No further work is required.",
            "Everything is complete and verified.",
            "The failing test now passes.",
            "Tests pass; no pending items.",
            "There are no unresolved items.",
            "No known gaps remain.",
            "The feature is not blocked anymore.",
            "The previous failure is no longer reproducible.",
            "Fixed the parser crash.",
            "All tests pass after the build failed earlier.",
            "The build failure was fixed.",
            "Nothing is blocked; all tests pass.",
            "No work is needed.",
            "More tests are not needed.",
            "The app does not crash; all tests pass.",
            "The parser crash was fixed by the patch.",
            "Resolved the failing tests.",
            "The build is not red.",
            "Tests are not failing anymore.",
            "Verification is complete.",
            "The test suite is green now.",
            "All tests pass; the build failure was resolved.",
            "The feature is no longer blocked on the server.",
            "Everything is done; nothing failed.",
            "The fix is in place and the check passes.",
            "All checks passed after the earlier failure was corrected.",
            "No failing tests remain.",
            "No unresolved items remain.",
            "The task is complete; nothing is unfinished.",
            "Only part of the API changed, and all checks pass."
        ])
    {
        JSONValue args;
        args["summary"] = summary;
        args["evidence"] = JSONValue(["call-fix"]);
        const error = assessedGoalCompletion(limited, args.toString());
        require(error.length == 0,
            "a legitimate completion was rejected (" ~ summary ~ "); result: " ~ error);
    }
    // The unmet declaration is audited before receipt bookkeeping: a goal the
    // summary itself calls unmet cannot be completed even when evidence is
    // missing, so the agent is told to finish the work, not to find IDs.
    {
        JSONValue args;
        args["summary"] = "The strict goal is not achieved.";
        const error = assessedGoalCompletion(limited, args.toString());
        require(error.indexOf("unmet or failed") >= 0,
            "a missing receipt hid the unmet goal declaration; result: " ~ error);
    }
    writeln("PASS goal completion refuses answers that declare unfinished work");

    // An answer-only goal is proved by its answer. No receipt is required for a
    // question that never needed tool work.
    ChatSession answerGoal;
    answerGoal.goal = "What is compaction?";
    answerGoal.goalStatus = "active";
    require(assessedGoalCompletion(answerGoal,
        `{"summary":"Compaction summarizes older context."}`).length == 0,
        "an answer-only goal was blocked for lacking a tool receipt");
    answerGoal.goal = "Remember this reference for later.";
    require(assessedGoalCompletion(answerGoal,
        `{"summary":"Noted for this conversation."}`).length == 0,
        "a conversational goal was blocked for lacking a tool receipt");
    writeln("PASS answer-only goals complete from their answer");

    // Reported regression: a goal phrased as a result rather than a recognized
    // action ("Let's ensure 60 fps") was classified as conversation, so
    // goalIsAnswerOnly was true while the turn policy still forced work turns.
    // goal_complete then accepted a bare summary and closed the goal before
    // anything was done. An outcome-shaped goal must prove substantive work.
    {
        ChatSession outcome;
        outcome.goal = "Let's ensure 100% stable 60 fps.";
        outcome.goalStatus = "active";
        outcome.verificationStatus = "not_required";
        require(!goalIsAnswerOnly(outcome.goal),
            "an outcome-shaped goal was still treated as answer-only");
        require(!goalIsAnswerTurn(outcome.goal),
            "an outcome-shaped goal stopped acquiring work turns");
        require(!goalIsAnswerOnly("Keep the tests green"),
            "an outcome condition without an edit verb was still answer-only");
        foreach (goal; ["Deliver the feature", "Everything works",
                "Make the goal bar accurate", "All tests pass",
                "No regressions", "The suite is green",
                "Prevent early goal completion", "Stop early goal pauses",
                "Avoid premature completion", "Guarantee no early pauses",
                "Goal completion accuracy", "Prevent goal pauses",
                "Avoid early stops", "Guarantee goal completion",
                "Make the goal not stop early",
                "Keep going until the goal is complete",
                "Don't stop until the goal is complete",
                "Ensure the goal doesn't pause",
                "Keep the goal alive until tests pass",
                "Stop the goal from pausing early"])
            require(!goalIsAnswerOnly(goal),
                "an outcome-shaped goal was classified answer-only: " ~ goal);
        foreach (goal; ["What changed?", "How do we fix this?",
                "Is the goal complete?", "Should we pause the goal?",
                "What is the root cause of the failure?", "Status of the goal?",
                "Why did the tests fail?", "What does the goal bar show?",
                "How many tests passed?", "Show the current status.",
                "Read the goal state"])
            require(goalIsAnswerOnly(goal),
                "an answer question was classified as a work goal: " ~ goal);
        require(assessedGoalCompletion(outcome,
            `{"summary":"Done. All complete."}`).indexOf("concrete evidence") >= 0,
            "an outcome-shaped goal completed from prose alone");
        OpenCodeEvent premature;
        premature.toolName = "goal_complete";
        premature.toolCallId = "call-summary";
        ToolResultPolicy outcomePolicy;
        const settled = settleToolResult(outcome, premature,
            `{"summary":"Done. All complete."}`, outcomePolicy);
        require(settled.message.failed &&
            settled.message.content.indexOf("concrete evidence") >= 0,
            "the goal_complete tool accepted a bare summary for an outcome goal");
        ChatMessage inspected = msg("tool", "Read the renderer");
        inspected.toolName = "read"; inspected.toolCallId = "call-read";
        appendLinked(outcome, inspected);
        const inspection = assessedGoalCompletion(outcome,
            `{"summary":"Inspected the renderer.","evidence":["call-read"]}`);
        require(inspection.indexOf("inspection or planning") >= 0,
            "reading a file counted as the goal's delivered outcome: " ~ inspection);
        ChatMessage changed = msg("tool", "Changed the frame pacing");
        changed.toolName = "apply_patch"; changed.toolCallId = "call-edit";
        appendLinked(outcome, changed);
        require(assessedGoalCompletion(outcome,
            `{"summary":"Changed the frame pacing and reran the check.",` ~
            `"evidence":["call-edit"]}`).length == 0,
            "an evidence-backed outcome completion was rejected");
    }
    writeln("PASS outcome-shaped goals require work evidence");

    // A limitation is a constraint unless its body names unfinished work.
    // Treating every "Limitations:" line as remaining work made legitimate
    // completions unreachable.
    {
        ChatSession limitedGoal;
        limitedGoal.goal = "Fix the parser crash";
        limitedGoal.goalStatus = "active";
        ChatMessage patch = msg("tool", "Patched the parser");
        patch.toolName = "edit"; patch.toolCallId = "call-limitation-edit";
        appendLinked(limitedGoal, patch);
        require(assessedGoalCompletion(limitedGoal,
            `{"summary":"Patched the parser.\nLimitations: Windows-only renderer.",` ~
            `"evidence":["call-limitation-edit"]}`).length == 0,
            "a harmless limitation was treated as unfinished work");
        require(assessedGoalCompletion(limitedGoal,
            `{"summary":"Patched the parser.\nLimitations: the GUI is still unverified.",` ~
            `"evidence":["call-limitation-edit"]}`).indexOf("unresolved work") >= 0,
            "a limitation that names unfinished verification was ignored");
    }

    ChatSession history;
    history.goal = "first durable goal";
    history.goalStatus = "paused";
    history.goalStartedAt = 10;
    recordGoalSet(history, 10);
    require(history.goalHistory.length == 1 &&
        history.goalHistory[0].outcome == "paused",
        "setting a goal did not append history");
    history.goal = "second durable goal";
    history.goalStatus = "active";
    history.goalStartedAt = 20;
    recordGoalSet(history, 20);
    require(history.goalHistory.length == 2 &&
        history.goalHistory[0].outcome == "replaced" &&
        history.goalHistory[0].closedAt == 20 &&
        history.goalHistory[1].outcome == "active",
        "replacing a goal did not preserve the previous record");
    recordGoalOutcome(history, "completed", 30);
    require(history.goalHistory[1].outcome == "completed" &&
        history.goalHistory[1].closedAt == 30,
        "completion did not close the goal history record");
    const encodedHistory = goalHistoryToJson(history.goalHistory);
    const decodedHistory = goalHistoryFromJson(encodedHistory);
    require(decodedHistory.length == 2 &&
        decodedHistory[0].text == "first durable goal" &&
        decodedHistory[1].outcome == "completed",
        "goal history did not survive JSON round-trip");
    history.goal = "second durable goal";
    history.goalStatus = "active";
    history.goalStartedAt = 40;
    recordGoalSet(history, 40);
    require(history.goalHistory.length == 3,
        "reusing a completed goal text did not create a new history entry");
    writeln("PASS every goal set is retained in per-conversation history");

    ChatSession humanHelp;
    humanHelp.goal = "finish the task";
    humanHelp.goalStatus = "active";
    humanHelp.messages ~= msg("user", "Install and verify the app.");
    humanHelp.messages ~= msg("assistant",
        "I need you to provide the signing certificate before I can continue.");
    humanHelp.activeLeafId = "";
    ensureMessageGraph(humanHelp);
    require(!goalNeedsHumanInput(humanHelp),
        "unvalidated prose paused the goal");
    humanHelp.messages ~= msg("user",
        "The user action above is still required.", true);
    humanHelp.messages ~= msg("assistant",
        "I need you to provide the signing certificate before I can continue.");
    humanHelp.activeLeafId = "";
    ensureMessageGraph(humanHelp);
    require(!goalNeedsHumanInput(humanHelp),
        "repeated prose bypassed the validated input tool");
    ChatSession progressing;
    progressing.goal = "finish the task";
    progressing.goalStatus = "active";
    progressing.messages ~= msg("user", "Install and verify the app.");
    progressing.messages ~= msg("assistant",
        "Installed, ran the checks, and verified the result.");
    ensureMessageGraph(progressing);
    require(!goalNeedsHumanInput(progressing),
        "normal completion prose was mistaken for a human-help request");
    humanHelp.taskStatus = "waiting_input";
    auto input = msg("tool", "Signing identity required");
    input.toolName = "request_input";
    input.toolArgs = `{"reason":"Signing identity is absent from configuration","required_fact":"Signing identity","question":"Which signing identity should be used?","checked":["Signing configuration"],"independent_work_complete":true}`;
    humanHelp.messages ~= input;
    humanHelp.activeLeafId = "";
    ensureMessageGraph(humanHelp);
    require(goalNeedsHumanInput(humanHelp), "validated missing information did not suspend goal continuation");
    humanHelp.messages ~= msg("user", "Use the configured test identity.");
    humanHelp.activeLeafId = "";
    ensureMessageGraph(humanHelp);
    require(!goalNeedsHumanInput(humanHelp), "a user reply did not release the input boundary");
    require(humanHelp.goalStatus == "active", "waiting for input altered the user's goal");
    foreach (text; ["Hello", "What is compaction?", "Remember this reference for later.",
            "Explain how the renderer works", "Plan the migration without changing files",
            "Ship the first-message goal", "Implement the migration",
            "Fix the broken renderer"])
        require(automaticGoalRequest(text),
            "first message lost automatic goal adoption: " ~ text);
    require(!automaticGoalRequest("   "), "an empty first message became a goal");
    writeln("PASS every first message becomes the goal; validated input is recorded and a reply releases it");

    // A prose-only continuation is a stalled goal audit, not a finished turn.
    // Execution recovery and output recovery keep the same audit open until a
    // useful tool actually advances the goal.
    {
        ChatSession prose;
        prose.goal = "Reach the strict target";
        prose.goalStatus = "active";
        appendLinked(prose, msg("user", prose.goal));
        appendLinked(prose, msg("user", "Persistent goal continuation: " ~ prose.goal, true));
        appendLinked(prose, msg("assistant", "No new source change is warranted; the goal remains active."));
        require(goalAuditStalled(prose),
            "a prose-only goal continuation was not detected as stalled");

        ChatSession recovering = prose;
        appendLinked(recovering, msg("user", "Execution recovery: the outcome remains unresolved.", true));
        appendLinked(recovering, msg("assistant", "The goal remains active and incomplete."));
        require(goalAuditStalled(recovering),
            "an execution-recovery refusal cleared the goal stall");

        ChatSession retried = recovering;
        appendLinked(retried, msg("user", outputRecoveryMarker ~ "use tools", true));
        appendLinked(retried, msg("assistant", "Still refusing."));
        require(goalAuditStalled(retried),
            "an output-recovery retry cleared the goal stall without progress");

        ChatSession progressed = retried;
        ChatMessage progress = msg("tool", "42", false);
        progress.toolName = "calculate";
        progress.toolCallId = "calc-progress";
        appendLinked(progressed, progress);
        require(!goalAuditStalled(progressed),
            "useful tool progress did not clear the goal stall");
        require(goalAuditRecoveryCount(retried) == 1,
            "stalled goal recovery turns were not counted");
        ChatSession spent = retried;
        foreach (_; 0 .. 2)
        {
            appendLinked(spent, msg("user",
                outputRecoveryMarker ~ goalAuditRecoveryInstruction, true));
            appendLinked(spent, msg("assistant", "Pause the goal yourself."));
        }
        require(goalAuditRecoveryCount(spent) == 3,
            "the goal recovery turns were not counted");
        appendLinked(spent, msg("user", "New request while stalled."));
        require(goalAuditRecoveryCount(spent) == 0,
            "a new user request did not start a fresh recovery budget");
        require(goalAuditRecoveryCount(progressed) == 0,
            "useful tool progress did not reset the goal recovery budget");
    }
    // A stalled goal keeps running in the turn decision itself. The app never
    // pauses or completes the user's goal on the model's behalf: the directive
    // escalates, and the goal stays active until it validates complete or the
    // user pauses it.
    {
        ChatSession stalled;
        stalled.goal = "Deliver every requested outcome";
        stalled.goalStatus = "active";
        appendLinked(stalled, msg("user", stalled.goal));
        appendLinked(stalled, msg("user", "Persistent goal continuation: " ~ stalled.goal, true));
        appendLinked(stalled, msg("assistant",
            "Pause the active goal; this session cannot invoke goal_complete."));
        TurnPolicy policy;
        policy.toolsEnabled = true;
        // A prose-only goal turn settles. It must never restart itself: the
        // endless repetition was the reported "stuck in a loop" behaviour.
        foreach (attempt; 0 .. 6)
        {
            auto settled = decideTurn(stalled, policy);
            require(!settled.continues() && !settled.advanceGoal,
                "a stalled goal restarted the turn by itself");
            require(settled.settleGoal.length == 0,
                "settling paused or completed the user's goal");
            require(settled.taskStatus == "active",
                "a stalled goal closed its task state");
        }
        auto finalTurn = decideTurn(stalled, policy);
        require(!finalTurn.continues(),
            "a long-stalled goal kept starting turns");
        require(finalTurn.taskStatus != "completed",
            "a stalled goal fabricated completion of its work");
    }
    writeln("PASS prose-only goal turns settle as active and never restart themselves");

    foreach (definitions; [nativeOnlyToolDefinitions(), builtinToolDefinitions()])
    {
        size_t found;
        foreach (tool; definitions)
            if (tool.name == "goal_complete") ++found;
        require(found == 1, "goal_complete must be advertised exactly once");
    }
    auto accepted = executeTool(OpenCodeToolCall("g1", "goal_complete",
        `{"summary":"done","evidence":["call-1"]}`), ".");
    require(!accepted.failed, "valid goal_complete was rejected by the tool");
    auto rejected = executeTool(OpenCodeToolCall("g2", "goal_complete",
        `{"summary":"done"}`), ".");
    require(!rejected.failed, "Session-independent executor blocked answer-only completion before intent validation");
    writeln("PASS goal_complete is advertised; session settlement owns intent-dependent evidence validation");

    AgentRuntimeEvent started;
    started.kind = AgentEventKind.threadStarted;
    started.threadId = "t-goal";
    started.payloadJson =
        `{"title":"Goal","goal":"finish it","goalStatus":"paused","goalStartedAt":42,"goalTurns":3,"goalHistory":[{"text":"finish it","outcome":"paused","startedAt":42,"closedAt":0}]}`;
    auto restored = projectAgentRuntimeEvents([started]);
    require(restored.length == 1 && restored[0].goal == "finish it" &&
        restored[0].goalStatus == "paused" &&
        restored[0].goalStartedAt == 42 && restored[0].goalTurns == 3 &&
        restored[0].goalHistory.length == 1 &&
        restored[0].goalHistory[0].text == "finish it",
        "journal projection lost persistent goal state");
    writeln("PASS durable goal state survives journal projection");
    ChatSession contractOnly;
    contractOnly.contract.id = "prior-analysis";
    contractOnly.contract.intent = "analysis";
    contractOnly.contract.requestedOutcome = "Inspect the saved evidence";
    contractOnly.goal = "Deliver the replacement objective";
    resetTaskForNewGoal(contractOnly);
    require(contractOnly.taskArchive.length == 1 &&
        parseJSON(contractOnly.taskArchive[0])["taskContract"]["id"].str == "prior-analysis",
        "Replacing a goal lost an existing task contract with an empty display objective");

    // Open-ended goals require real exploration and an independent satisfaction
    // assessment grounded in that exploration; self-declared scope exclusions
    // cannot waive the user's goal.
    {
        require(goalIsOpenEnded("Work until Aurora Host live development is natural to you."),
            "an open-ended quality goal was not detected");
        require(goalIsOpenEnded("complete what's needed, work until live development feels natural"),
            "a vague work-until goal was not detected");
        require(!goalIsOpenEnded("Fix the parser crash"),
            "a concrete bugfix goal was misclassified as open-ended");
        require(!goalIsOpenEnded("Ship the goal bar"),
            "a concrete delivery goal was misclassified as open-ended");

        ChatSession openGoal;
        openGoal.id = "open-ended-goal";
        openGoal.goal = "Work until Aurora Host live development is natural to you.";
        openGoal.goalStatus = "active";
        openGoal.taskStatus = "active";
        openGoal.contract.id = "open-task";
        openGoal.contract.intent = "implementation";
        openGoal.contract.currentIntent = "implementation";
        openGoal.contract.goal = openGoal.goal;
        openGoal.contract.requestedOutcome = openGoal.goal;
        openGoal.objective = openGoal.goal;
        appendLinked(openGoal, msg("user", openGoal.goal));
        ChatMessage openEdit = msg("tool", "Changed reload behavior");
        openEdit.toolName = "edit";
        openEdit.toolArgs = `{"filePath":"scene.d"}`;
        openEdit.toolCallId = "open-edit";
        openEdit.workspaceChanged = true;
        appendLinked(openGoal, openEdit);
        ChatMessage openRead = msg("tool", "Observed scenario A");
        openRead.toolName = "read";
        openRead.toolArgs = `{"filePath":"probe-a.txt"}`;
        openRead.toolCallId = "open-read";
        appendLinked(openGoal, openRead);
        ChatMessage openRun = msg("tool", "Observed scenario B");
        openRun.toolName = "run";
        openRun.toolArgs = `{"program":"python","args":["-c","print(1)"]}`;
        openRun.toolCallId = "open-run";
        appendLinked(openGoal, openRun);

        require(goalPromptBlock(openGoal).indexOf("exploration[]") >= 0 &&
            goalPromptBlock(openGoal).indexOf("satisfaction{") >= 0,
            "open-ended goal prompt omitted exploration/satisfaction contract");

        const exploration = `[` ~
            `{"question":"Does an edited scene keep state?","probe":"Edited text and reloaded","observation":"Editor state preserved","evidence":["open-read"]},` ~
            `{"question":"Does removal and re-add restore state?","probe":"Removed and re-added a node then checked the reload","observation":"Keyed state restored","evidence":["open-run"]}` ~
            `]`;
        const satisfaction = `{"goal":"Work until Aurora Host live development is natural to you.",` ~
            `"met":true,"assessment":"Two independent reload scenarios were probed and the live-development flow is natural and verified.",` ~
            `"evidence":["open-read","open-run"]}`;

        string openArgs(string explorationJson, string satisfactionJson)
        {
            auto args = parseJSON(`{"summary":"Aurora Host live development now feels natural.","evidence":["open-edit"]}`);
            args["exploration"] = parseJSON(explorationJson);
            args["satisfaction"] = parseJSON(satisfactionJson);
            return args.toString();
        }

        const valid = assessedGoalCompletion(openGoal,
            openArgs(exploration, satisfaction));
        require(valid.length == 0,
            "a fully evidenced open-ended completion was rejected: " ~ valid);

        const missing = assessedGoalCompletion(openGoal,
            `{"summary":"Done","evidence":["open-edit"]}`);
        require(missing.indexOf("exploration") >= 0,
            "open-ended goal completed without exploration probes: " ~ missing);

        const singleExploration = `[{"question":"Q1","probe":"Did one thing","observation":"Saw one result","evidence":["open-read"]}]`;
        require(assessedGoalCompletion(openGoal,
            openArgs(singleExploration, satisfaction)).indexOf("at least 2") >= 0,
            "open-ended goal accepted a single exploration probe");

        const duplicateEvidence = `[` ~
            `{"question":"Q1","probe":"Probe one","observation":"Obs A","evidence":["open-read"]},` ~
            `{"question":"Q2","probe":"Probe two","observation":"Obs B","evidence":["open-read"]}` ~
            `]`;
        require(assessedGoalCompletion(openGoal,
            openArgs(duplicateEvidence, satisfaction)).indexOf("distinct successful evidence") >= 0,
            "two probes repeating one receipt satisfied exploration");

        const editOnly = `[` ~
            `{"question":"Q1","probe":"Probe one","observation":"Obs A","evidence":["open-edit"]},` ~
            `{"question":"Q2","probe":"Probe two","observation":"Obs B","evidence":["open-edit"]}` ~
            `]`;
        require(assessedGoalCompletion(openGoal,
            openArgs(editOnly, satisfaction)).indexOf("not only edits") >= 0,
            "edit-only exploration evidence satisfied open-ended exploration");

        const fakeExploration = `[` ~
            `{"question":"Q1","probe":"Probe one","observation":"Obs A","evidence":["made-up"]},` ~
            `{"question":"Q2","probe":"Probe two","observation":"Obs B","evidence":["open-read"]}` ~
            `]`;
        require(assessedGoalCompletion(openGoal,
            openArgs(fakeExploration, satisfaction)).indexOf("not a successful recorded result") >= 0,
            "invented exploration evidence was accepted");

        require(assessedGoalCompletion(openGoal, openArgs(exploration,
            `{"goal":"Work until it feels natural.","met":true,"assessment":"Looks natural.","evidence":["open-read"]}`))
            .indexOf("quote the original goal") >= 0,
            "satisfaction redefined the open-ended goal");
        require(assessedGoalCompletion(openGoal, openArgs(exploration,
            `{"goal":"Work until Aurora Host live development is natural to you.","met":false,"assessment":"Still shallow.","evidence":["open-read"]}`))
            .indexOf("must be true") >= 0,
            "open-ended goal accepted an unmet satisfaction assessment");
        require(assessedGoalCompletion(openGoal, openArgs(exploration,
            `{"goal":"Work until Aurora Host live development is natural to you.","met":true,"assessment":"Looks natural.","evidence":["open-edit"]}`))
            .indexOf("grounded in actual exploration") >= 0,
            "satisfaction evidence was not linked to exploration probes");

        const scopeExcluded = `{"goal":"Work until Aurora Host live development is natural to you.",` ~
            `"met":true,"assessment":"Reloads are natural; custom component identity changes remain a documented boundary outside this goal scope.",` ~
            `"evidence":["open-read","open-run"]}`;
        require(assessedGoalCompletion(openGoal,
            openArgs(exploration, scopeExcluded)).indexOf("outside scope") >= 0,
            "open-ended goal closed with a self-declared scope exclusion");

        // Reported premature completion: a continuous improvement goal
        // ("start improving ... until ...") was closed after one small edit,
        // citing one repeated exploratory receipt plus an edit, narrowing the
        // assessment to "the exercised path"/"the verified scope", and
        // admitting the stated stopping condition was never encountered.
        ChatSession processGoal;
        processGoal.id = "ongoing-improvement-goal";
        processGoal.goal = "So let's start improving the program until we hit roadblock or violate restart of the live development program then try to resolve the path of live development so it never happens again to violate.";
        processGoal.goalStatus = "active";
        processGoal.taskStatus = "active";
        processGoal.contract.id = "ongoing-task";
        processGoal.contract.intent = "implementation";
        processGoal.contract.currentIntent = "implementation";
        processGoal.contract.goal = processGoal.goal;
        processGoal.contract.requestedOutcome = processGoal.goal;
        processGoal.objective = processGoal.goal;
        appendLinked(processGoal, msg("user", processGoal.goal));
        ChatMessage processEdit = msg("tool", "Changed the live scene and controller");
        processEdit.toolName = "edit";
        processEdit.toolArgs = `{"filePath":"scene.d"}`;
        processEdit.toolCallId = "process-edit";
        processEdit.workspaceChanged = true;
        appendLinked(processGoal, processEdit);
        ChatMessage processRead = msg("tool", "Observed the reload scenario");
        processRead.toolName = "read";
        processRead.toolArgs = `{"filePath":"probe.txt"}`;
        processRead.toolCallId = "process-read";
        appendLinked(processGoal, processRead);
        ChatMessage processRun = msg("tool", "Exercised the live development path");
        processRun.toolName = "run";
        processRun.toolArgs = `{"program":"python","args":["-c","print(1)"]}`;
        processRun.toolCallId = "process-run";
        appendLinked(processGoal, processRun);

        require(goalIsOpenEnded(processGoal.goal),
            "the reported continuous improvement goal was not open-ended");
        require(goalPromptBlock(processGoal).indexOf("ongoing process") >= 0,
            "the open-ended goal prompt omitted the ongoing-process stopping condition");

        string processArgs(string explorationJson, string satisfactionJson)
        {
            auto args = parseJSON(`{"summary":"Improved the live development path toward the goal.","evidence":["process-edit"]}`);
            args["exploration"] = parseJSON(explorationJson);
            args["satisfaction"] = parseJSON(satisfactionJson);
            return args.toString();
        }

        const twoProbes = `[` ~
            `{"question":"Does live development preserve the host?","probe":"Attached read-only and reloaded scene and controller live","observation":"Host PID stayed the same and state was preserved","evidence":["process-read"]},` ~
            `{"question":"Does verify refuse a live host?","probe":"Ran the verifier while the live host was running","observation":"verify refused and the host stayed responsive","evidence":["process-run"]}` ~
            `]`;
        const repeatedReceipt = `[` ~
            `{"question":"Does live reload keep state?","probe":"Edited live and reloaded","observation":"PID and state preserved","evidence":["process-edit","process-run"]},` ~
            `{"question":"Does verify refuse the live host?","probe":"Ran verify while live","observation":"verify refused","evidence":["process-run"]},` ~
            `{"question":"Does removal hit zero?","probe":"Removed items until zero","observation":"Button disabled at zero","evidence":["process-run"]}` ~
            `]`;
        const repeatedSatisfaction = `{"goal":"` ~ processGoal.goal ~ `","met":true,` ~
            `"assessment":"Improved the app live and verified the path.","evidence":["process-read","process-run"]}`;
        require(assessedGoalCompletion(processGoal, processArgs(repeatedReceipt, repeatedSatisfaction))
            .indexOf("distinct successful evidence") >= 0,
            "one repeated exploratory receipt plus an edit satisfied open-ended exploration");

        const narrowed = `{"goal":"` ~ processGoal.goal ~ `","met":true,` ~
            `"assessment":"Delivered a live improvement while the host stayed alive; the outcome is achievable within the exercised live-development path and the verified scope.",` ~
            `"evidence":["process-read","process-run"]}`;
        require(assessedGoalCompletion(processGoal, processArgs(twoProbes, narrowed))
            .indexOf("outside scope") >= 0,
            "a process goal closed by narrowing its scope to the exercised path and verified scope");

        const reportedNarrowed = `{"goal":"` ~ processGoal.goal ~ `","met":true,` ~
            `"assessment":"Delivered a live improvement while the host stayed alive, so no restart violation was encountered or needed in the exercised live-development path. No unresolved roadblock remains in the verified scope.",` ~
            `"evidence":["process-read","process-run"]}`;
        require(assessedGoalCompletion(processGoal, processArgs(twoProbes, reportedNarrowed))
            .indexOf("stopping condition") >= 0,
            "the reported narrowed process assessment was accepted");

        const notReached = `{"goal":"` ~ processGoal.goal ~ `","met":true,` ~
            `"assessment":"Delivered an incremental live improvement and confirmed the verifier refuses during live development; no restart violation was encountered or needed.",` ~
            `"evidence":["process-read","process-run"]}`;
        require(assessedGoalCompletion(processGoal, processArgs(twoProbes, notReached))
            .indexOf("stopping condition") >= 0,
            "a continuous improvement goal closed while its stopping condition was never reached");

        const reached = `{"goal":"` ~ processGoal.goal ~ `","met":true,` ~
            `"assessment":"Hit the live reload roadblock that restarted the host, then fixed the live-development path so reload keeps the same host PID and the guard prevents violations; verified the repair with a current check.",` ~
            `"evidence":["process-read","process-run"]}`;
        const reachedError = assessedGoalCompletion(processGoal, processArgs(twoProbes, reached));
        require(reachedError.length == 0,
            "a process goal whose stopping condition was reached and resolved was rejected: " ~ reachedError);

        // Settlement must refuse the reported call and leave the goal active.
        OpenCodeEvent prematureProcess;
        prematureProcess.toolName = "goal_complete";
        prematureProcess.toolCallId = "call-premature-process";
        ToolResultPolicy processPolicy;
        const refusedProcess = settleToolResult(processGoal, prematureProcess,
            processArgs(repeatedReceipt, repeatedSatisfaction), processPolicy);
        require(refusedProcess.message.failed &&
            refusedProcess.message.content.indexOf("distinct successful evidence") >= 0 &&
            processGoal.goalStatus == "active" && processGoal.taskStatus == "active",
            "premature process-goal completion was accepted or closed the goal: " ~ refusedProcess.message.content);

        foreach (definitions; [nativeOnlyToolDefinitions(), builtinToolDefinitions()])
            foreach (tool; definitions)
                if (tool.name == "goal_complete")
                {
                    const schema = parseJSON(tool.parametersJson);
                    auto properties = schema["properties"].object;
                    require("exploration" in properties && "satisfaction" in properties,
                        "goal_complete schema omitted open-ended exploration/satisfaction fields");
                }
    }
    writeln("goal mode contracts passed");
    return 0;
}
