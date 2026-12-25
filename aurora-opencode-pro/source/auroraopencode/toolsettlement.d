module auroraopencode.toolsettlement;

import auroraopencode.core : ChatSession, ChatMessage;
import auroraopencode.opencode_client : OpenCodeEvent;
import auroraopencode.toolstate : terminalToolState;
import auroraopencode.orchestrator : OrchestratorDirective, parseOrchestratorDirective,
    orchestratorDirectiveError, experimentalOrchestratorIsRoutingTool;
import auroraopencode.taskflow : planUpdateText;
import auroraopencode.taskflow : turnHasArtifactEdit;
import auroraopencode.taskmutation : nestedPlanError, planReplacementError, subplanUpdateText;
import auroraopencode.imagecontext : retireImagesSessionError;
import auroraopencode.worktracking : readPlanText;
import auroraopencode.historyrecall : readHistory;
import auroraopencode.taskcontinuation : taskInputError;
import auroraopencode.goalmode : goalCompletionError;
import auroraopencode.taskpolicy : verificationCoverage, requiredEvidence, satisfiesEvidence, sameCheckout;
import std.algorithm : canFind;
import std.array : join;
import std.json : JSONValue, JSONType, parseJSON;
import std.string : startsWith, indexOf, toLower;

/// What a recorded check actually establishes. A receipt that only said
/// "physicalInteraction: not established by a checker receipt" told the model
/// its proof never counted, on every attempt: one real task recorded 555 such
/// lines and 294 compile receipts against 36 behavioral ones, because the
/// cheapest check kept being re-run instead of the required test.
private string establishedEvidence(string check)
{
    const lower = check.toLower;
    if (lower.canFind("interaction")) return "interaction evidence on the actual execution path";
    if (lower.canFind("render")) return "pixel comparison against the independent reference";
    if (lower.canFind("test")) return "behavioral test execution on the current inputs";
    if (lower.canFind("compile") || lower.canFind("build") || lower == "cargo check")
        return "compilation of the current source only; it does not establish behavior or a user-visible result";
    if (lower.canFind("artifacts")) return "native assertions on current artifact bytes/data; no project code or UI execution";
    return "the recorded check on the current source";
}

struct ToolResultPolicy
{
    bool nestedPlans;
    string workspace, verificationWorkspace, timestamp;
    ulong currentRevision;
    bool orchestratorEnabled, routingHalted;
}

struct ToolSettlement
{
    ChatMessage message;
    bool checkerAttempt, scopedVerification, acceptedVerification, currentFailure;
    OrchestratorDirective routing;
}

/// Resolve semantic validation and receipt coverage from one captured state.
/// Receipt coverage may inspect recipe inputs; callers must account for this
/// filesystem effect. No scheduler, widgets, clock or settings are consulted.
ToolSettlement settleToolResult(const ref ChatSession session,
    const ref OpenCodeEvent event, string toolArgs, const ref ToolResultPolicy policy)
{
    OrchestratorDirective routing;
    string routingError;
    if (!event.toolFailed && experimentalOrchestratorIsRoutingTool(event.toolName))
    {
        routing = parseOrchestratorDirective(event.toolName, toolArgs);
        routingError = orchestratorDirectiveError(session, event.toolName, toolArgs,
            routing, policy.orchestratorEnabled, policy.routingHalted);
    }
    const planError = !event.toolFailed && event.toolName == "update_plan"
        ? planReplacementError(session, toolArgs) : "";
    import auroraopencode.taskstate : taskControlError;
    const taskError = !event.toolFailed && event.toolName == "task" ? taskControlError(session, toolArgs) : "";
    const subplanError = !event.toolFailed &&
        event.toolName == "update_subplan"
        ? nestedPlanError(session, toolArgs, policy.nestedPlans) : "";
    const imageError = !event.toolFailed && event.toolName == "retire_images"
        ? retireImagesSessionError(session, toolArgs) : "";
    const planView = event.toolFailed ? "" : event.toolName == "read_plan"
        ? readPlanText(session, toolArgs) : event.toolName == "read_history"
        ? readHistory(session, toolArgs) : "";
    const planViewError = planView.startsWith("Error:") ? planView : "";
    const blockerError = !event.toolFailed && (event.toolName == "task_blocker" || event.toolName == "request_input")
        ? taskInputError(session, toolArgs) : "";
    const goalError = !event.toolFailed && event.toolName == "goal_complete"
        ? goalCompletionError(session, toolArgs) : "";
    const toolFailed = event.toolFailed || taskError.length > 0 || planError.length > 0 ||
        subplanError.length > 0 || imageError.length > 0 ||
        blockerError.length > 0 || goalError.length > 0 ||
        planViewError.length > 0 || routingError.length > 0;
    string toolText = taskError.length ? taskError : routingError.length > 0 ? routingError : planViewError.length > 0 ? planViewError : planError.length > 0 ? planError :
        subplanError.length > 0 ? subplanError :
        imageError.length > 0 ? imageError :
        blockerError.length > 0 ? blockerError :
        goalError.length > 0 ? goalError :
        !toolFailed && event.toolName == "update_plan" ? planUpdateText(session, toolArgs) :
        !toolFailed && event.toolName == "update_subplan" ? subplanUpdateText(session, toolArgs) :
        !toolFailed && (event.toolName == "read_plan" || event.toolName == "read_history") ? planView : event.text;
    // A checked `run` reports no revision of its own: its recipe hashes the
    // declared inputs before and after the steps and fails as stale when they
    // change, so a passing report is already locked to the source it ran
    // against. Comparing its recorded 0 against the live counter rejected every
    // checked run after the first workspace change - exactly when an agent needs
    // its checks to count - and left the task asking for the same proof forever.
    const revisionScoped = event.verificationRevision == 0 ||
        event.verificationRevision == policy.currentRevision;
    const scopedVerification = !toolFailed && event.verificationPassed && event.verificationExitCode == 0 &&
        event.verificationCheck.length > 0 &&
        sameCheckout(policy.verificationWorkspace, policy.workspace) &&
        revisionScoped;
    const checkerAttempt = event.verificationCheck.length || event.toolName == "verify";
    const coverage = checkerAttempt ? verificationCoverage(session, scopedVerification ? event.verificationCheck : "") : "";
    const acceptedVerification = scopedVerification && satisfiesEvidence(coverage, requiredEvidence(session));
    if (checkerAttempt)
    {
        JSONValue receipt;
        receipt["toolCallId"] = event.toolCallId;
        receipt["evidenceLevel"] = event.verificationCheck == "dmd compile" ? "compilation" : "executed_checker";
        if(event.verificationCheck=="verify:artifacts")receipt["evidenceLevel"]="artifact_assertions";
        else if(event.toolName=="verify")
            try { if(parseJSON(event.text)["failedStep"]["kind"].str=="artifacts")receipt["evidenceLevel"]="artifact_assertions"; }
            catch(Exception) {}
        receipt["check"] = event.verificationCheck;
        receipt["acceptedForCurrentSource"] = scopedVerification;
        receipt["coverageComplete"] = acceptedVerification;
        receipt["coverage"] = coverage;
        string[] remaining;
        foreach (kind; requiredEvidence(session))
            if (!satisfiesEvidence(coverage, [kind])) remaining ~= kind;
        receipt["remaining"] = JSONValue(remaining);
        if (scopedVerification) receipt["establishes"] = establishedEvidence(event.verificationCheck);
        if (scopedVerification && event.toolName == "verify")
        {
            import auroraopencode.checkreconciliation : validatedCheckRevisions;
            try
            {
                string revisionError;
                const revisions = validatedCheckRevisions(session, toolArgs, policy.workspace,
                    parseJSON(event.text), revisionError);
                if (revisions.array.length) receipt["checkRevisionsAccepted"] = revisions;
                if (revisionError.length) receipt["checkRevisionError"] = revisionError;
            }
            catch (Exception) {}
        }
        if (!scopedVerification) receipt["reason"] = toolFailed ? "The checker failed." : "Checker workspace or source revision does not match the current task.";
        else if (!acceptedVerification)
        {
            receipt["reason"] = "This check is valid evidence for " ~
                establishedEvidence(event.verificationCheck) ~ "; required verification is still outstanding.";
            // Name the missing proof instead of leaving the model to guess which
            // category is open. Without this the recorded receipt was a status
            // note and the next round re-ran the same cheap check.
            receipt["nextProof"] = "Run the required " ~ remaining.join(", ") ~
                " check now on the current inputs; another " ~ event.verificationCheck ~
                " receipt does not advance this task.";
        }
        if (event.toolName == "verify" || event.verificationCheck.startsWith("verify:") ||
            event.verificationCheck == "python acceptance tests")
        {
            try { auto result = parseJSON(toolText); result["receipt"] = receipt; toolText = result.toPrettyString(); }
            catch (Exception) {}
        }
        else toolText ~= "\nVerification receipt: " ~ receipt.toString();
    }
    if (toolFailed && (checkerAttempt || event.toolName == "run") &&
        (event.text.indexOf("AssertionError") >= 0 || event.text.indexOf("FAIL:") >= 0 ||
         event.text.indexOf("assertion failed") >= 0))
        toolText ~= "\nAssistant check-recovery guidance (not program output): " ~
            "A failed assertion establishes a mismatch, not which side is wrong. " ~
            "Recover the original requirement, identify exact inputs and units, and compute the expected result independently " ~
            "with calculator or a small standard-library calculation before editing. Compare that result with the observed implementation. " ~
            "Generated test expectations can be wrong: correct them when the original rule and independent calculation justify it. " ~
            "Use recorded task_creation_call_id or read_history of the original write for test provenance; rereading unchanged source cannot establish ownership. " ~
            "For tests created in this task, repair demonstrated setup or expectation errors while preserving coverage and assertions. " ~
            "Preserve user-owned tests unless changing them is authorized. Do not infer stale code or a runtime defect solely from a bad expectation. " ~
            "For an analysis-only request, explain the evidence without starting a repair.";
    ChatMessage toolMessage;
    toolMessage.role = "tool";
    toolMessage.content = toolText;
    toolMessage.toolCallId = event.toolCallId;
    toolMessage.toolName = event.toolName;
    toolMessage.toolArgs = toolArgs;
    toolMessage.failed = toolFailed;
    toolMessage.toolState = terminalToolState(event.toolState, toolFailed);
    toolMessage.diffAdditions = event.diffAdditions;
    toolMessage.diffDeletions = event.diffDeletions;
    toolMessage.toolDiff = event.diffText;
    toolMessage.workspaceChanged = event.workspaceChanged;
    toolMessage.workspaceEffect = event.workspaceEffect;
    toolMessage.verificationCheck = scopedVerification || toolFailed ? event.verificationCheck : "";
    if (toolFailed && checkerAttempt)
        try
        {
            const args = parseJSON(toolArgs);
            if (auto kind = "check" in args.object)
                if (kind.type == JSONType.string && kind.str == "tests") toolMessage.verificationCheck = "verify:tests";
            const report = parseJSON(event.text);
            if (auto failed = "failedStep" in report.object)
                if (failed.type == JSONType.object)
                    if (auto kind = "kind" in failed.object)
                        if (kind.type == JSONType.string) toolMessage.verificationCheck = "verify:" ~ kind.str;
        }
        catch (Exception) {}
    toolMessage.verificationScope = checkerAttempt && sameCheckout(policy.verificationWorkspace, policy.workspace) &&
        revisionScoped ? session.verificationScope : "";
    toolMessage.toolElapsedMs = event.elapsedMs;
    toolMessage.time = policy.timestamp;
    return ToolSettlement(toolMessage, checkerAttempt, scopedVerification, acceptedVerification,
        toolFailed && checkerAttempt && sameCheckout(policy.verificationWorkspace, policy.workspace) && revisionScoped,
        toolFailed ? OrchestratorDirective.init : routing);
}

/// The execution owner calls this after appending the result and applying plan
/// changes. Desktop and headless execution share one completion/verification
/// transition; presentation and runtime receipt bookkeeping stay with the owner.
bool advanceToolTaskState(ref ChatSession session, const ref ToolSettlement settled,
    const ref OpenCodeEvent event, string arguments, string priorStatus, string priorScope)
{
    if (!settled.message.failed && event.toolName == "goal_complete")
    {
        import auroraopencode.goalmutation : reconcileCompletedGoalPlan;
        reconcileCompletedGoalPlan(session);
    }
    import auroraopencode.toolprogresspolicy : isPlainDocumentMutation, isSubstantiveMutation;
    import auroraopencode.turnpolicy : hasIncompleteTaskSteps;
    import auroraopencode.taskflow : taskInvestigation, taskMessagePath;
    const oldStatus = session.verificationStatus;
    const oldTask = session.taskStatus;
    void requireCheck()
    {
        session.contract.completion = "";
        session.verificationStatus = "required";
        if (session.taskStatus != "waiting_input") session.taskStatus = "active";
    }
    void passCheck()
    {
        session.verificationStatus = "passed";
        if (session.taskStatus != "waiting_input" && session.taskStatus != "waiting_dependency" &&
            session.taskStatus != "completed") session.taskStatus = "active";
    }
    import auroraopencode.taskstate : applyTaskControl, observedTaskPaths;
    if (!settled.message.failed && event.toolName == "task") applyTaskControl(session, arguments, event.toolCallId);
    if (!settled.message.failed && event.toolName != "task" && session.contract.dependency.length)
        try
        {
            const dependency = parseJSON(session.contract.dependency);
            if (dependency["kind"].str == "external")
                foreach (id; dependency["evidence"].array)
                    foreach (i; taskMessagePath(session))
                    {
                        const ref previous = session.messages[i];
                        if ((previous.id == id.str || previous.toolCallId == id.str) && previous.failed &&
                            previous.toolName == event.toolName && previous.toolArgs == arguments)
                        { session.contract.dependency = ""; session.contract.blocker = ""; }
                    }
        }
        catch (Exception) {}
    if (!settled.message.failed && event.toolName == "goal_complete")
    {
        auto assessment = parseJSON(arguments);
        if ("coverage" in assessment.object)
        {
            assessment["action"] = "complete";
            applyTaskControl(session, assessment.toString(), event.toolCallId);
        }
    }
    // Bind the actual source being changed, rather than making the model copy
    // it into the launch workspace to satisfy receipt bookkeeping.
    import auroraopencode.workspaceeffects : observedWorkspaceMutation;
    const actualMutation = observedWorkspaceMutation(settled.message) ||
        event.toolName == "edit" || event.toolName == "write" || event.toolName == "apply_patch";
    if (!settled.message.failed && !session.contract.workspaceEvidence.length &&
        actualMutation)
    {
        import auroraopencode.checkout : checkoutIdentity;
        import std.file : exists, isDir;
        import std.path : dirName;
        foreach (path; observedTaskPaths(settled.message, session.contract.workspace))
        {
            const directory = exists(path) && isDir(path) ? path : dirName(path);
            const identity = checkoutIdentity(directory);
            // Checkout identity owns leases and verification evidence, not the
            // commands' working directory. Keep a configured project root (it
            // may be a subfolder of a repository); only an edit in another
            // checkout rebinds the task workspace.
            if (!session.contract.workspace.length ||
                checkoutIdentity(session.contract.workspace) != identity)
                session.contract.workspace = identity;
            session.contract.workspaceEvidence = event.toolCallId;
            session.contract.completion = "";
            break;
        }
    }
    if (!settled.message.failed && actualMutation)
    {
        import auroraopencode.contextpolicy : latestActualUserRequest;
        import auroraopencode.requestintent : workRestrictionRequest;
        if (!workRestrictionRequest(latestActualUserRequest(session)))
        {
            session.contract.intent = session.contract.currentIntent = "implementation";
            session.contract.purpose = "implementation";
            if (session.taskStatus != "waiting_input" && session.taskStatus != "waiting_dependency") session.taskStatus = "active";
            foreach_reverse (i; taskMessagePath(session))
                if (session.messages[i].role == "user" && !session.messages[i].internal)
                {
                    if (!session.contract.scopeIds.canFind(session.messages[i].id)) session.contract.scopeIds ~= session.messages[i].id;
                    break;
                }
        }
    }
    const prose = !settled.message.failed && isPlainDocumentMutation(event.toolName, arguments);
    import std.algorithm : canFind;
    // A read-only request is observation work: a probe that fails is evidence
    // to report, not a verification obligation the turn cannot satisfy. The
    // research intent kept the read-only exemption off, so an informational
    // request that ran one failing check became "verification required" with
    // no pending check to repair and no accepted check to earn.
    // A passed verification is an accepted receipt for work already done; a
    // later failing check must revoke it instead of being filed as a read-only
    // investigation that merely reproduced a failure.
    const observation = session.verificationStatus != "passed" && (
        (!session.contract.id.length && !session.goal.length) ||
        (["analysis", "clarification", "conversation"].canFind(session.contract.intent) &&
         ["analysis", "clarification", "conversation"].canFind(session.contract.currentIntent)) ||
        (["analysis", "clarification", "conversation"].canFind(session.contract.currentIntent) &&
         !turnHasArtifactEdit(session)));
    if (!prose && ((event.workspaceChanged && (!observation || event.workspaceEffect != "unknown" ||
            observedWorkspaceMutation(settled.message))) ||
        isSubstantiveMutation(event.toolName, settled.message.failed,
            event.diffAdditions, event.diffDeletions, event.diffText))) requireCheck();
    else if (settled.currentFailure)
    {
        // A read-only investigation can intentionally reproduce a failure.
        // Keep its failed receipt, without turning observation into repair.
        if (!observation) requireCheck();
    }
    else if (settled.acceptedVerification) passCheck();
    else if (settled.checkerAttempt && !settled.scopedVerification && !observation &&
        !(priorStatus == "passed" && priorScope == session.verificationScope)) requireCheck();
    // A changed workspace is not necessarily a changed deliverable. Explicit
    // receipt inputs decide whether generated output or probe cleanup actually
    // invalidated a passing check. Apply this to every mutation, not just remove.
    if (!settled.message.failed && session.verificationStatus == "required")
    {
        const coverage = verificationCoverage(session);
        if (coverage.length > "verify:".length && satisfiesEvidence(coverage, requiredEvidence(session))) passCheck();
    }
    if (settled.acceptedVerification)
        try
        {
            auto args = parseJSON(arguments);
            if (auto value = "delivery" in args.object)
            {
                auto assessment = *value;
                void substitute(ref JSONValue v)
                {
                    if (v.type == JSONType.string && v.str == "$check") v = event.toolCallId;
                    else if (v.type == JSONType.array) foreach (ref entry; v.array) substitute(entry);
                    else if (v.type == JSONType.object) foreach (key, ref entry; v.object) substitute(entry);
                }
                substitute(assessment); assessment["action"] = "complete";
                import auroraopencode.taskstate : taskControlError;
                const error = taskControlError(session, assessment.toString());
                if (!error.length) applyTaskControl(session, assessment.toString(), event.toolCallId);
                else foreach_reverse (ref m; session.messages)
                    if (m.toolCallId == event.toolCallId)
                    { m.content ~= "\nDelivery assessment remains open: " ~ error; break; }
            }
        }
        catch (Exception error)
        {
            foreach_reverse (ref m; session.messages)
                if (m.toolCallId == event.toolCallId)
                { m.content ~= "\nDelivery assessment could not be applied: " ~ error.msg; break; }
        }
    return event.toolName == "task" || oldStatus != session.verificationStatus || oldTask != session.taskStatus;
}
