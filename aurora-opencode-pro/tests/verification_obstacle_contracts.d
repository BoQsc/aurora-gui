module verification_obstacle_contracts;

// A passing current check did not settle a task while an earlier failed ad hoc
// check stayed pending, and the completion gate reported only the generic
// verification status. The model then retried the same assessment instead of
// repairing the recorded invocation. These contracts keep the obligation
// enforced but make it visible and actionable before the next decision.
import auroraopencode.core;
import auroraopencode.opencode_client : OpenCodeEvent;
import auroraopencode.requestpolicy : RequestPolicy, prepareAgentRequest;
import auroraopencode.taskflow;
import auroraopencode.taskpolicy : verificationScope;
import auroraopencode.taskstate : taskControlError;
import auroraopencode.toolsettlement : ToolResultPolicy, settleToolResult, advanceToolTaskState;
import auroraopencode.verificationrecipe : runVerificationRecipe, VerificationRun;
import auroraopencode.verificationstate : reconcileTaskVerification;
import auroraopencode.executioncontrol : executionState;
import task_delivery_support : deliveryAssessment;
import std.file : mkdirRecurse, write, exists, tempDir;
import std.json : JSONValue, parseJSON;
import std.path : absolutePath, buildPath;
import std.stdio : writeln;
import std.string : indexOf, replace;
import std.conv : to;

string workspace;

void add(ref ChatSession s, ChatMessage m)
{
    if (!m.id.length) m.id = "fixture-" ~ to!string(s.messages.length);
    m.parentId = s.activeLeafId;
    s.activeLeafId = m.id;
    s.messages ~= m;
}

void user(ref ChatSession s, string text)
{
    ChatMessage m; m.role = "user"; m.content = text;
    add(s, m);
    acceptTaskRequest(s, text, s.activeLeafId);
}

/// Drive the production tool settlement so the check ledger, not the fixture,
/// decides what counts as evidence.
string tool(ref ChatSession s, string name, string text, string arguments,
    bool failed, string check = "", bool passed = false)
{
    OpenCodeEvent event;
    event.toolName = name;
    event.toolCallId = "call-" ~ to!string(s.messages.length);
    event.text = text;
    event.toolFailed = failed;
    if (check.length)
    {
        event.verificationWorkspace = workspace;
        event.verificationCheck = check;
        event.verificationPassed = passed;
        event.verificationExitCode = passed ? 0 : 1;
    }
    const oldStatus = s.verificationStatus, oldScope = s.verificationScope;
    const policy = ToolResultPolicy(false, workspace, workspace, "now", 1);
    auto settled = settleToolResult(s, event, arguments, policy);
    add(s, settled.message);
    advanceToolTaskState(s, settled, event, arguments, oldStatus, oldScope);
    return event.toolCallId;
}

bool requestCarries(string text, const(string)[] needles)
{
    foreach (needle; needles) if (text.indexOf(needle) < 0) return false;
    return true;
}

int main()
{
    workspace = absolutePath("verification-obstacle-workspace");
    mkdirRecurse(workspace);
    write(buildPath(workspace, "deliverable.txt"), "unchanged delivered bytes");
    string outside;
    mkdirRecurse(buildPath(tempDir(), "aurora-check-outside"));
    outside = buildPath(tempDir(), "aurora-check-outside", "unrelated.txt");
    write(outside, "another checkout");

    // One ad hoc inline probe fails. Its command is the obstacle; the later
    // accepted check below covers a different, corrected invocation.
    const probeArgs = `{"inputs":["deliverable.txt"],"steps":[{"kind":"tests","command":{"program":"python","args":["-B","-c","print('offer probe')"]}}]}`;
    auto failedProbe = runVerificationRecipe(probeArgs, workspace,
        (JSONValue ignored) => VerificationRun("SyntaxError: unterminated string literal", true, false));
    assert(!failedProbe.passed);
    const checkArgs = `{"inputs":["deliverable.txt"],"steps":[{"kind":"tests","command":{"program":"python","args":["-B","-c","print('contract checks')"]}}]}`;
    auto accepted = runVerificationRecipe(checkArgs, workspace,
        (JSONValue ignored) => VerificationRun("contract checks passed", false, false));
    assert(accepted.passed, accepted.output);
    auto rerunAccepted = runVerificationRecipe(probeArgs, workspace,
        (JSONValue ignored) => VerificationRun("offer probe passed on the corrected inputs", false, false));
    assert(rerunAccepted.passed, rerunAccepted.output);

    ChatSession s;
    user(s, "Fix the desktop routing and verify the delivered behavior.");
    assert(s.contract.intent == "implementation");
    const requestId = s.messages[$ - 1].id;
    s.contract.workspace = workspace;
    s.verificationScope = verificationScope(workspace, 1);
    write(buildPath(workspace, "routing.d"), "module routing;\n");
    tool(s, "write", "Wrote routing.d", `{"filePath":"routing.d","content":"module routing;"}`, false);
    const failedCall = tool(s, "verify", failedProbe.output, probeArgs, true, "verify:tests", false);
    assert(executionState(s).pendingChecks.indexOf(failedCall) >= 0,
        "The failed ad hoc check was not retained as a pending obligation");

    // A fresh accepted check for the required category does not silently waive
    // the failed invocation, but it must keep verification open honestly and
    // the obstacle must travel with the request.
    const acceptedCall = tool(s, "verify", accepted.output, checkArgs, false, "verify:tests", true);
    reconcileTaskVerification(s, verificationScope(workspace, 2));
    assert(s.verificationStatus == "required",
        "A pending failed check was waived by an unrelated passing check");
    assert(executionState(s).pendingChecks.indexOf(failedCall) >= 0);

    RequestPolicy policy;
    policy.toolsEnabled = true;
    policy.availableTools = [OpenCodeToolDef("verify", "verify", "{}")];
    string requestText;
    foreach (message; prepareAgentRequest(s, policy).messages)
        requestText ~= message.content ~ "\n";
    assert(requestCarries(requestText, ["# Pending failed checks", failedCall, "check_revisions"]),
        "The provider request hid the pending failed invocation it enforces");

    auto assessment = deliveryAssessment(s, acceptedCall).toString();
    auto refusal = taskControlError(s, assessment);
    assert(refusal.indexOf(failedCall) >= 0 && refusal.indexOf("check_revisions") >= 0,
        "Completion named the verification status instead of the failed invocation: " ~ refusal);
    assert(refusal.indexOf("still needs its relevant verification") < 0,
        "The generic verification objection displaced the actionable obstacle");

    JSONValue scopeArgs;
    scopeArgs["action"] = "scope";
    scopeArgs["intent"] = "implementation";
    scopeArgs["workspace"] = workspace;
    scopeArgs["workspace_evidence"] = acceptedCall;
    scopeArgs["request_id"] = requestId;
    // Binding the workspace with a verification receipt now works: the receipt
    // named the files it hashed, and those are the checkout being bound.
    const bound = taskControlError(s, scopeArgs.toString());
    assert(bound == "", "A verification receipt could not bind the workspace it observed: " ~ bound);
    auto defaultScope = scopeArgs;
    defaultScope.object.remove("request_id");
    assert(taskControlError(s, defaultScope.toString()) == "",
        "The current request was not scoped when request_id was omitted");
    // An observation from another checkout cannot ground this workspace.
    const foreignCall = tool(s, "read", "foreign",
        `{"filePath":"` ~ outside.replace("\\", "\\\\") ~ `"}`, false);
    auto foreignScope = scopeArgs;
    foreignScope["workspace_evidence"] = foreignCall;
    assert(taskControlError(s, foreignScope.toString()).indexOf("not the checkout observed") >= 0,
        "An unrelated checkout grounded the task workspace");

    // The corrected rerun of the recorded invocation retires it, and the same
    // completion assessment is then accepted.
    const rerunCall = tool(s, "verify", rerunAccepted.output, probeArgs, false, "verify:tests", true);
    assert(!executionState(s).pendingChecks.length,
        "A successful rerun of the actual invocation did not retire the pending check");
    reconcileTaskVerification(s, verificationScope(workspace, 3));
    assert(s.verificationStatus == "passed",
        "Current accepted coverage did not restore a passing verification state");
    requestText = "";
    foreach (message; prepareAgentRequest(s, policy).messages) requestText ~= message.content ~ "\n";
    assert(requestText.indexOf("# Pending failed checks") < 0,
        "A resolved check remained advertised as pending");
    const settled = taskControlError(s, deliveryAssessment(s, rerunCall).toString());
    assert(settled.length == 0, "A resolved task still could not complete: " ~ settled);

    // A stale receipt must be refused with the category it no longer covers,
    // not a blind demand to "verify" again.
    ChatSession stale;
    user(stale, "Change the delivered note and verify it.");
    stale.contract.workspace = workspace;
    stale.verificationScope = verificationScope(workspace, 5);
    const staleCall = tool(stale, "verify", accepted.output, checkArgs, false, "verify:tests", true);
    assert(stale.verificationStatus == "passed");
    write(buildPath(workspace, "deliverable.txt"), "changed bytes after the check");
    reconcileTaskVerification(stale, verificationScope(workspace, 6));
    assert(stale.verificationStatus == "required",
        "Changed inputs kept a stale passing receipt");
    const staleRefusal = taskControlError(stale, deliveryAssessment(stale, staleCall).toString());
    assert(staleRefusal.indexOf("establishes tests") >= 0,
        "The verification refusal did not name the missing proof: " ~ staleRefusal);

    // A read-only research turn may run a failing probe as evidence. It must
    // not become verification-required with no pending check and no accepted
    // check to earn: that state can never complete.
    ChatSession research;
    user(research, "Check whether the parser reports the delivered bytes.");
    assert(research.contract.currentIntent == "analysis", research.contract.currentIntent);
    research.contract.workspace = workspace;
    research.verificationScope = verificationScope(workspace, 4);
    tool(research, "verify", failedProbe.output, probeArgs, true, "verify:tests", false);
    assert(research.verificationStatus != "required",
        "A read-only research turn demanded verification it could not earn");
    assert(!executionState(research).pendingChecks.length);
    const researchRefusal = taskControlError(research, deliveryAssessment(research,
        research.messages[$ - 1].toolCallId).toString());
    assert(researchRefusal.indexOf("still needs its relevant verification") < 0,
        "A read-only turn was refused for missing verification: " ~ researchRefusal);

    writeln("PASS pending failed checks stay enforced, reach the model with the exact call, ",
        "scope binds from verification inputs, and a corrected rerun settles the task");
    return 0;
}
