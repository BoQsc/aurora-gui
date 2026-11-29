module goal_followup_contracts;

import auroraopencode.core;
import auroraopencode.taskflow;
import auroraopencode.taskpolicy : requiredEvidence;
import auroraopencode.requestintent;
import auroraopencode.contextpolicy : durableTaskPrompt, currentResponseRequest;
import auroraopencode.executioncontrol : executionState, executionShouldContinue;
import auroraopencode.turnpolicy : decideTurn, TurnAction, TurnPolicy;
import auroraopencode.goalmode : goalCompletionError;
import auroraopencode.goalmode : goalContinuationActive, goalContinuationInstruction;
import auroraopencode.requestpolicy : RequestPolicy, prepareAgentRequest;
import auroraopencode.numericalgrounding : numericalProbeMissing, numericalProbeContext, numericalGroundingInstruction;
import auroraopencode.answercontract : normalizedJsonAnswer;
import auroraopencode.numericalclaims : unobservedNumericalClaim;
import auroraopencode.goalmutation : restoreGoalTask;
import std.conv : to;
import std.process : environment;
import std.stdio : writeln;
import std.string : indexOf;

size_t failures, projects;
void check(bool okay, string label)
{
    if (!okay) { ++failures; writeln("FAIL ", label); }
}

void add(ref ChatSession s, string role, string text, string tool = "", bool internal = false)
{
    ChatMessage m; m.id = "m" ~ to!string(s.messages.length); m.parentId = s.activeLeafId;
    m.role = role; m.content = text; m.toolName = tool; m.internal = internal;
    if (tool.length) { m.toolCallId = "call-" ~ m.id; m.toolArgs = `{"filePath":"parser.py"}`; }
    s.messages ~= m; s.activeLeafId = m.id;
    if (role == "user" && !internal) acceptTaskRequest(s, text, m.id);
}

ChatSession project()
{
    ChatSession s;
    s.id = "goal-followup-" ~ to!string(++projects);
    add(s, "user", "Implement the parser in parser.py and verify its behavior.");
    s.goal = s.objective; s.goalStatus = "active"; s.contract.goal = s.goal;
    s.contract.constraints = ["Keep the public API"];
    s.taskSteps = [TaskStep("Implement parser", "pending", "parser", "edit")];
    TaskWorkItem item; item.required = true;
    item.step = TaskStep("Verify quoted fields", "pending", "quoted", "verify");
    s.contract.workItems = [item];
    s.verificationStatus = "required";
    return s;
}

TurnPolicy policy() { TurnPolicy p; p.toolsEnabled = true; return p; }

void admit(ref ChatSession s)
{
    RequestPolicy p; p.toolsEnabled = true;
    p.availableTools = [OpenCodeToolDef("read", "Read", "{}"), OpenCodeToolDef("edit", "Edit", "{}"),
        OpenCodeToolDef("run", "Run", "{}"), OpenCodeToolDef("verify", "Verify", "{}"),
        OpenCodeToolDef("goal_complete", "Complete", "{}")];
    check(prepareAgentRequest(s, p).tools.length == p.availableTools.length,
        "admitted goal work retains its tools");
}

void namedCheck(ref ChatSession s, bool failed, string selector = "tests.test_parser.Quotes.test_embedded")
{
    add(s, "tool", failed ? "AssertionError: quoted fields differ" : "All assertions passed", "run");
    auto m = &s.messages[$-1];
    m.failed = failed; m.verificationScope = s.verificationScope = "followup-workspace|1";
    m.verificationCheck = "verify:tests";
    m.toolArgs = `{"program":"python","args":["-B","-m","unittest","` ~ selector ~ `"],"check":"tests"}`;
    s.verificationStatus = failed ? "failed" : "passed";
}

void finishPlan(ref ChatSession s)
{
    foreach (ref step; s.taskSteps) step.status = "completed";
    foreach (ref item; s.contract.workItems) item.step.status = "completed";
}

void complete(ref ChatSession s)
{
    import task_delivery_support : deliveryAssessment;
    import auroraopencode.taskstate : applyTaskControl;
    const call = s.messages[$-1].toolCallId;
    add(s, "assistant", "The parser and its checks are complete.");
    auto assessment=deliveryAssessment(s,call);
    const error = goalCompletionError(s, assessment.toString());
    check(!error.length, "verified goal completes: " ~ error);
    if (error.length) return;
    // Apply the accepted completion as the owner would; this fixture models
    // policy and trusted receipts, without a provider or a production process.
    s.goalStatus = s.taskStatus = "completed";
    add(s, "tool", "Goal completed", "goal_complete");
    applyTaskControl(s,assessment.toString(),s.messages[$-1].toolCallId);
    add(s, "assistant", "The goal is complete.");
    const end = decideTurn(s, policy());
    check(end.action == TurnAction.settle && end.taskStatus == "completed" && !end.continues(),
        "accepted goal completion settles without another continuation");
}

int main()
{
    environment["AURORA_STRICT_PLAN"] = "0";
    foreach (status; ["active", "completed"])
    {
        auto s = project(); s.taskStatus = status; s.verificationStatus = "passed";
        const original = s.contract;
        const steps = s.taskSteps.dup;
        add(s, "user", "Research the quoting rules in README.md.");
        check(s.contract.id == original.id && s.objective == original.requestedOutcome &&
            s.taskSteps == steps && s.contract.workItems == original.workItems &&
            s.contract.constraints == original.constraints && s.verificationStatus == "passed" &&
            !s.taskArchive.length, "research preserves the active goal's " ~ status ~ " task state");
    }

    foreach (reply; ["Tell me a joke.", "Explain the current approach.", "Summarize the findings."])
    {
        auto s = project(); const original = s.contract.id;
        add(s, "user", reply); add(s, "assistant", "The requested side answer.");
        const next = decideTurn(s, policy());
        check(next.action == TurnAction.request && next.advanceGoal && s.contract.id == original,
            "ordinary reply returns to the unfinished goal: " ~ reply);
    }

    auto research = project(); const original = research.contract.id;
    add(research, "user", "Research the quoting rules in README.md.");
    add(research, "tool", "Documented quoting rules", "read");
    add(research, "assistant", "The research is complete; implementation remains.");
    auto next = decideTurn(research, policy());
    check(next.action == TurnAction.request && next.advanceGoal, "research schedules the goal automatically");
    add(research, "user", next.guidance, "", true);
    add(research, "tool", "Inspected the implementation target", "read");
    check(!taskInvestigation(research), "goal continuation leaves the answered research scope");
    check(requiredEvidence(research) == ["tests"], "goal continuation restores implementation verification");
    const prompt = durableTaskPrompt(research, true);
    check(prompt.indexOf("Do not repeat that answer") >= 0 &&
        prompt.indexOf("The latest request asks for an explanation") < 0,
        "goal phase survives intermediate tool results without replaying research");
    const state = executionState(research);
    check(executionShouldContinue(research, true, state),
        "goal phase enforces its unfinished implementation outcomes");
    ChatSession restored = research;
    restoreActiveTaskState(restored, activeTaskStateJson(research));
    check(restored.contract.id == original && !taskInvestigation(restored) &&
        durableTaskPrompt(restored, true).indexOf("Do not repeat that answer") >= 0,
        "restart retains goal scope and parent work");

    foreach (boundary; ["Only explain the findings; do not edit files.", "Hold the work for now.",
            "Return only one JSON object; do not edit files.", "Do not edit files. Return only JSON."])
    {
        auto s = project(); const work = s.contract.workItems.dup;
        add(s, "user", boundary); add(s, "assistant", "The requested limited answer.");
        const limited = decideTurn(s, policy());
        check(!limited.continues() && !limited.advanceGoal && s.goalStatus == "active" &&
            s.contract.workItems == work && s.verificationStatus == "required",
            "explicit boundary retains work without overriding the user: " ~ boundary);
        check(durableTaskPrompt(s, true).indexOf("Do not repeat that answer") < 0,
            "explicit boundary is not presented as authorization to resume");
        add(s, "user", "Continue the task."); add(s, "assistant", "Continuing the parser work.");
        check(decideTurn(s, policy()).continues(), "explicit resume continues the retained work");
    }

    auto approval = project();
    add(approval, "tool", "An earlier implementation edit", "edit");
    approval.verificationStatus = "passed";
    add(approval, "user", "Research the remaining issue.");
    add(approval, "tool", "A second change is needed", "read");
    add(approval, "assistant", "The remaining fix needs a new edit and verification.");
    add(approval, "user", "Go ahead");
    check(!taskHasActionEvidence(approval), "approval cannot reuse a pre-research edit");
    check(approval.verificationStatus == "required", "approval renews the implementation check");
    check(goalCompletionError(approval, `{"summary":"Done"}`).length > 0,
        "old passing verification cannot complete newly approved work");

    auto completed = project(); completed.taskStatus = "completed"; completed.verificationStatus = "passed";
    add(completed, "user", "Continue the task.");
    check(completed.contract.currentIntent == "continuation" && completed.taskStatus == "active",
        "continue belongs to the active goal even when its last local task completed");

    ChatSession upgraded;
    add(upgraded, "user", "Research the parser design.");
    upgraded.goal = upgraded.objective; upgraded.goalStatus = "active"; upgraded.contract.goal = upgraded.goal;
    add(upgraded, "tool", "Research findings", "read");
    add(upgraded, "assistant", "Research findings are ready.");
    add(upgraded, "user", "Implement the parser in parser.py and verify it.");
    add(upgraded, "assistant", "Implementation is still pending.");
    const upgrade = decideTurn(upgraded, policy());
    check(upgrade.continues() && upgrade.advanceGoal && upgrade.settleGoal.length == 0,
        "implementation amendment upgrades an answer-shaped active goal");
    check(goalCompletionError(upgraded, `{"summary":"Done"}`).length > 0,
        "an amended research goal cannot complete from a bare reply");
    add(upgraded, "tool", "Parser implemented", "edit");
    namedCheck(upgraded, false); finishPlan(upgraded); complete(upgraded);

    auto lifted = project();
    add(lifted, "user", "Do not edit files. Then implement the parser fix and verify it.");
    add(lifted, "assistant", "The new implementation remains pending.");
    check(decideTurn(lifted, policy()).advanceGoal,
        "a later implementation directive lifts the earlier read-only scope");

    foreach (status; ["active", "completed"])
        foreach (verification; ["required", "failed", "passed"])
            foreach (question; ["Tell me a joke.", "Explain the current approach.",
                    "Summarize the findings.", "Research the quoting rules in README.md."])
    {
        auto s = project(); s.taskStatus = status; s.verificationStatus = verification;
        add(s, "tool", "An earlier component edit", "edit");
        const anchor = s.contract.id;
        const work = s.contract.workItems.dup;
        add(s, "user", question);
        add(s, "assistant", "Provider failed with HTTP 503"); s.messages[$-1].failed = true;
        add(s, "tool", "Temporary filesystem startup failure", "read"); s.messages[$-1].failed = true;
        add(s, "tool", "Observed requested source", "read");
        add(s, "assistant", "The requested side answer is ready.");
        const back = decideTurn(s, policy());
        check(back.continues() && back.advanceGoal && s.contract.id == anchor &&
            s.contract.workItems == work && s.verificationStatus == verification && !s.taskArchive.length,
            "reply/research preserves work and returns automatically across saved statuses");
        add(s, "user", back.guidance, "", true); admit(s);
        add(s, "tool", "Observed the next implementation target", "read");
        ChatSession saved = s; restoreActiveTaskState(saved, activeTaskStateJson(s));
        check(goalContinuationActive(saved) && !taskInvestigation(saved) &&
            saved.contract.id == anchor && saved.contract.workItems == work,
            "tool progress and restoration preserve the resumed phase");
        add(s, "user", "Fix quoted-field handling in parser.py and verify it.");
        check(!goalContinuationActive(s) && s.contract.id == anchor && !taskHasActionEvidence(s),
            "new edit steering ends the old goal phase and needs fresh action");
        add(s, "tool", "Transient edit failure", "edit"); s.messages[$-1].failed = true;
        check(!taskHasActionEvidence(s), "failed edits do not supply completion evidence");
        add(s, "tool", "Parser updated", "edit"); s.messages[$-1].workspaceChanged = true;
        s.verificationStatus = "required";
        namedCheck(s, true);
        add(s, "assistant", "The check still fails.");
        check(decideTurn(s, policy()).continues() && s.verificationStatus == "failed",
            "a real failed check keeps implementation work progressing");
        namedCheck(s, false); finishPlan(s); complete(s);
    }

    auto retained = project();
    add(retained, "tool", "Parser implementation delivered", "edit");
    namedCheck(retained, false); finishPlan(retained);
    const proof = retained.messages[$-1].toolCallId;
    add(retained, "user", "Summarize the findings.");
    add(retained, "assistant", "The implementation and check are complete.");
    const close = decideTurn(retained, policy()); add(retained, "user", close.guidance, "", true); admit(retained);
    check(!executionState(retained).verificationRequired &&
        !goalCompletionError(retained, `{"summary":"Parser implemented and verified","evidence":["` ~ proof ~ `"]}`).length,
        "a side reply does not repeat already completed edits or verification");

    auto stale = project();
    add(stale, "tool", "Old implementation", "edit"); const oldEdit = stale.messages[$-1].toolCallId;
    add(stale, "user", "Research the remaining issue."); add(stale, "assistant", "Further work is proposed.");
    add(stale, "user", "Go ahead"); finishPlan(stale); stale.verificationStatus = "passed";
    check(goalCompletionError(stale, `{"summary":"Done","evidence":["` ~ oldEdit ~ `"]}`).length > 0,
        "a passing flag and old receipt do not replace a newly approved action");
    namedCheck(stale, false);
    check(taskHasActionEvidence(stale), "a fresh approved behavior check does not require a gratuitous edit");
    complete(stale);

    auto failed = project(); namedCheck(failed, true);
    add(failed, "user", "Research the quoting documentation.");
    add(failed, "tool", "Documentation", "read"); add(failed, "assistant", "The research is complete.");
    const resume = decideTurn(failed, policy()); add(failed, "user", resume.guidance, "", true); admit(failed);
    check(executionState(failed).pendingChecks.indexOf("tests.test_parser.Quotes.test_embedded") >= 0,
        "goal resumption retains named failures from before the side request");
    namedCheck(failed, false, "tests.test_parser.Other.test_other"); failed.verificationStatus = "failed";
    check(executionState(failed).pendingChecks.indexOf("tests.test_parser.Quotes.test_embedded") >= 0,
        "an unrelated passing check cannot erase the inherited named failure");
    namedCheck(failed, false);
    check(!executionState(failed).pendingChecks.length, "the matching check resolves its inherited failure");

    auto numeric = project();
    add(numeric, "user", "Inspect invoice.py and independently calculate its current result for 49.");
    add(numeric, "assistant", `{"actual":"48.60"}`);
    check(numericalProbeMissing(numeric) && decideTurn(numeric, policy()).continues(),
        "a numeric side answer needs real execution before returning to the goal");
    add(numeric, "tool", "48.60", "run");
    numeric.messages[$-1].toolArgs = `{"program":"python","args":["-B","-c","import invoice; print(invoice.total(49,True))"]}`;
    add(numeric, "assistant", `{"actual":"48.60"}`);
    check(!numericalProbeMissing(numeric) && numericalProbeContext(numeric).length > 0,
        "the completed numeric answer has an observation handoff");
    const answered = decideTurn(numeric, policy()); add(numeric, "user", answered.guidance, "", true); admit(numeric);
    add(numeric, "tool", "Inspected the next parser target", "read");
    check(!numericalProbeContext(numeric).length,
        "resumed goal work does not keep formatting the previous numeric answer");
    RequestPolicy numericPolicy; numericPolicy.toolsEnabled = true;
    numericPolicy.availableTools = [OpenCodeToolDef("run", "Run", "{}")];
    const numericWork = prepareAgentRequest(numeric, numericPolicy);
    check(numericWork.messages[0].content.indexOf(numericalGroundingInstruction) < 0 &&
        currentResponseRequest(numeric) == numeric.goal,
        "the new request contract does not re-demand a completed side calculation");
    add(numeric, "assistant", `{"actual":"999.00"}`);
    check(unobservedNumericalClaim(numeric).length > 0 && decideTurn(numeric, policy()).continues(),
        "new unobserved numerical claims remain blocked during goal work");

    auto formatted = project();
    add(formatted, "user", "Research the quoting rules. Return only one JSON object.");
    add(formatted, "tool", "Quoting rules", "read"); add(formatted, "assistant", `{"rule":"quoted fields"}`);
    check(currentResponseRequest(formatted).indexOf("Return only one JSON") >= 0,
        "the side request keeps its own response format until answered");
    const formattedNext = decideTurn(formatted, policy());
    add(formatted, "user", formattedNext.guidance, "", true); admit(formatted);
    check(currentResponseRequest(formatted) == formatted.goal,
        "goal work restores the goal's response contract");
    formatted.goalStatus = "completed";
    const result = "The goal is verified.\n{\"ok\":true}";
    check(normalizedJsonAnswer(currentResponseRequest(formatted), result) == result,
        "a side JSON request cannot trim the completed goal's final answer");
    add(formatted, "user", "Return only one JSON object.");
    check(normalizedJsonAnswer(currentResponseRequest(formatted), result) == `{"ok":true}`,
        "a new JSON request after goal completion still gets exact formatting");

    auto manual = project(); add(manual, "user", "Only explain the findings; do not edit files.");
    add(manual, "assistant", "The requested limited answer.");
    add(manual, "user", "The user resumed the saved persistent goal.\n" ~ goalContinuationInstruction(manual), "", true);
    admit(manual);
    check(goalContinuationActive(manual) && executionState(manual).remaining.length &&
        durableTaskPrompt(manual, true).indexOf("Do not repeat that answer") >= 0,
        "an explicit goal-resume control lifts the old side restriction");
    manual.queuedGuidance = ["Only summarize; do not edit files."];
    check(!goalContinuationActive(manual), "new queued human steering supersedes an older goal phase");
    manual.queuedGuidance = null;
    add(manual, "user", "Only summarize; do not edit files.");
    add(manual, "assistant", "The limited summary.");
    check(!goalContinuationActive(manual) && !decideTurn(manual, policy()).continues(),
        "a later read-only user request is not overridden by an old resume marker");

    auto updated = project();
    add(updated, "user", "Only explain the findings; do not edit files.");
    add(updated, "assistant", "The limited answer.");
    add(updated, "user", "The user updated the persistent goal:\n" ~ updated.goal, "", true);
    admit(updated);
    check(goalContinuationActive(updated) && decideTurn(updated, policy()).continues(),
        "an explicit goal update supersedes the earlier side restriction");

    auto separate = project(); initializeLegacyTask(separate);
    const originalTask = activeTaskStateJson(separate);
    const originalGoal = separate.goal;
    add(separate, "user", "New task: Write a haiku.");
    add(separate, "assistant", "Rain taps the window.");
    check(separate.goalStatus == "paused" && separate.taskArchive.length == 1 &&
        separate.taskArchive[0] == originalTask && separate.contract.goal != originalGoal &&
        !decideTurn(separate, policy()).continues(),
        "an explicitly separate reply task suspends and preserves the original goal");
    separate.goalStatus = "active"; restoreGoalTask(separate);
    add(separate, "user", "The user resumed the saved persistent goal.\n" ~ goalContinuationInstruction(separate), "", true);
    admit(separate);
    check(separate.objective == originalGoal && separate.contract.goal == originalGoal &&
        separate.contract.workItems.length == 1 && separate.verificationStatus == "required" &&
        decideTurn(separate, policy()).continues(),
        "resuming the saved goal restores its own ledger and verification");

    writeln("MULTI-TURN failures=", failures);
    assert(failures == 0, "Active-goal follow-ups lost work, scope or evidence");
    return 0;
}
