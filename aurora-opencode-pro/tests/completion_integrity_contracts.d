module completion_integrity_contracts;

import auroraopencode.core;
import auroraopencode.conversationcodec : decodeSessionMetadata, decodeMessages;
import auroraopencode.requestintent;
import auroraopencode.taskflow;
import auroraopencode.taskmutation : applyTaskPlan;
import auroraopencode.taskpolicy : verificationCoverage, verificationScope, requiredEvidence, satisfiesEvidence;
import auroraopencode.toolsettlement;
import auroraopencode.opencode_client : OpenCodeEvent;
import auroraopencode.contextpolicy : durableTaskPrompt;
import auroraopencode.turnpolicy : TurnPolicy, TurnAction, decideTurn;
import auroraopencode.executioncontrol : executionState;
import auroraopencode.verificationrecipe : runVerificationRecipe, VerificationRun;

import std.algorithm : canFind;
import std.conv : to;
import std.file : mkdirRecurse, write, readText;
import std.json : JSONValue, parseJSON;
import std.path : absolutePath;
import std.stdio : writeln;

enum revision = "revision and re-envision so the program feels complete and is complete lit e";
enum missing = "I still see many features of even regular program missing.";
enum plan = `{"plan":[{"step":"Inventory the reference program and remaining gaps","status":"in_progress"}]}`;
string workspace, checkedArguments, checkedOutput;

void add(ref ChatSession s, ChatMessage m)
{
    if (!m.id.length) m.id = "fixture-" ~ to!string(s.messages.length);
    m.parentId = s.activeLeafId; s.activeLeafId = m.id; s.messages ~= m;
}
void user(ref ChatSession s, string text)
{
    ChatMessage m; m.role = "user"; m.content = text; add(s, m);
    acceptTaskRequest(s, text, s.activeLeafId);
}
void reply(ref ChatSession s, string text)
{
    ChatMessage m; m.role = "assistant"; m.content = text; add(s, m);
}
void tool(ref ChatSession s, string name, string text, string arguments = "{}", bool checked = false)
{
    OpenCodeEvent event; event.toolName = name; event.toolCallId = "call-" ~ to!string(s.messages.length);
    event.text = text;
    if (checked)
    {
        event.verificationWorkspace = workspace; event.verificationPassed = true;
        event.verificationExitCode = 0; event.verificationCheck = "verify:tests";
    }
    const oldStatus = s.verificationStatus, oldScope = s.verificationScope;
    const p = ToolResultPolicy(false, workspace, workspace, "now", 1);
    auto settled = settleToolResult(s, event, arguments, p);
    assert(!settled.message.failed, settled.message.content);
    add(s, settled.message);
    if (name == "update_plan") applyTaskPlan(s, arguments);
    advanceToolTaskState(s, settled, event, arguments, oldStatus, oldScope);
}
ChatSession completed()
{
    ChatSession s; s.id = "completion-integrity";
    user(s, "Resolve all these problems in the Lite program and verify the delivered behavior.");
    s.contract.workspace = workspace; s.verificationScope = verificationScope(workspace, 1);
    tool(s, "edit", "Implemented chat basics.");
    tool(s, "verify", checkedOutput, checkedArguments, true);
    s.taskSteps = [TaskStep("Chat basics", "completed", "basics", "edit")];
    s.taskStatus = "completed";
    assert(s.verificationStatus == "passed" && verificationCoverage(s) == "verify:tests");
    reply(s, "The program is complete; tools and workspace behavior are out of scope.");
    return s;
}
void dispute(ref ChatSession s, string text)
{
    const original = s.contract.id;
    user(s, text);
    assert(s.contract.id == original && s.contract.currentIntent == "continuation" &&
        s.verificationStatus == "required", "Completion dispute lost its owner or verification obligation: " ~ text ~ " / " ~ s.contract.intent ~ "/" ~ s.contract.currentIntent ~ "/" ~ s.verificationStatus);
    const oldCall = s.messages[2].toolCallId;
    tool(s, "update_plan", "", plan);
    assert(s.verificationStatus == "required" && verificationCoverage(s) == "verify:",
        "Plan bookkeeping resurrected a check contradicted by the user: " ~ text);
    const evidence = taskEvidenceIndex(s);
    if (oldCall.length && oldCall in evidence)
        assert(!evidence[oldCall].canFind("verify-current|"), "Old receipt was advertised as current");
    foreach (name; ["read", "read_plan", "read_history"])
        tool(s, name, "Previously saved information", name == "read" ? `{"filePath":"deliverable.txt"}` : "{}");
    reply(s, "I updated the expectations. This is now complete.");
    TurnPolicy tp; tp.toolsEnabled = true;
    const disputed = decideTurn(s, tp);
    assert(s.verificationStatus == "required" && !taskHasActionEvidence(s) &&
        disputed.taskStatus != "completed",
        "A revised checklist or repeated final answer completed disputed work");
    // The checklist is still open, so the task stays active for Continue; the
    // settled reply must not auto-start another round after the final answer.
    assert(disputed.action == TurnAction.settle &&
        disputed.guidance.length == 0 && disputed.taskStatus == "active",
        "A disputed final answer auto-continued or reported the open plan complete");
}

int main(string[] args)
{
    workspace = absolutePath("completion-integrity-workspace"); mkdirRecurse(workspace);
    write(absolutePath("completion-integrity-workspace/deliverable.txt"), "unchanged delivered bytes");
    checkedArguments = `{"inputs":["deliverable.txt"],"steps":[{"kind":"tests","command":{"program":"fixture-checker"}}]}`;
    const checked = runVerificationRecipe(checkedArguments, workspace,
        (JSONValue) => VerificationRun("Fixture behavior checked", false, false));
    assert(checked.passed, checked.output); checkedOutput = checked.output;

    foreach (text; [missing, "You omitted the original requirements.",
        "This program is incomplete.", "Your implementation has unfinished deliverables.",
        "Many required features are still missing.", "There are missing keyboard workflows."])
    {
        auto s = completed(); dispute(s, text);
        // Unchanged artifact bytes remain reusable, but the disputed behavioral
        // claim requires a new check. A real no-change finding need not edit.
        auto report = parseJSON(checkedOutput); report["noChangeNeeded"] = true;
        tool(s, "verify", report.toString(), checkedArguments, true);
        assert(s.verificationStatus == "passed" && taskHasActionEvidence(s) &&
            satisfiesEvidence(verificationCoverage(s), requiredEvidence(s)),
            "Fresh behavioral evidence could not resolve a correction without a fake edit");
        import task_delivery_support : deliveryAssessment;
        import auroraopencode.taskstate : taskControlError;
        const assessment = deliveryAssessment(s, s.messages[$ - 1].toolCallId).toString();
        assert(taskControlError(s, assessment).length,
            "Completion was accepted while a planned outcome was still open");
        // Reconciling the recorded plan is what makes the verified delivery
        // completable; an open checklist keeps the work open.
        tool(s, "update_plan", "", `{"replace_entire_plan":true,"explanation":"The inventory found no further gaps; the verified delivery is complete.","plan":[{"step":"Inventory the reference program and remaining gaps","status":"completed"}]}`);
        assert(!taskControlError(s, assessment).length, taskControlError(s, assessment));
        tool(s,"task","Assessment", assessment);
        reply(s, "The reported behavior was checked and the recorded work is complete.");
        TurnPolicy tp; tp.toolsEnabled = true;
        assert(decideTurn(s, tp).action == TurnAction.settle,
            "Verified work required handholding or an unnecessary extra round: " ~
            executionState(s).remaining ~ " | steps=" ~ to!string(s.taskSteps.length));
    }
    foreach (text; ["Did you resolve all expectations?", "Which requirements are complete?",
        "Explain the missing features; do not edit files.", "Tell me a joke."])
    {
        auto s = completed(); const owner = s.contract.id; user(s, text);
        if (s.contract.id == owner)
            assert(verificationCoverage(s) == "verify:tests", "A side reply discarded valid behavioral evidence: " ~ text);
        else
        {
            assert(s.taskArchive.length, "New answer scope discarded the preceding task");
            const previous = parseJSON(s.taskArchive[$-1]);
            assert(previous["verificationStatus"].str == "passed", "Answer scope invalidated archived verification");
        }
    }
    auto efficiency = completed();
    user(efficiency, "You keep testing things that are already known.");
    assert(efficiency.contract.currentIntent == "continuation" && efficiency.verificationStatus == "passed" &&
        verificationCoverage(efficiency) == "verify:tests", "Process feedback forced redundant behavioral checks");
    foreach (text; ["Explain how to re-envision this program.", "Translate this: revise the program.",
        "What is a software revision?", "Hypothetically, this program is incomplete."])
        assert(!artifactChangeRequested(text) && !verificationDisputedRequest(text),
            "A reply or hypothetical authorized artifact revision: " ~ text);
    foreach (text; [revision, "Rework the application so its required workflows are complete.",
        "Overhaul the program and deliver its remaining requirements.", "Revise this project to fulfil the original requirements."])
    {
        auto s = completed(); const original = s.contract.id;
        user(s, text);
        assert(requestIntent(text) == RequestIntent.implementation && artifactChangeRequested(text) &&
            s.contract.id == original && s.contract.intent == "implementation" && !s.taskArchive.length,
            "Product revision became analysis or lost the adopted scope: " ~ text);
    }
    auto legacy = completed();
    legacy.contract.requestedOutcome = legacy.objective = revision;
    legacy.messages[0].content = revision;
    legacy.contract.intent = legacy.contract.currentIntent = "analysis";
    user(legacy, missing);
    assert(legacy.contract.intent == "implementation" && legacy.verificationStatus == "required",
        "A restored misclassified implementation retained an observation exemption");
    assert(durableTaskPrompt(legacy, true).canFind("User scope "),
        "Broad completion work has no grounded capability-completeness guidance");

    if (args.length == 3)
    {
        const saved = parseJSON(readText(args[1])); ChatSession actual;
        decodeSessionMetadata(saved, actual); decodeMessages(saved["messages"], actual);
        size_t target = actual.messages.length;
        foreach (i, m; actual.messages) if (m.id == args[2]) { target = i; break; }
        assert(target < actual.messages.length && actual.messages[target].role == "user");
        for (auto before = target; before > 0;)
        {
            const ref m = actual.messages[--before];
            if (m.taskStateJson.length) { restoreActiveTaskState(actual, m.taskStateJson); break; }
        }
        const request = actual.messages[target]; actual.messages = actual.messages[0 .. target + 1];
        actual.activeLeafId = request.id;
        acceptTaskRequest(actual, request.content, request.id);
        assert(actual.contract.intent == "implementation" && actual.contract.currentIntent == "continuation" &&
            actual.verificationStatus == "required");
        const reference = referencedTaskScope(actual);
        assert(reference.content.length, "The real product revision lost the finding it amends");
        tool(actual, "update_plan", "", plan);
        assert(actual.verificationStatus == "required" && verificationCoverage(actual) == "verify:",
            "The real saved correction borrowed a pre-complaint passing receipt");
        writeln("PASS saved correction ", request.id, " intent=", actual.contract.intent,
            " currentIntent=", actual.contract.currentIntent, " verification=", actual.verificationStatus,
            " scopeSource=", reference.sourceId);
    }
    writeln("PASS disputed receipts, bookkeeping, fresh checks, bounded replies, revisions and restoration");
    return 0;
}
