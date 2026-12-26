module auroraopencode.taskcontinuation;

import auroraopencode.core : ChatSession, activeMessagePath;
import auroraopencode.taskcontext : taskExcerpt;
import auroraopencode.requestintent : RequestIntent, actionApprovalRequest, answerOnlyRequest,
    permissionQuestionReply, requestIntent;
import auroraopencode.taskflow : supportedStep, taskHasActionEvidence, taskEvidenceIndex, taskRequiresPlan, taskInvestigation, missingVerificationInput;
import auroraopencode.workevidence : observedResultKey;

import auroraopencode.inputcontract : inputRequestStep;
import auroraopencode.planmode : planModeProposalPending;
import std.digest.sha : sha256Of;
import std.digest : toHexString;
import std.json : JSONValue, JSONType, parseJSON;
import std.string : startsWith, indexOf, strip, toLower, split, join;
import std.regex : matchFirst;

enum taskContinuationMarker = "Continuation: unfinished authorized work\n";
enum taskStallLimit = 3;

enum TaskContinuationAction { settle, continueWork, replan }

struct TaskContinuation
{
    TaskContinuationAction action;
    int tools;
    int effects;
    int completed;
    bool verified;
    int stalled;
    int replans;
    int verificationAttempts;
    string[] evidence;
    bool verificationRequired;
    string remaining;

    string guidance() const
    {
        return remaining;
    }

}

bool unfinishedTask(const ref ChatSession session, bool strictPlan = false)
{
    auto evidenceIndex = taskEvidenceIndex(session, false);
    foreach (step; session.taskSteps)
        if (step.status != "completed" ||
            (session.contract.id.length && !supportedStep(session, step, evidenceIndex))) return true;
    foreach (plan; session.nestedPlans)
        foreach (step; plan.steps)
            if (step.status != "completed" ||
                (session.contract.id.length && !supportedStep(session, step, evidenceIndex))) return true;
    foreach (item; session.contract.workItems)
        if (item.required && (item.step.status != "completed" ||
            (session.contract.id.length && !supportedStep(session, item.step, evidenceIndex)))) return true;
    const workIntent = session.contract.currentIntent == "implementation" ||
        session.contract.currentIntent == "continuation" ||
        (session.contract.currentIntent == "diagnosis" &&
            session.contract.intent == "implementation");
    if (session.contract.id.length && session.taskSteps.length == 0 && workIntent &&
        (!taskHasActionEvidence(session) || taskRequiresPlan(session, strictPlan))) return true;
    return session.verificationStatus == "required" ||
        session.verificationStatus == "failed";
}

/// True when every outcome is complete and the only outstanding requirement is
/// a verification receipt. Repeated receipt churn triggers a new diagnosis.
private bool verificationOnly(const ref ChatSession session)
{
    auto evidenceIndex = taskEvidenceIndex(session, false);
    const requireEvidence = session.contract.id.length > 0;
    foreach (step; session.taskSteps)
        if (step.status != "completed" ||
            (requireEvidence && !supportedStep(session, step, evidenceIndex)))
            return false;
    foreach (plan; session.nestedPlans)
        foreach (step; plan.steps)
            if (step.status != "completed" ||
                (requireEvidence && !supportedStep(session, step, evidenceIndex)))
                return false;
    foreach (item; session.contract.workItems)
        if (item.required && (item.step.status != "completed" ||
            (requireEvidence && !supportedStep(session, item.step, evidenceIndex))))
            return false;
    return session.verificationStatus == "required" ||
        session.verificationStatus == "failed";
}

/// Compatibility entry point. Execution decisions now use the shared outcome
/// ledger rather than parsing a succession of plan and audit checkpoints.
TaskContinuation taskContinuation(const ref ChatSession session, bool toolsEnabled,
    bool strictPlan = false)
{
    import auroraopencode.executioncontrol : executionState, executionShouldContinue;
    TaskContinuation result;
    const state = executionState(session, strictPlan);
    if (!executionShouldContinue(session, toolsEnabled, state)) return result;
    result.action = state.attempts ? TaskContinuationAction.replan : TaskContinuationAction.continueWork;
    result.completed = state.completed;
    result.tools = state.tools;
    result.effects = state.effects;
    result.verified = state.verified;
    result.verificationRequired = state.verificationRequired;
    result.stalled = state.attempts;
    result.remaining = state.guidance();
    return result;
}

/// Only the user can approve a recorded plan or turn Plan mode off. In Plan
/// mode that is an essential missing fact, not a permission question about
/// routine execution, so it must be allowed to pause the task.
private bool planApprovalRequest(string context)
{
    if (!matchFirst(context, `\bplan mode\b`)) return false;
    return matchFirst(context, `\b(?:approve|approval|accept|disable|turn(?:ed)? off|switch off|leave)\b`) ||
        matchFirst(context, `\b(?:may|can|should|could) (?:i|we)\b.*\b(?:start|execute|run|apply|proceed|implement)\b`);
}

string taskBlockerError(string arguments, bool planMode = false)
{
    try
    {
        const value = parseJSON(arguments);
        if (value.type != JSONType.object) return "request_input requires an object.";
        string field(string key)
        {
            if (auto f = key in value.object) if (f.type == JSONType.string) return f.str.strip;
            return "";
        }
        if (field("kind") == "external")
            return "Recover internally: an external dependency belongs in task action=dependency; no user question is required. Record the dependency there and continue independent work.";
        const need = field("required_fact");
        const question = field("question");
        if (!field("reason").length || !question.length || !need.length)
            return "Name the essential user-owned fact and a concrete question.";
        const context = (need ~ " " ~ question).toLower;
        if (planMode && planApprovalRequest(context)) return "";
        // Committing and publishing a completed delivery is authorized work,
        // not a missing user fact. A dirty worktree is a delivery constraint to
        // handle or report instead of pausing for permission.
        if (matchFirst(question.toLower,
                `\b(?:may|should|shall|can|could) (?:i|we) (?:also )?(?:commit|push|publish|merge|release|ship|deliver)\b`) ||
            matchFirst(need.toLower,
                `\bwhether\b.*\b(?:may|can|should|could)\b.*\b(?:commit|push|publish|merge|release|ship|deliver)\b`))
            return "Recover internally: committing and publishing this task's completed delivery is authorized work, not missing user information. Commit or publish only the work this task changed; if that is not possible, report the local-only limitation instead of pausing for permission. Do not commit unrelated work without authorization.";
        if (matchFirst(context,
            `\b(?:permission|approval|preferred (?:(?:implementation|verification|testing|build|code) )?(?:tool|approach|method|option)|implementation choice|which (?:approach|tool|method)|whether (?:i|we) (?:may|can|should)|foreground|focus|locked|mapped image)\b`))
            return "Recover internally: this describes an execution choice or constraint, not a missing user fact. Choose a feasible route or record an evidenced task dependency and continue.";
        // Naming or placing a newly requested local folder or file is a routine
        // creation choice with a sensible default (`New folder` in the
        // workspace root, numbered if one already exists). Asking the user for
        // it paused an authorized "create new folder" request without
        // creating anything.
        const creatingArtifact = cast(bool)matchFirst(context, `\b(?:create|make|new)\b`) &&
            cast(bool)matchFirst(context, `\b(?:folder|folders|directory|directories|file|files)\b`);
        const namingChoice = cast(bool)matchFirst(context, `\b(?:name|named|naming|filename)\b`);
        const placingChoice = cast(bool)matchFirst(context, `\b(?:where|location|place|placement)\b`) &&
            cast(bool)matchFirst(context, `\b(?:folder|folders|directory|directories)\b`);
        if (creatingArtifact && (namingChoice || placingChoice))
            return "Recover internally: naming or placing a newly requested local folder or file is a routine choice with a sensible default (for example `New folder` in the workspace root, numbered if that name already exists). Choose a sensible default, perform the requested action, and report the chosen name or path instead of pausing the authorized creation request.";
        auto checked = "checked" in value.object;
        if (checked is null || checked.type != JSONType.array || !checked.array.length)
            return "Inspect available sources before asking for a user-owned fact.";
        foreach (entry; checked.array)
            if (entry.type != JSONType.string || !entry.str.strip.length)
                return "checked must contain the actual sources or alternatives inspected.";
        auto independent = "independent_work_complete" in value.object;
        if (independent is null || independent.type != JSONType.true_)
            return "Finish feasible independent work before asking for the missing fact.";
        return "";
    }
    catch (Exception) { return "request_input requires valid structured arguments."; }
}


string taskInputError(const ref ChatSession session, string arguments)
{
    const error = taskBlockerError(arguments, session.planMode);
    if (error.length) return error;
    const value = parseJSON(arguments);
    string[] remaining;
    foreach (step; session.taskSteps) if (step.status != "completed" && !inputRequestStep(step)) remaining ~= step.id.length ? step.id : step.text;
    foreach (item; session.contract.workItems) if (item.required && item.step.status != "completed" && !inputRequestStep(item.step)) remaining ~= item.step.id;
    foreach (plan; session.nestedPlans) foreach (step; plan.steps) if (step.status != "completed" && !inputRequestStep(step)) remaining ~= step.id.length ? step.id : step.text;
    if (remaining.length > 1)
    {
        string[] blocked;
        if (auto ids = "blocked_steps" in value.object)
            if (ids.type == JSONType.array)
                foreach (id; ids.array) if (id.type == JSONType.string) blocked ~= id.str;
        import std.algorithm : canFind;
        foreach (id; remaining)
            if (!blocked.canFind(id)) return "Complete independent work first. Name only remaining outcome/action IDs that actually depend on the missing fact in blocked_steps; independent_work_complete alone cannot pause unfinished outcomes.";
    }
    return "";
}

bool taskAwaitingInput(const ref ChatSession session)
{
    if (session.taskStatus != "waiting_input") return false;
    // Plan mode pauses for the user's decision on the recorded proposal. That
    // waiting state carries no request_input call by design, but it is an
    // explicit user-owned boundary, so recovery must leave it stopped instead
    // of treating it as a stale input pause and resuming the turn by itself.
    if (planModeProposalPending(session)) return true;
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.role == "user" && !message.internal)
        {
            if (answerOnlyRequest(message.content)) continue;
            return false;
        }
        if (message.role == "tool" && !message.failed &&
            (message.toolName == "request_input" || message.toolName == "task_blocker" || message.toolName == "ask_user"))
            return taskInputError(session, message.toolArgs).length == 0;
    }
    return false;
}


