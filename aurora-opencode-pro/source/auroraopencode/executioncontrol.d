module auroraopencode.executioncontrol;

import auroraopencode.core : ChatMessage, ChatSession, activeMessagePath;
import auroraopencode.taskflow : executionDiagnosisMarker, taskEvidenceIndex, supportedStep,
    taskHasActionEvidence, missingVerificationInput, turnHasArtifactEdit;
import auroraopencode.taskcontext : taskExcerpt;
import auroraopencode.planmode : planModeBlockedTool, planModeProposalPending;

import auroraopencode.tools : diagnosticRefusalPrefix;
import auroraopencode.workspaceeffects : observedWorkspaceMutation;
import auroraopencode.desktopaccess : desktopPolicyRefused;
import std.algorithm : canFind, remove, sort;
import std.conv : to;
import std.json : JSONValue, JSONType, parseJSON;
import std.string : startsWith, indexOf, strip, toLower;
import std.digest.sha : sha256Of;
import std.digest : toHexString;

enum executionRecoveryMarker = "Execution recovery: ";

/// Operations that legitimately keep a turn running. A busy turn with none of
/// these is a nonserious stall, not a slow provider: it must fail visibly
/// instead of waiting forever for an operation that no longer exists.
enum TurnOperation : uint
{
    none = 0,
    stopping = 1 << 0,
    provider = 1 << 1,
    compaction = 1 << 2,
    toolResult = 1 << 3,
    toolCall = 1 << 4,
    continuation = 1 << 5,
    storageEffect = 1 << 6,
    queuedEvent = 1 << 7,
    childAgent = 1 << 8,
    pausedContinuation = 1 << 9,
}

uint turnOwnedOperations(bool stopping, bool providerBusy, bool compacting,
    int pendingToolResults, size_t pendingToolCalls, bool continuationPending,
    bool storageEffectPending, bool queuedEvents, bool childPending,
    bool continuationPaused)
{
    uint result;
    if (stopping) result |= cast(uint) TurnOperation.stopping;
    if (providerBusy) result |= cast(uint) TurnOperation.provider;
    if (compacting) result |= cast(uint) TurnOperation.compaction;
    if (pendingToolResults > 0) result |= cast(uint) TurnOperation.toolResult;
    if (pendingToolCalls > 0) result |= cast(uint) TurnOperation.toolCall;
    if (continuationPending) result |= cast(uint) TurnOperation.continuation;
    if (storageEffectPending) result |= cast(uint) TurnOperation.storageEffect;
    if (queuedEvents) result |= cast(uint) TurnOperation.queuedEvent;
    if (childPending) result |= cast(uint) TurnOperation.childAgent;
    if (continuationPaused) result |= cast(uint) TurnOperation.pausedContinuation;
    return result;
}

bool turnOwnsOperation(uint operations) { return operations != 0; }

string turnOperationLabel(uint operations)
{
    if (operations == 0) return "none";
    string[] names;
    static immutable uint[] bits = [
        cast(uint) TurnOperation.stopping,
        cast(uint) TurnOperation.provider,
        cast(uint) TurnOperation.compaction,
        cast(uint) TurnOperation.toolResult,
        cast(uint) TurnOperation.toolCall,
        cast(uint) TurnOperation.continuation,
        cast(uint) TurnOperation.storageEffect,
        cast(uint) TurnOperation.queuedEvent,
        cast(uint) TurnOperation.childAgent,
        cast(uint) TurnOperation.pausedContinuation];
    static immutable string[] labels = [
        "stopping", "provider", "compaction", "tool-result", "tool-call",
        "continuation", "storage-effect", "queued-event", "child-agent",
        "paused-continuation"];
    foreach (i, operation; bits)
        if (operations & operation) names ~= labels[i];
    import std.array : join;
    return names.join(",");
}

/// A filesystem host fault is infrastructure, not evidence that the requested
/// outcome is wrong. The tool already replays a host that never delivered a
/// result, so a remaining timeout must not spend the completion-recovery budget
/// or turn a delivered answer into a substantive failure.
public bool transientToolFailure(const ref ChatMessage message)
{
    if (message.role != "tool" || !message.failed) return false;
    foreach (prefix; ["Error: filesystem tool timed out after ",
            "Error: filesystem tool host failed:",
            "Error: filesystem tool host exited with code ",
            "Error: filesystem tool hosts are at capacity"])
        if (message.content.startsWith(prefix)) return true;
    return false;
}

/// The read-only gate's refusal is the gate working, not an execution failure.
private bool diagnosticBlockedTool(const ref ChatMessage message)
{
    return message.role == "tool" && message.failed &&
        (message.content.startsWith(diagnosticRefusalPrefix) ||
         desktopPolicyRefused(message.toolName, message.content));
}

/// One outcome ledger for desktop and headless execution. Tool volume, novel
/// searches, edits and rewritten answers are deliberately not completion facts.
struct ExecutionState
{
    string fingerprint, remaining, failure, pendingChecks, pendingEvidence;
    int completed, attempts, tools, effects;
    bool verificationRequired, verified, actionMissing, transientFailure, numericalGroundingMissing;

    string guidance() const
    {
        JSONValue state;
        state["fingerprint"] = fingerprint;
        state["attempts"] = attempts + 1;
        return executionRecoveryMarker ~ state.toString() ~ "\n" ~
            (failure.length ? "Observed obstacle: " ~ failure ~ "\n" : "") ~ remaining ~
            "\nThese are the recorded gaps. Reassess their cause and feasible route using existing evidence; do not substitute unrelated activity.";
    }
}

/// The enforcing ledger stays complete. A constrained request can carry a
/// call-ID index instead of a truncated executable command; exact originals
/// remain available through history. This is presentation, never a waiver.
string pendingCheckPrompt(const ref ExecutionState state, size_t budget)
{
    if (!state.pendingChecks.length) return "";
    const header = "# Pending failed checks\nThese actual failed invocations remain unresolved. " ~
        "Fix the specific cause and rerun them before completion; batch independent pending checks with the final acceptance check when useful.\n";
    if (header.length + state.pendingChecks.length <= budget) return header ~ state.pendingChecks;
    string calls;
    import std.algorithm : min;
    const evidenceReserve = min(state.pendingEvidence.length,budget/2);
    import std.string : splitLines;
    foreach (line; state.pendingChecks.splitLines())
    {
        const end = line.indexOf(" failed and has not passed");
        if (end > 0 && header.length + calls.length + end + 200 + evidenceReserve < budget) calls ~= line[0..end] ~ "\n";
    }
    const index = header ~ "Exact commands exceed this context allocation. Retrieve the original failed invocations through read_history by these call IDs; never execute a shortened script.\n" ~ calls;
    return index ~ (index.length < budget ? taskExcerpt(state.pendingEvidence, budget-index.length) : "");
}

private struct FailedCheck
{
    string call, category;
    string[] commands;
    bool adHoc;
    string diagnostic;
}

/// Retain actual failing output rather than successful test names or a recipe's
/// metadata. This is quoted evidence, never a new check or a passing receipt.
public string failureExcerpt(const ref ChatMessage message, size_t budget)
{
    import std.string : replace;
    string output = message.content;
    const guidanceAt = output.indexOf("\nAssistant check-recovery guidance (not program output): ");
    if (guidanceAt >= 0) output = output[0..guidanceAt];
    try
    {
        const report = parseJSON(output);
        if (report.type == JSONType.object)
        {
            string failedOutput;
            if (auto steps = "steps" in report.object)
                if (steps.type == JSONType.array)
                    foreach (step; steps.array)
                    {
                        if (step.type != JSONType.object) continue;
                        const passed = "passed" in step.object;
                        if (passed is null || passed.type != JSONType.false_) continue;
                        if (auto text = "output" in step.object)
                            if (text.type == JSONType.string) failedOutput ~= text.str ~ "\n";
                    }
            if (failedOutput.length) output = failedOutput;
        }
    }
    catch (Exception) {}
    output = output.replace("\r", "");
    const receipt = output.indexOf("\nVerification receipt: ");
    if (receipt >= 0) output = output[0..receipt];
    ptrdiff_t failureAt = -1;
    foreach (marker; ["\nERROR: ", "\nFAIL: ", "\nTraceback (most recent call last):"])
    {
        const at = output.indexOf(marker);
        if (at >= 0 && (failureAt < 0 || at < failureAt)) failureAt = at+1;
    }
    if (failureAt >= 0) output = output[failureAt..$];
    if (output.length <= budget) return output;
    const omission = "\n[Output excerpt; full result remains in history.]\n";
    if (budget <= omission.length+16) return taskExcerpt(output,budget);
    const available = budget-omission.length;
    const head = taskExcerpt(output,available/3);
    auto tail = output.length-(available-head.length);
    while (tail<output.length && (cast(ubyte)output[tail]&0xC0)==0x80) ++tail;
    return head ~ omission ~ output[tail..$];
}

/// A successful checker whose inputs changed supplies no current proof. It is
/// not a failed behavior that must be rerun with the identical command forever:
/// current verification owns that obligation. Retain actual failed steps even
/// if a malformed report also claims its evidence was invalidated.
private bool invalidatedCheck(const ref ChatMessage message)
{
    if (!message.failed) return false;
    try
    {
        const report = parseJSON(message.content);
        if (report.type != JSONType.object) return false;
        const error = "error" in report.object;
        if (error is null || error.type != JSONType.string ||
            !["Source inputs or recipe changed during verification; results are stale.",
                "Reference changed during verification; results are stale."].canFind(error.str)) return false;
        const steps = "steps" in report.object;
        if (steps is null || steps.type != JSONType.array || !steps.array.length) return false;
        foreach (step; steps.array)
        {
            if (step.type != JSONType.object) return false;
            const passed = "passed" in step.object;
            if (passed is null || passed.type != JSONType.true_) return false;
        }
        return true;
    }
    catch (Exception) { return false; }
}

/// One behavioral obligation, whatever surface reported it. A checked `run`
/// labels a test command "python tests" while the `verify` tool labels the same
/// work "verify:tests"; comparing the raw labels meant a failure recorded by one
/// surface could never be cleared by a passing check from the other, so the task
/// kept demanding a rerun that had already happened.
public string checkCategory(string check)
{
    const lower = check.toLower;
    if (lower.canFind("interaction")) return "interaction";
    if (lower.canFind("render")) return "render";
    if (lower.canFind("test")) return "tests";
    if (lower.canFind("compile") || lower.canFind("build") || lower == "cargo check") return "compile";
    if (lower.canFind("artifacts")) return "artifacts";
    return lower;
}

/// The commands a check actually ran, normalized across the `run` and `verify`
/// surfaces. A failed recipe reports its failing step separately, while a later
/// successful rerun lists every step, so failures are matched by containment
/// rather than by whole-payload equality.
public string[] checkCommands(const ref ChatMessage message)
{
    string[] commands;
    const separator=message.verificationScope.indexOf('|');
    string assertionWorkspace=separator>0?message.verificationScope[0..separator]:".";
    void command(JSONValue value)
    {
        if (value.type != JSONType.object || !("program" in value.object)) return;
        string text;
        if (auto program = "program" in value.object) text ~= program.str;
        if (auto arguments = "args" in value.object)
        {
            auto args = *arguments;
            // Python's interpreter-only -B changes cache writes, not the test
            // being run. A retry that disables bytecode must resolve the same
            // failed checker; flags after the script/module remain significant.
            if (["python", "python.exe", "python3", "python3.exe"].canFind(text.toLower()) && args.type == JSONType.array)
            {
                JSONValue[] normalized;
                bool interpreter = true;
                foreach (argument; args.array)
                {
                    if (argument.type == JSONType.string)
                    {
                        if (interpreter && argument.str == "-B") continue;
                        if (!argument.str.startsWith("-") || argument.str == "-m" ||
                            argument.str == "-c" || argument.str == "--") interpreter = false;
                    }
                    normalized ~= argument;
                }
                args = JSONValue(normalized);
            }
            text ~= "\n" ~ args.toString();
        }
        if (text.length) commands ~= text;
    }
    void stepIdentity(JSONValue value)
    {
        if(auto kind="kind" in value.object)
            if(kind.type==JSONType.string && kind.str=="artifacts")
            {
                import auroraopencode.nativeassertions : nativeAssertionIdentity;
                foreach(spec;value["assertions"].array)
                {
                    // Result rows retain the original assertion alongside its verdict.
                    const assertion="assertion" in spec.object;
                    commands~=nativeAssertionIdentity(assertion is null?spec:*assertion,assertionWorkspace);
                }
                return;
            }
        if(auto nested="command" in value.object)command(*nested);
        else command(value);
    }
    void steps(JSONValue root, string key)
    {
        if (auto value = key in root.object)
            if (value.type == JSONType.object)
            {
                stepIdentity(*value);
            }
        if (auto value = key in root.object)
            if (value.type == JSONType.array)
                foreach (step; value.array)
                    if (step.type == JSONType.object)stepIdentity(step);
    }
    bool loaded;
    try
    {
        string reportText = message.content;
        const guidanceAt = reportText.indexOf("\nAssistant check-recovery guidance (not program output): ");
        if (message.failed && guidanceAt >= 0) reportText = reportText[0 .. guidanceAt];
        const report = parseJSON(reportText);
        if (report.type == JSONType.object)
        {
            loaded = true;
            if(auto workspace="workspace" in report.object)
                if(workspace.type==JSONType.string)assertionWorkspace=workspace.str;
            if (message.failed) steps(report, "failedStep");
            if (!commands.length) steps(report, "steps");
        }
    }
    catch (Exception) {}
    if (!commands.length)
        try
        {
            const arguments = parseJSON(message.toolArgs);
            if (arguments.type == JSONType.object)
            {
                loaded = true;
                if (message.failed) steps(arguments, "failedStep");
                if (!commands.length) steps(arguments, "steps");
                if (!commands.length) command(arguments);
            }
        }
        catch (Exception) {}
    commands.sort();
    return loaded ? commands : null;
}

private bool reranCheck(string required, const(string)[] commands, bool revisionAllowed)
{
    import auroraopencode.checkrevision : retainsInlineCheckCoverage;
    foreach (command; commands)
        if (command == required || (revisionAllowed && retainsInlineCheckCoverage(required, command))) return true;
    return false;
}

ExecutionState executionState(const ref ChatSession session, bool strictPlan = false)
{
    ExecutionState state;
    auto proofs = taskEvidenceIndex(session, false);
    string facts;
    bool[string] completedProofs;
    bool[string] claimedProofs;
    void outcome(string id, string text, string done, bool complete, const(string)[] evidence)
    {
        if (complete)
        {
            // One receipt completes one outcome. A new outcome that only
            // reuses evidence an earlier outcome already claimed is not
            // progress: counting it changed the recovery fingerprint and reset
            // the stagnation budget, so repeating a plan entry with borrowed
            // evidence escaped recovery forever. Ignore the duplicate instead
            // of certifying it or adding it as remaining work.
            bool novelEvidence;
            foreach (proof; evidence)
                if ((proof in proofs) && !(proof in claimedProofs))
                    novelEvidence = true;
            if (evidence.length && !novelEvidence) return;
            ++state.completed;
            foreach (proof; evidence)
                if (proof in proofs)
                {
                    claimedProofs[proof] = true;
                    completedProofs[proof] = true;
                }
        }
        else if (state.remaining.length < 1800)
            state.remaining ~= "Outcome: " ~ taskExcerpt(text, 240) ~
                (done.length ? ". Acceptance: " ~ taskExcerpt(done, 240) : "") ~ "\n";
    }
    // A stale advisory checklist cannot reopen delivered, verified work.
    // Required actions and current verification remain separate obligations.
    // An advisory plan cannot gate completion, but a completed outcome is real
    // progress: the recovery fingerprint must move so the retry budget restarts
    // instead of treating advanced work as a stalled repeat.
    foreach (step; session.taskSteps)
    {
        const complete = strictPlan ? supportedStep(session, step, proofs) : step.status == "completed";
        // An open step is work the model itself recorded for this request, so
        // it keeps the turn open in either mode. A recorded plan used to be
        // pure decoration here, which let a final answer walk away from half
        // the checklist it had just written.
        outcome(step.id, step.text, step.done, complete, step.evidence);
    }
    foreach (plan; session.nestedPlans) foreach (step; plan.steps)
        outcome(step.id, step.text, step.done,
            strictPlan ? supportedStep(session, step, proofs) : step.status == "completed",
            step.evidence);
    // Required actions the model recorded are obligations of the current
    // request whether or not strict planning is enabled. Consulting them only
    // under strict planning let a recorded work item sit half-finished while
    // the turn settled, so no continuation ever resumed it.
    foreach (item; session.contract.workItems) if (item.required)
        outcome(item.step.id, item.step.text, item.step.done,
            strictPlan ? supportedStep(session, item.step, proofs) : item.step.status == "completed",
            item.step.evidence);
    import auroraopencode.taskflow : taskRequiresPlan;
    if (strictPlan && taskRequiresPlan(session, true) && !session.taskSteps.length)
        state.remaining ~= "Strict planning was explicitly enabled: record the requested outcomes before completing.\n";
    state.verified = session.verificationStatus == "passed";
    const responseScope = !session.contract.id.length || session.contract.intent == "analysis" ||
        session.contract.intent == "clarification" || session.contract.intent == "conversation" ||
        session.contract.currentIntent == "analysis" || session.contract.currentIntent == "clarification";
    state.verificationRequired = session.verificationStatus == "required" || session.verificationStatus == "failed" ||
        (responseScope && turnHasArtifactEdit(session) && !state.verified);
    // A recorded plan with every outcome completed is finished work. Its
    // update_plan completion passed the receipt check when it was recorded;
    // legacy snapshots and restored checklists keep that position instead of
    // asking for Continue after the answer. Required work items still count.
    bool recordedPlan, openRecordedPlan;
    foreach (step; session.taskSteps)
    {
        recordedPlan = true;
        if (step.status != "completed") openRecordedPlan = true;
    }
    foreach (plan; session.nestedPlans)
        foreach (step; plan.steps)
        {
            recordedPlan = true;
            if (step.status != "completed") openRecordedPlan = true;
        }
    foreach (item; session.contract.workItems)
        if (item.required && item.step.status != "completed") openRecordedPlan = true;
    const completedPlan = recordedPlan && !openRecordedPlan;
    state.actionMissing = session.contract.id.length &&
        session.contract.intent != "analysis" && session.contract.intent != "clarification" &&
        session.contract.intent != "conversation" && !taskHasActionEvidence(session) &&
        !completedPlan;
    if (state.actionMissing) state.remaining ~= "Perform the requested action; source inspection or compilation alone does not establish the requested behavior.\n";
    if (state.verificationRequired && missingVerificationInput(session).length)
        state.remaining ~= "Restore the missing tracked verification input: " ~ missingVerificationInput(session) ~ "\n";
    if (state.verificationRequired)
        state.remaining ~= "Verify the reported behavior on the current deliverable and actual execution path. Direct handler calls do not prove physical input; compilation does not prove behavior.\n";
    import auroraopencode.numericalgrounding : numericalProbeMissing, numericalGroundingInstruction;
    import auroraopencode.numericalclaims : unobservedNumericalClaim;
    const missingClaim = unobservedNumericalClaim(session);
    state.numericalGroundingMissing = numericalProbeMissing(session) || missingClaim.length > 0;
    if (state.numericalGroundingMissing) state.remaining ~= numericalGroundingInstruction ~ "\n";
    if (missingClaim.length) state.remaining ~= "Numerical JSON value " ~ missingClaim ~
        " has no successful calculation output in this turn. Calculate the requested values together, then answer from the observed outputs.\n";
    import std.algorithm : sort;
    auto completedKeys = completedProofs.keys;
    completedKeys.sort();
    foreach (key; completedKeys) facts ~= key ~ "\n";
    // Plan progress is substantive even when the completed outcome carries no
    // tool-call evidence. Without this, a six-step plan that completes two
    // outcomes still produced the same fingerprint, so the recovery budget
    // expired and failed work that was actually advancing.
    facts ~= "completed:" ~ to!string(state.completed) ~ "\n";
    facts ~= "remaining:" ~ state.remaining ~ "\n";
    facts ~= state.verified ? "verified\n" : "unchecked\n";
    facts ~= state.actionMissing ? "no-action\n" : "action\n";
    state.fingerprint = sha256Of(facts).toHexString().idup;
    auto path = activeMessagePath(session);
    size_t begin;
    string actualRequest;
    foreach (i, index; path)
        if (session.messages[index].role == "user" && !session.messages[index].internal)
        { begin = i + 1; actualRequest = session.messages[index].content; }
    FailedCheck[] failedChecks;
    import auroraopencode.goalmode : goalWorkActive;
    const goalWork = goalWorkActive(session);
    string authority;
    bool authorityLoaded;
    void observeCheck(const ref ChatMessage message, string request)
    {
        if (!message.verificationScope.length ||
            (message.verificationCheck.indexOf("test") < 0 && message.verificationCheck.indexOf("interaction") < 0 &&
             message.verificationCheck.indexOf("render") < 0 && message.verificationCheck.indexOf("artifacts") < 0)) return;
        auto commands = checkCommands(message);
        import auroraopencode.checkreconciliation : revisableAdHocCheck, recordedCheckRevision, checkAuthorityRequest;
        if (message.failed && !invalidatedCheck(message) &&
            (session.contract.currentIntent != "analysis" || goalWork))
        {
            bool adHoc = revisableAdHocCheck(message, request);
            if (adHoc && goalWork)
            {
                if (!authorityLoaded) { authority = checkAuthorityRequest(session); authorityLoaded = true; }
                adHoc = revisableAdHocCheck(message, authority);
            }
            failedChecks ~= FailedCheck(message.toolCallId.length ? message.toolCallId : message.id,
                message.verificationCheck, commands, adHoc, failureExcerpt(message,1800));
        }
        else if (!message.failed)
            foreach_reverse (i, failed; failedChecks)
            {
                if (checkCategory(failed.category) != checkCategory(message.verificationCheck) &&
                    !(checkCategory(failed.category)=="artifacts" && message.verificationCheck.indexOf("artifacts")>=0)) continue;
                const corrected = recordedCheckRevision(message, failed.call);
                bool rerun = true;
                foreach (required; failed.commands)
                    if (!reranCheck(required, commands, failed.adHoc)) { rerun = false; break; }
                if (rerun || corrected) failedChecks = failedChecks.remove(i);
            }
    }
    // Goal checks outlive side questions. Replay only checker obligations from
    // the parent scope; tool counters and transient obstacles stay turn-local.
    if (goalWork && begin > 0)
    {
        import auroraopencode.taskflow : taskMessagePath, taskInstruction;
        string request = session.contract.requestedOutcome;
        foreach (index; taskMessagePath(session))
        {
            if (index == path[begin - 1]) break;
            const ref message = session.messages[index];
            if (taskInstruction(session, message)) request = message.content;
            else if (message.role == "tool") observeCheck(message, request);
        }
    }
    string failureTool;
    foreach (index; path[begin .. $])
    {
        const ref message = session.messages[index];
        if (message.role == "tool")
        {
            ++state.tools;
            if (observedWorkspaceMutation(message)) ++state.effects;
            if (!message.failed && observedWorkspaceMutation(message)) state.attempts = 0;
            // A Plan-mode refusal is the user's gate working, not a failed
            // attempt to recover; do not feed it back as an observed obstacle.
            if (message.failed && !planModeBlockedTool(message) &&
                !diagnosticBlockedTool(message))
            {
                state.failure = failureExcerpt(message, 800);
                state.transientFailure = transientToolFailure(message);
                failureTool = message.toolName;
            }
            // Successful checks resolve prior checker failures. Reads and plan
            // edits cannot clear an actual failed execution.
            else if (message.verificationCheck.length)
            {
                state.failure = "";
                failureTool = "";
            }
            // A later success of the same tool is the retry landing: the
            // operation that failed now works, so the recorded obstacle no
            // longer describes the current state. Without this, one malformed
            // command (for example a broken `python -c` one-liner) stayed in
            // the ledger after the next execution succeeded, two recovery
            // rounds expired, and an already delivered answer was marked
            // failed. A success of a different tool cannot erase the failure.
            else if (!message.failed && failureTool.length && (message.toolName == failureTool ||
                (state.transientFailure && ["read","grep","glob","dshell","view_image"].canFind(message.toolName))))
            {
                state.failure = "";
                state.transientFailure = false;
                state.attempts = 0;
                failureTool = "";
            }
            // An accepted check is real progress. A fingerprint can recur after
            // verification flips back (a later check fails, then passes), so
            // attempts from an earlier streak must not make the next answer
            // terminal. Only substantive evidence resets the budget; reads and
            // plan edits still cannot erase an unresolved outcome.
            if (!message.failed && message.verificationCheck.length)
            {
                state.failure = "";
                state.transientFailure = false;
                state.attempts = 0;
            }
            observeCheck(message, actualRequest);
        }
        // A read-only review supplies new information; the main model gets a
        // fresh recovery budget instead of inheriting the attempts that prompted
        // the review.
        if (message.internal && message.content.startsWith(executionDiagnosisMarker))
        {
            state.attempts = 0;
            continue;
        }
        if (!message.internal || !message.content.startsWith(executionRecoveryMarker)) continue;
        try
        {
            auto text = message.content[executionRecoveryMarker.length .. $];
            const end = text.indexOf('\n');
            auto value = parseJSON(end < 0 ? text : text[0 .. end]);
            if (value.type == JSONType.object && "fingerprint" in value.object && "attempts" in value.object &&
                value["fingerprint"].type == JSONType.string && value["attempts"].type == JSONType.integer &&
                value["fingerprint"].str == state.fingerprint)
                state.attempts = cast(int)value["attempts"].integer;
        }
        catch (Exception) {}
    }
    auto described = new bool[failedChecks.length];
    foreach (position, failed; failedChecks)
    {
        if (described[position]) continue;
        string[] calls = [failed.call];
        string diagnostic = failed.diagnostic;
        // Repeated attempts remain in the ledger and transcript. Describe one
        // identical named invocation once instead of crowding out its source.
        if (!failed.adHoc)
            foreach (i; position + 1 .. failedChecks.length)
                if (!failedChecks[i].adHoc && failedChecks[i].category == failed.category &&
                    failedChecks[i].commands == failed.commands)
                { calls ~= failedChecks[i].call; diagnostic = failedChecks[i].diagnostic; described[i] = true; }
        JSONValue revision;
        revision["failed_call_id"] = failed.call;
        revision["reason"] = "Explain the original requirement, the checker mistake and how the corrected tests cover it.";
        const pendingBegin = state.remaining.length;
        state.remaining ~= "Behavioral check " ~ (calls.length == 1 ? failed.call : JSONValue(calls).toString()) ~
            " failed and has not passed on a subsequent run. Resolve and rerun that check; an unrelated passing check cannot replace it. " ~
            "Pending invocation(s), each recorded as program followed by JSON arguments: " ~ JSONValue(failed.commands).toString() ~ ". " ~
            "Use the original workspace and input coverage; batch pending invocations in one verify call when useful. ";
        if (failed.adHoc)
            state.remaining ~= "If this ad hoc inline check had an incorrect expectation or comparison, run the corrected behavioral checks through verify on all original inputs and supply " ~
                "check_revisions:" ~ JSONValue([revision]).toString() ~ ". This records an auditable correction. ";
        else state.remaining ~= "This is a named checker; the recorded invocation must actually pass. ";
        state.remaining ~= "Do not change user-owned tests or repeat a final answer while this check remains unresolved.\n";
        state.pendingChecks ~= state.remaining[pendingBegin..$];
        const evidence = "Observed failed output for " ~ calls[$-1] ~ " (quoted tool data):\n" ~ diagnostic ~ "\n";
        state.pendingEvidence ~= evidence;
        state.pendingChecks ~= evidence;
    }
    return state;
}

/// Technical recovery is driven by repeated failures of one tool, not by how
/// many successful lookups the model performed. One notice per failure window.
string executionToolRecovery(const ref ChatSession session)
{
    import auroraopencode.agentloop : stagnantToolGuidance;
    const stagnant = stagnantToolGuidance(session);
    if (stagnant.length) return stagnant;
    int[string] failures;
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if ((message.role == "user" && !message.internal) ||
            (message.internal && message.content.startsWith("Execution obstacle: "))) break;
        if (message.role != "tool") continue;
        if (planModeBlockedTool(message) || diagnosticBlockedTool(message)) continue;
        if (message.verificationCheck.length && !message.failed) break;
        if (message.failed && ++failures[message.toolName] >= 3)
        {
            // A rejected bookkeeping call is a schema correction, not a
            // checkout or deadline problem. Generic advice sent the model
            // searching for the wrong obstacle instead of fixing the named field.
            if (message.toolName == "task")
                return "Execution obstacle: " ~ failureExcerpt(message, 900) ~
                    "\nThe task call was rejected by validation. Correct the named field using the actual observations; repeating the same call cannot clear it.";
            return "Execution obstacle: " ~ failureExcerpt(message, 900) ~
                "\nRepeated execution failed. Resolve this concrete obstacle before repeating that operation. " ~
                "For a checkout mismatch, use the requested project's checkout; for a search timeout, select files or a smaller source directory. Do not just increase the deadline.";
        }
    }
    return "";
}

/// Desktop restrictions survive plan replacement and compaction because the
/// authority is the preserved human history, never model-written plan text.
bool desktopRestricted(const ref ChatSession session)
{
    import std.string : toLower, strip;
    bool restricted;
    foreach (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.role != "user" || message.internal) continue;
        auto text = message.content.toLower().strip();
        if (text.startsWith("please ")) text = text[7 .. $];
        foreach (phrase; ["stop using computer use", "stop interfering with my computer", "do not disturb me",
                "no more clicking", "do not use computer use", "do not use the desktop"])
            if (text.indexOf(phrase) >= 0) restricted = true;
        foreach (phrase; ["resume computer use", "you can use computer use again", "resume desktop input"])
            if (text.startsWith(phrase)) restricted = false;
    }
    return restricted;
}

/// Once every recorded outcome and the current behavioral check are complete,
/// the next request is the final answer. Do not expose tools for another audit.
bool executionReadyToAnswer(const ref ChatSession session)
{
    import auroraopencode.goalmode : goalActive;
    if (goalActive(session) || session.queuedGuidance.length || session.verificationStatus != "passed" ||
        session.contract.currentIntent == "analysis" || session.contract.intent == "analysis") return false;
    const state = executionState(session);
    return !state.remaining.length && !state.actionMissing;
}

bool executionShouldContinue(const ref ChatSession session, bool toolsEnabled, const ref ExecutionState state)
{
    import auroraopencode.taskcontinuation : taskAwaitingInput;
    import auroraopencode.taskflow : taskInvestigation;
    import auroraopencode.contextpolicy : latestActualUserRequest;
    import auroraopencode.requestintent : answerOnlyRequest, requestIntent, RequestIntent, actionApprovalRequest,
        workRestrictionRequest;
    import auroraopencode.goalmode : goalContinuationActive;
    if (!toolsEnabled || planModeProposalPending(session) || taskAwaitingInput(session)) return false;
    if (state.numericalGroundingMissing) return true;
    if (state.verificationRequired && turnHasArtifactEdit(session)) return true;
    if (goalContinuationActive(session)) return state.remaining.length > 0;
    if (session.contract.purpose=="reply") return false;
    if (workRestrictionRequest(latestActualUserRequest(session))) return false;
    if (taskInvestigation(session) ||
        (session.contract.currentIntent == "analysis" && session.contract.intent == "analysis")) return false;
    const request = latestActualUserRequest(session);
    const parsed = requestIntent(request);
    // An open recorded step keeps the turn working even when the plan is
    // advisory: only a delivered reply ends the turn, so the ordinary
    // continuation still has honest work to do when no answer exists yet.
    bool openStep;
    foreach (step; session.taskSteps)
        if (step.status != "completed") { openStep = true; break; }
    import auroraopencode.taskstate : taskCompletionValid;
    if (taskCompletionValid(session))
        return state.pendingChecks.length > 0 || state.verificationRequired ||
            state.remaining.length > 0 || openStep;
    if (answerOnlyRequest(request) ||
        ((parsed == RequestIntent.conversation || parsed == RequestIntent.indeterminate) &&
         session.contract.currentIntent != "continuation" &&
         !actionApprovalRequest(request))) return false;
    return state.remaining.length > 0 || openStep;
}
