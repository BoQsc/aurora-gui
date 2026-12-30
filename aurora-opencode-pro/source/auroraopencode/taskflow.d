module auroraopencode.taskflow;

import auroraopencode.core;
import auroraopencode.requestintent;

import auroraopencode.planhistory : recordPlanHistory;
import auroraopencode.verification : verificationCheck;
import auroraopencode.inputcontract : inputRequestStep;
import auroraopencode.workevidence : observedResultKey, observedSourceKeys;
import std.algorithm : canFind, min;
import std.array : appender, join;
import std.conv : to;
import std.digest : toHexString;
import std.digest.sha : sha256Of;
import std.json : JSONValue, JSONType, parseJSON;
import std.string : split, strip, startsWith, toLower;
import std.regex : matchFirst;

bool taskInstruction(const ref ChatSession session, const ref ChatMessage message)
{
    return message.role == "user" && (!message.internal ||
        (session.parentSessionId.length && session.subagentId.length && message.authorId == session.subagentId));
}

string latestTaskRequest(const ref ChatSession session)
{
    foreach_reverse (index; activeMessagePath(session))
        if (taskInstruction(session, session.messages[index]))
            return session.messages[index].content;
    return "";
}

struct TaskScopeReference
{
    string userId, sourceId, content;
}

/// "Resolve these problems" adopts context from the preceding finding. Its
/// existing branch anchor survives snapshots; no copied transcript is stored.
TaskScopeReference referencedTaskScope(const ref ChatSession session)
{
    const outcome = session.contract.requestedOutcome.length
        ? session.contract.requestedOutcome : session.objective;
    const reference = cast(bool) matchFirst(outcome.toLower, `\b(?:these|those|that|them|it)\b`);
    const intent = requestIntent(outcome);
    if ((!reference && !actionApprovalRequest(outcome) && !taskAmendmentRequest(outcome)) ||
        (![RequestIntent.implementation, RequestIntent.continuation, RequestIntent.changeRequest].canFind(intent) &&
         !actionApprovalRequest(outcome))) return TaskScopeReference.init;
    const anchor = session.contract.startMessageId;
    if (!anchor.length) return TaskScopeReference.init;
    const path = activeMessagePath(session);
    foreach (i, index; path)
    {
        if (session.messages[index].id != anchor) continue;
        auto before = i;
        while (before > 0)
        {
            const ref message = session.messages[path[--before]];
            if (message.internal) continue;
            if (message.role == "user") break;
            if (message.role == "assistant" && !message.failed && !message.toolCalls.length && message.content.strip.length)
                return TaskScopeReference(anchor, message.id, message.content);
        }
        break;
    }
    return TaskScopeReference.init;
}

string missingVerificationInput(const ref ChatSession session)
{
    import auroraopencode.effectfacts : effectFact;
    import auroraopencode.recipeevidence : missingRecipeInput;
    return effectFact("verification.missing-input\n" ~ session.id ~ "\n" ~ session.activeLeafId ~ "\n" ~ session.verificationScope,
        () {
            foreach_reverse (index; taskMessagePath(session))
                if (session.messages[index].verificationCheck.length)
                    return missingRecipeInput(session.messages[index], session.verificationScope);
            return "";
        });
}

size_t[] taskMessagePath(const ref ChatSession session)
{
    auto path = activeMessagePath(session);
    if (session.contract.startMessageId.length)
        foreach (i, index; path)
            if (session.messages[index].id == session.contract.startMessageId) return path[i .. $];
    // Legacy conversations have no scope anchor. Never include unrelated old
    // requests when deriving new requirements.
    foreach_reverse (i, index; path)
        if (session.messages[index].role == "user" && !session.messages[index].internal) return path[i .. $];
    return path;
}

private const(size_t)[] taskMessagePathFrom(const ref ChatSession session,
    const(size_t)[] knownPath)
{
    if (knownPath is null) return taskMessagePath(session);
    if (session.contract.startMessageId.length)
        foreach (i, index; knownPath)
            if (session.messages[index].id == session.contract.startMessageId)
                return knownPath[i .. $];
    foreach_reverse (i, index; knownPath)
        if (session.messages[index].role == "user" && !session.messages[index].internal)
            return knownPath[i .. $];
    return knownPath;
}

/// Resume and question turns retain the task's work. A corrective action asks
/// for new evidence, including assignments delivered inside a nested chat.
size_t[] taskActionPath(const ref ChatSession session)
{
    auto path = taskMessagePath(session);
    size_t begin;
    foreach (i, index; path)
    {
        const ref message = session.messages[index];
        if (!taskInstruction(session, message)) continue;
        if (session.contract.scopeIds.length)
        {
            if (session.contract.scopeIds.canFind(message.id)) begin = i + 1;
        }
        else
        {
            // Legacy snapshots have no semantic scope record yet.
            const intent = requestIntent(message.content);
            if (intent == RequestIntent.implementation || intent == RequestIntent.diagnosis ||
                actionApprovalRequest(message.content) || verificationDisputedRequest(message.content)) begin = i + 1;
        }
    }
    return path[begin .. $];
}

/// Older classifiers treated unknown read-only imperatives as implementation.
/// Repair only an unamended reply/observation anchored to its original request;
/// never reinterpret later approvals, actions, verification or recorded work.
private bool restoreObservationIntent(ref ChatSession session,
    const(size_t)[] knownPath = null)
{
    if (session.contract.intent != "implementation" ||
        session.verificationStatus == "required" || session.verificationStatus == "failed" ||
        session.taskSteps.length || session.nestedPlans.length || session.contract.workItems.length) return false;
    const original = requestIntent(session.contract.requestedOutcome);
    if (original != RequestIntent.analysis && original != RequestIntent.clarification) return false;
    bool anchored;
    auto latest = RequestIntent.analysis;
    const path = knownPath is null ? activeMessagePath(session) : knownPath;
    foreach (index; path)
    {
        const ref message = session.messages[index];
        if (message.id == session.contract.startMessageId && taskInstruction(session, message))
        {
            if (message.content.strip() != session.contract.requestedOutcome.strip()) return false;
            anchored = true;
        }
        if (!anchored || !taskInstruction(session, message)) continue;
        const parsed = requestIntent(message.content);
        if (actionApprovalRequest(message.content) ||
            (parsed != RequestIntent.analysis && parsed != RequestIntent.clarification &&
             parsed != RequestIntent.conversation)) return false;
        latest = parsed;
    }
    if (!anchored) return false;
    session.contract.intent = requestIntentName(original);
    session.contract.currentIntent = requestIntentName(latest);
    return true;
}

/// Actual edits still need verification when an uncertain request was parsed
/// as a reply. Old edits from a prior user request do not own this answer.
bool turnHasArtifactEdit(const ref ChatSession session,
    const(size_t)[] knownPath = null)
{
    import auroraopencode.workspaceeffects : observedWorkspaceMutation;
    const path = knownPath is null ? activeMessagePath(session) : knownPath;
    foreach_reverse (index; path)
    {
        const ref message = session.messages[index];
        if (taskInstruction(session, message)) break;
        if (message.role != "tool") continue;
        if ((!message.failed && evidenceKind(message) == "edit") ||
            (observedWorkspaceMutation(message) && !message.verificationCheck.length)) return true;
    }
    return false;
}

/// Repair the historical false "edit needs tests" state on a pure observation.
/// Keep all receipts, all actual edits and every explicit checker obligation.
private bool reconcileObservationVerification(ref ChatSession session,
    const(size_t)[] knownPath = null)
{
    if (session.contract.intent != "analysis" || session.contract.currentIntent != "analysis" ||
        session.verificationStatus != "required" || turnHasArtifactEdit(session, knownPath) ||
        session.taskSteps.length || session.nestedPlans.length || session.contract.workItems.length ||
        session.goal.length) return false;
    import auroraopencode.workspaceeffects : uncertainWorkspaceEffect;
    bool uncertain;
    foreach (index; taskMessagePathFrom(session, knownPath))
    {
        const ref message = session.messages[index];
        if (message.verificationCheck.length) return false;
        if (message.role == "tool" && uncertainWorkspaceEffect(message)) uncertain = true;
    }
    if (!uncertain) return false;
    session.verificationStatus = "not_required";
    return true;
}

bool initializeLegacyTask(ref ChatSession session,
    const(size_t)[] knownPath = null)
{
    if (session.contract.id.length)
    {
        import auroraopencode.taskstate : reconcileTaskContext;
        const migrated = reconcileTaskContext(session, knownPath);
        // A formerly unknown artifact-revision verb must not preserve a
        // read-only exemption on restored implementation work. The current
        // explanation/research phase and saved history remain untouched.
        bool promoted;
        if (session.contract.intent == "analysis" &&
            requestIntent(session.contract.requestedOutcome) == RequestIntent.implementation &&
            artifactChangeRequested(session.contract.requestedOutcome))
        {
            const path = knownPath is null ? activeMessagePath(session) : knownPath;
            foreach (index; path)
            {
                const ref message = session.messages[index];
                if (message.id != session.contract.startMessageId || !taskInstruction(session, message) ||
                    message.content.strip != session.contract.requestedOutcome.strip) continue;
                session.contract.intent = "implementation";
                if (session.contract.currentIntent == "analysis" &&
                    latestTaskRequest(session) == session.contract.requestedOutcome)
                    session.contract.currentIntent = "implementation";
                promoted = true;
                break;
            }
        }
        const reconciled = reconcileObservationVerification(session, knownPath);
        return restoreObservationIntent(session, knownPath) || reconciled || promoted || migrated;
    }
    if (!session.objective.length || !session.messages.length) return false;
    const path = knownPath is null ? activeMessagePath(session) : knownPath;
    size_t boundary = path.length;
    bool snapshot;
    foreach (i, index; path)
        if (session.messages[index].taskStateJson.length)
            try
            {
                const state = parseJSON(session.messages[index].taskStateJson);
                if (state["objective"].str == session.objective) { boundary = i; snapshot = true; break; }
            }
            catch (Exception) {}
    string anchor;
    const originalIntent = requestIntent(session.objective);
    if (snapshot)
    {
        foreach (index; path[0 .. boundary])
            if (session.messages[index].role == "user" && !session.messages[index].internal)
                anchor = session.messages[index].id;
    }
    else
    {
        foreach_reverse (index; path)
            if (session.messages[index].role == "user" && !session.messages[index].internal &&
                session.messages[index].content.strip() == session.objective.strip())
            { anchor = session.messages[index].id; break; }
        if (!anchor.length && originalIntent != RequestIntent.conversation &&
            originalIntent != RequestIntent.continuation &&
            originalIntent != RequestIntent.clarification &&
            originalIntent != RequestIntent.indeterminate)
            foreach_reverse (index; path)
                if (session.messages[index].role == "user" && !session.messages[index].internal &&
                    requestIntent(session.messages[index].content) == originalIntent)
                { anchor = session.messages[index].id; break; }
    }
    if (!anchor.length)
        foreach (index; path)
            if (session.messages[index].role == "user" && !session.messages[index].internal)
            { anchor = session.messages[index].id; break; }
    if (!anchor.length) return false;
    session.contract.id = anchor; session.contract.startMessageId = anchor;
    if (!session.contract.requestedOutcome.length) session.contract.requestedOutcome = session.objective;
    auto intent = requestIntent(session.objective);
    if (intent == RequestIntent.conversation || intent == RequestIntent.continuation ||
        intent == RequestIntent.indeterminate)
        intent = session.taskSteps.length ? RequestIntent.implementation : intent;
    session.contract.intent = requestIntentName(intent);
    if (!session.contract.currentIntent.length || session.contract.currentIntent == "conversation")
        session.contract.currentIntent = session.contract.intent;
    // A contract created from an existing chat is already current-format. Run
    // the migration now so a later load does not change the saved task state
    // (scope ids and contextRevision) on its own.
    import auroraopencode.taskstate : reconcileTaskContext;
    reconcileTaskContext(session, knownPath);
    return true;
}

/// The real user message immediately before the current one. A terse fragment
/// such as "at all" inherits the correction it continues instead of replacing
/// it with a meaningless standalone objective.
private string previousUserRequest(const ref ChatSession session)
{
    size_t seen;
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.role != "user" || message.internal) continue;
        if (++seen == 2) return message.content;
    }
    return "";
}

void acceptTaskRequest(ref ChatSession session, string text, string messageId, bool steering = false)
{
    // Control records are part of the current turn, not a new user request.
    // Accepting one as a task used the execution-recovery prose itself as the
    // next objective and started an unrelated verification loop.
    if (controlInstructionText(text)) return;
    session.contract.recoveryPending = false;
    const priorProject = session.goalStatus == "active" || session.contract.intent == "implementation" ||
        session.contract.purpose == "implementation";
    scope(exit)
    {
        import auroraopencode.taskstate : explicitObservationRequest;
        const hint = requestIntent(text);
        session.contract.purpose = workRestrictionRequest(text) ? "reply" : explicitObservationRequest(text) ? "research" : hint == RequestIntent.changeRequest ? "unresolved" : session.contract.currentIntent == "analysis"
            ? (explicitObservationRequest(text) ? "research" : priorProject ? "unresolved" : "reply")
            : session.contract.currentIntent == "clarification" || session.contract.currentIntent == "conversation"
            ? "reply" : "implementation";
        // Interpretation is provisional. User scope is append-only within a
        // task; a plan or a side answer cannot replace its original request.
        if (session.contract.startMessageId.length && !session.contract.scopeIds.canFind(session.contract.startMessageId))
            session.contract.scopeIds ~= session.contract.startMessageId;
        if (!answerOnlyRequest(text) && !workRestrictionRequest(text))
        {
            session.contract.completion = "";
            if (verificationDisputedRequest(text) || correctiveFollowUpRequest(text) ||
                (session.contract.purpose == "implementation" &&
                 (hint == RequestIntent.implementation || hint == RequestIntent.diagnosis || actionApprovalRequest(text))))
                if (!session.contract.scopeIds.canFind(messageId)) session.contract.scopeIds ~= messageId;
            if (hint == RequestIntent.indeterminate && session.contract.currentIntent == "continuation" &&
                !session.contract.referenceIds.canFind(messageId)) session.contract.referenceIds ~= messageId;
        }
    }
    initializeLegacyTask(session);
    // A correction or failure report invalidates an earlier passing check for
    // the same work. A suffix fragment inherits that correction from the
    // message it continues.
    const corrective = correctiveFollowUpRequest(text) ||
        visibilityFeedbackRequest(text) || progressOwnershipComplaint(text) ||
        (continuationFragment(text) &&
         correctiveFollowUpRequest(previousUserRequest(session)));
    const disputed = verificationDisputedRequest(text) ||
        (continuationFragment(text) && verificationDisputedRequest(previousUserRequest(session)));
    // A complaint about work already marked complete resumes it, and is also a
    // report that its passing check did not hold.
    bool resumedComplaint;
    scope(exit) if (disputed &&
        !workRestrictionRequest(text) && session.objective.length)
    {
        session.verificationStatus = "required";
        session.taskStatus = "active";
    }
    scope(exit) if (actionApprovalRequest(text) && !workRestrictionRequest(text) &&
        artifactChangeRequested(session.contract.requestedOutcome) && session.verificationStatus != "failed")
        session.verificationStatus = "required";
    // Migrate the old implicit association before moving work to the archive.
    if (!session.contract.goal.length && session.goal.length &&
        (session.contract.requestedOutcome == session.goal || session.objective == session.goal ||
         session.goalStatus == "active")) session.contract.goal = session.goal;
    // The parse is deliberately conservative. The session decides what an
    // unplaced statement or an indicative-mood change means, and unfinished work
    // owns both: a defect report is the work in progress, not a new chat.
    const parsed = requestIntent(text);
    // A completed persistent goal is a standing project objective, not a reason
    // to answer instead of working. An actionable follow-up reactivates it so
    // the next turn works on the project; answer-only and hold requests leave it
    // completed.
    const actionable = corrective || parsed == RequestIntent.implementation ||
        parsed == RequestIntent.continuation || parsed == RequestIntent.diagnosis ||
        parsed == RequestIntent.changeRequest || actionApprovalRequest(text);
    bool reactivatedGoal;
    if (actionable && session.goal.length && session.goalStatus == "completed" &&
        !holdRequest(text) && !answerOnlyRequest(text))
    {
        import auroraopencode.goalmode : recordGoalOutcome;
        session.goalStatus = "active";
        if (session.goalStartedAt == 0) session.goalStartedAt = session.updatedAt;
        recordGoalOutcome(session, "active", session.updatedAt);
        if (!session.contract.goal.length) session.contract.goal = session.goal;
        reactivatedGoal = true;
    }
    const workActive = session.goalStatus == "active" ||
        (session.objective.length > 0 && session.taskStatus != "completed");
    const recordedWork = session.goal.length > 0 || session.objective.length > 0;
    const intent = resolvedRequestIntent(parsed, workActive, recordedWork);
    const name = requestIntentName(intent);
    if (intent == RequestIntent.conversation)
    {
        const stripped = text.strip;
        const askedQuestion = stripped.length && stripped[$ - 1] == '?';
        const suppliedFact = session.taskStatus == "waiting_input" && !askedQuestion;
        if (session.objective.length &&
            (corrective || reactivatedGoal || (session.taskStatus != "completed" &&
             (suppliedFact || actionApprovalRequest(text) || steering))))
        {
            if (session.contract.intent == "analysis")
                session.contract.intent = "implementation";
            session.contract.currentIntent = "continuation";
            session.taskStatus = "active";
            session.contract.blocker = "";
            return;
        }
        session.contract.currentIntent = name;
        return;
    }
    if (intent == RequestIntent.clarification && !explicitlyNewTask(text))
    {
        session.contract.currentIntent = name;
        return;
    }
    // A hold is not work. Keep the recorded outcome, start nothing, and let the
    // prompt say so; continuing it was the reported "stop does not stop" failure.
    if (holdRequest(text))
    {
        session.contract.currentIntent = "conversation";
        session.contract.blocker = "";
        return;
    }
    if (intent == RequestIntent.continuation &&
        (session.taskStatus == "completed" || !session.objective.length))
    {
        if (reactivatedGoal || session.goalStatus == "active")
        {
            session.contract.currentIntent = "continuation";
            session.taskStatus = "active";
            session.contract.blocker = "";
            return;
        }
        // A complaint about just-completed work amends it. A bare "continue" after
        // a finished task stays chat: it would resurrect archived work the user
        // did not point at.
        if ((corrective || parsed == RequestIntent.changeRequest) && session.objective.length)
        {
            session.contract.currentIntent = "continuation";
            session.taskStatus = "active";
            session.contract.blocker = "";
            resumedComplaint = parsed == RequestIntent.changeRequest;
            return;
        }
        session.contract.currentIntent = "conversation";
        return;
    }
    // A persistent active goal and in-flight steering own a multi-turn task.
    // Otherwise a new action owns a new task. An unfinished checklist from an
    // older request is background history, never implicit authorization.
    const suppliedFact = session.taskStatus == "waiting_input" && !explicitlyNewTask(text) &&
        (session.goalStatus == "active" || (intent != RequestIntent.implementation &&
            intent != RequestIntent.analysis && intent != RequestIntent.diagnosis));
    const approval = actionApprovalRequest(text);
    const pausedOwner = session.goalStatus == "paused" && session.contract.goal == session.goal && session.goal.length;
    const amendment = taskAmendmentRequest(text) && !pausedOwner;
    // A follow-up that points at the work in flight continues it. Archiving the
    // task for a repeated request, an additive amendment or a progress
    // complaint cleared the live checklist, so the plan card vanished and later
    // returned when the agent recorded a replacement plan; the model also lost
    // the stable outcome IDs it had just written (its next plan update failed
    // with "unknown stable step ID").
    const requestText = text.toLower.split().join(" ").strip;
    const previousText = previousUserRequest(session).toLower.split().join(" ").strip;
    const objectiveText = session.objective.toLower.split().join(" ").strip;
    const repeated = requestText.length > 0 &&
        (requestText == previousText || requestText == objectiveText);
    const progressComplaint = corrective || disputed || inactionComplaint(text);
    const retry = retryWorkRequest(text) && session.taskStatus != "completed";
    const continuesWork = !explicitlyNewTask(text) &&
        (amendment || repeated || progressComplaint || retry);
    const fresh = session.objective.length == 0 ||
        (intent != RequestIntent.continuation && !approval && !suppliedFact && !steering &&
         !continuesWork &&
         ((session.taskStatus == "completed" && session.goalStatus != "active") || explicitlyNewTask(text) ||
          (intent == RequestIntent.implementation && session.goalStatus != "active")));
    if (fresh)
    {
        if (session.objective.length)
        {
            // Keep the replaced plan in the conversation's plan history: the
            // card's history strip reads that list, and a task that merely
            // moved on should not erase the plan the user was watching.
            if (session.taskSteps.length || session.nestedPlans.length)
                recordPlanHistory(session, "task_replaced",
                    "A new request replaced the task; the previous plan remains in history.");
            session.taskArchive ~= activeTaskStateJson(session);
        }
        if (explicitlyNewTask(text) && session.goalStatus == "active")
        {
            import auroraopencode.goalmode : recordGoalOutcome;
            session.goalStatus = "paused";
            recordGoalOutcome(session, "paused", session.updatedAt);
        }
        session.objective = text;
        session.contract = TaskContract();
        if (session.goalStatus == "active" && !explicitlyNewTask(text)) session.contract.goal = session.goal;
        session.taskSteps = null; session.nestedPlans = null;
        session.verificationStatus = "not_required";
    }
    if (!session.contract.id.length)
    {
        string anchor = messageId;
        RequestIntent originalIntent = intent;
        if (!fresh)
        {
            originalIntent = requestIntent(session.objective);
            foreach_reverse (index; activeMessagePath(session))
            {
                const ref message = session.messages[index];
                if (message.id != messageId && message.role == "user" && !message.internal &&
                    requestIntent(message.content) == originalIntent)
                { anchor = message.id; break; }
            }
        }
        session.contract.id = anchor;
        session.contract.startMessageId = anchor;
        session.contract.requestedOutcome = session.objective;
        session.contract.intent = originalIntent == RequestIntent.continuation ? "implementation" : requestIntentName(originalIntent);
    }
    if (intent == RequestIntent.implementation &&
        (session.contract.intent == "analysis" || session.contract.intent == "conversation" ||
            session.contract.intent == "diagnosis"))
        session.contract.intent = "implementation";
    // Approving a finished investigation authorizes the implementation it
    // described, whatever the parse of the approval word itself resolved to.
    if (approval && session.contract.intent == "analysis")
        session.contract.intent = "implementation";
    session.contract.currentIntent = name;
    if (suppliedFact || approval) session.contract.currentIntent = "continuation";
    session.contract.blocker = "";
    session.taskStatus = "active";
}

bool taskInvestigation(const ref ChatSession session)
{
    import auroraopencode.goalmode : goalContinuationActive;
    return session.contract.currentIntent == "analysis" && session.contract.intent != "analysis" &&
        !goalContinuationActive(session);
}

void remapTaskContract(ref ChatSession session, string[string] ids)
{
    if (auto mapped = session.contract.startMessageId in ids) session.contract.startMessageId = *mapped;
    if (auto mapped = session.contract.id in ids) session.contract.id = *mapped;
    foreach (ref step; session.taskSteps)
        foreach (ref evidence; step.evidence) if (auto mapped = evidence in ids) evidence = *mapped;
    foreach (ref plan; session.nestedPlans)
        foreach (ref step; plan.steps)
            foreach (ref evidence; step.evidence) if (auto mapped = evidence in ids) evidence = *mapped;
    foreach (ref item; session.contract.workItems)
        foreach (ref evidence; item.step.evidence) if (auto mapped = evidence in ids) evidence = *mapped;
    session.contract.scopeIds = session.contract.scopeIds.dup;
    session.contract.referenceIds = session.contract.referenceIds.dup;
    foreach (ref id; session.contract.scopeIds) if (auto mapped = id in ids) id = *mapped;
    foreach (ref id; session.contract.referenceIds) if (auto mapped = id in ids) id = *mapped;
    if (auto mapped = session.contract.workspaceEvidence in ids) session.contract.workspaceEvidence = *mapped;
    // A fork reuses successful evidence but re-assesses delivery in its own scope.
    session.contract.completion = "";
    foreach (ref snapshot; session.taskArchive)
        try
        {
            auto state = parseJSON(snapshot);
            ChatSession archived; readTaskContract(archived, state);
            remapTaskContract(archived, ids);
            writeTaskContract(state, archived);
            state.object.remove("taskArchive");
            snapshot = state.toString();
        }
        catch (Exception) {}
    foreach (ref message; session.messages)
        if (message.taskStateJson.length)
        {
            ChatSession state;
            restoreActiveTaskState(state, message.taskStateJson);
            remapTaskContract(state, ids);
            auto root = parseJSON(message.taskStateJson);
            writeTaskContract(root, state);
            root.object.remove("taskArchive");
            message.taskStateJson = root.toString();
        }
}

enum executionDiagnosisMarker = "Execution diagnosis checkpoint: ";

/// Count an unchanged evidence window while tools keep running. Distinct
/// successful findings/effects reset it; plan edits and query variations do not.
int stalledExecutionTools(const ref ChatSession session)
{
    bool[string] seen;
    int stalled;
    auto path = taskMessagePath(session);
    size_t begin;
    foreach (i, index; path)
        if (session.messages[index].role == "user" && !session.messages[index].internal) begin = i + 1;
    foreach (index; path[begin .. $])
    {
        const message = session.messages[index];
        if (message.role != "tool" || ["update_plan", "update_subplan", "process", "tool_status",
                "task_blocker", "request_input", "retire_images"].canFind(message.toolName)) continue;
        auto keys = observedSourceKeys(message);
        if (!keys.length)
        {
            const key = observedResultKey(message);
            if (key.length && evidenceKind(message).length) keys = [key];
        }
        bool novel;
        foreach (key; keys) if (!(key in seen)) { seen[key] = true; novel = true; }
        if (novel) stalled = 0;
        else ++stalled;
    }
    return stalled;
}

/// Recovery recurs every evidence window, without a terminal tool-count limit.
bool executionRecoveryDue(const ref ChatSession session)
{
    if (stalledExecutionTools(session) < 16) return false;
    int tools;
    foreach_reverse (index; taskMessagePath(session))
    {
        const ref message = session.messages[index];
        if ((message.role == "user" && !message.internal) ||
            (message.internal && message.content.startsWith(executionDiagnosisMarker))) break;
        if (message.role == "tool") ++tools;
    }
    return tools >= 16;
}

void restoreBranchTask(ref ChatSession session)
{
    foreach_reverse (index; activeMessagePath(session))
        if (session.messages[index].taskStateJson.length && !session.messages[index].authorId.length)
        {
            restoreActiveTaskState(session, session.messages[index].taskStateJson);
            initializeLegacyTask(session);
            recordPlanHistory(session, "branch_restore");
            return;
        }
    if (!session.contract.id.length) return; // Legacy state has no branch receipts.
    auto archive = session.taskArchive;
    session.contract = TaskContract(); session.taskSteps = null; session.nestedPlans = null;
    session.objective = ""; session.taskStatus = "idle"; session.verificationStatus = "not_required";
    foreach_reverse (index; activeMessagePath(session))
        if (session.messages[index].role == "user" && !session.messages[index].internal)
        {
            acceptTaskRequest(session, session.messages[index].content, session.messages[index].id);
            break;
        }
    session.taskArchive = archive;
    recordPlanHistory(session, "branch_restore");
}

string evidenceKind(const ref ChatMessage message)
{
    if (message.failed) return "";
    if (message.internal && message.taskStateJson.canFind("taskActionEvidence"))
        try
        {
            const state = parseJSON(message.taskStateJson);
            if (auto proof = "taskActionEvidence" in state.object)
                if (proof.type == JSONType.true_ && state["taskStatus"].str == "completed" &&
                    !["required", "failed"].canFind(state["verificationStatus"].str))
                {
                    const taskIntent = state["taskContract"]["intent"].str;
                    return taskIntent == "analysis" || taskIntent == "diagnosis" ? "research" : "action";
                }
        }
        catch (Exception) {}
    if (message.role != "tool") return "";
    if (["request_input", "task_blocker", "ask_user"].canFind(message.toolName)) return "input";
    if (["calculate", "read", "grep", "glob", "checksum", "view_image", "screen", "webfetch", "websearch", "youtube_transcript"].canFind(message.toolName)) return "research";
    if (message.toolName == "dshell") return message.toolArgs.canFind("\"list\"") || message.toolArgs.canFind("\"info\"") ? "research" : "";
    if (["write", "edit", "apply_patch", "copy", "move", "rename", "remove", "download", "youtube_download", "create_folder"].canFind(message.toolName)) return "edit";
    if (message.toolName == "verify" || message.verificationCheck.startsWith("verify:")) return "verify";
    if (message.toolName == "run")
    {
        try
        {
            const value = parseJSON(message.toolArgs);
            string[] args;
            if (auto f = "args" in value.object)
                if (f.type == JSONType.array)
                    foreach (arg; f.array) if (arg.type == JSONType.string) args ~= arg.str;
            if (auto f = "program" in value.object)
                if (f.type == JSONType.string && verificationCheck(f.str, args).length) return "verify";
        }
        catch (Exception) {}
        return "action";
    }
    if (["open", "sync", "rebuild", "computer"].canFind(message.toolName)) return "action";
    return "";
}

bool evidenceMatches(const ref ChatSession session, const ref TaskStep step, string id)
{
    auto index = taskEvidenceIndex(session);
    auto proof = id in index;
    return proof !is null && compatibleEvidence(step, *proof, false);
}

/// A check the app accepted for the source it ran against. The receipt's
/// acceptance is a fact recorded at settlement: a later edit from another
/// conversation must not erase the proof that this task's check passed. Final
/// verification still requires current inputs through verificationCoverage.
bool settledVerification(const ref ChatMessage message)
{
    if (message.failed || !message.verificationCheck.length ||
        !message.verificationScope.length) return false;
    // A successful checked run was scoped at settlement; its only record is the
    // check label plus the scope captured with it.
    if (message.toolName == "run") return true;
    if (message.toolName != "verify") return false;
    try
    {
        const report = parseJSON(message.content);
        if (report.type != JSONType.object) return false;
        if (auto passed = "passed" in report.object)
            if (passed.type != JSONType.true_) return false;
        if (auto receipt = "receipt" in report.object)
            if (receipt.type == JSONType.object)
                if (auto accepted = "acceptedForCurrentSource" in receipt.object)
                    return accepted.type == JSONType.true_;
    }
    catch (Exception) {}
    return false;
}

string[string] taskEvidenceIndex(const ref ChatSession session, bool currentChecks = true)
{
    string[string] result;
    bool current = true;
    import auroraopencode.recipeevidence : RecipeEvidenceCache;
    RecipeEvidenceCache recipes;
    bool contradicted;
    // Plan bookkeeping cites what the checker accepted when it ran. Inputs can
    // change afterwards without this task changing them (another conversation,
    // a restart), so a settled acceptance stays usable for plan completion.
    // A later edit or failed check by this task withdraws that allowance.
    bool laterMutation, laterCheckFailure;
    foreach_reverse (index; taskMessagePath(session))
    {
        const ref message = session.messages[index];
        if (taskInstruction(session, message) && verificationDisputedRequest(message.content)) contradicted = true;
        if (currentChecks) recipes.observe(message);
        const recipe = currentChecks ? recipes.key(message) : "";
        if (!recipe.length && session.verificationScope.length && message.verificationScope == session.verificationScope &&
            (message.failed || !message.verificationCheck.length)) current = false;
        const kind = evidenceKind(message);
        if (kind.length)
        {
            const fresh = currentChecks && !contradicted && (recipe.length ? recipes.current(message, session.verificationScope) :
                current && session.verificationScope.length && message.verificationScope == session.verificationScope);
            const proof = kind == "verify"
                ? (fresh ? "verify-current|" :
                    (!contradicted && !laterMutation && !laterCheckFailure && settledVerification(message)
                        ? "verify-settled|" : "verify|")) ~ message.verificationCheck
                : kind;
            result[message.id] = proof;
            if (message.toolCallId.length && !(message.toolCallId in result)) result[message.toolCallId] = proof;
        }
        // These flags describe only messages newer than the receipt, because
        // the walk is newest-first.
        if (message.failed && message.verificationCheck.length) laterCheckFailure = true;
        if (kind == "edit" || (message.toolName == "sync" && message.workspaceChanged &&
            !message.content.canFind("Aurora source is up to date")))
            laterMutation = true;
    }
    return result;
}

bool compatibleEvidence(string kind, string proof, bool allowHistorical)
{
    if (!proof.length) return false;
    if (kind == "verify") return (proof.startsWith("verify-current|") && proof.length > 15) ||
        (proof.startsWith("verify-settled|") && proof.length > 15) ||
        (allowHistorical && proof.startsWith("verify|") && proof.length > 7);
    if (kind == "edit") return proof == "edit" || proof == "action";
    if (kind == "research") return proof == "research" || proof == "action" ||
        proof.startsWith("verify|") || proof.startsWith("verify-current|") ||
        proof.startsWith("verify-settled|");
    return true;
}

bool compatibleEvidence(const ref TaskStep step, string proof, bool allowHistorical)
{
    if (proof == "input") return inputRequestStep(step);
    if (!compatibleEvidence(step.kind, proof, allowHistorical)) return false;
    if (step.kind == "verify" && matchFirst(step.done.toLower(), `\b(tests?|assertions?|pytest|unittest)\b`))
        return proof.canFind("tests") || proof.canFind("pytest") || proof.canFind("unittest") ||
            proof.canFind(" test");
    return true;
}

bool supportedStep(const ref ChatSession session, const ref TaskStep step, const ref string[string] index)
{
    if (step.status != "completed") return false;
    // A checklist records the agent's work position. Verification is tracked
    // independently; receipt bookkeeping must not reopen a completed plan.
    if (!false) return true;
    foreach (id; step.evidence)
        if (auto proof = id in index)
            if (compatibleEvidence(step, *proof, true)) return true;
    return false;
}

bool supportedStep(const ref ChatSession session, const ref TaskStep step)
{
    auto index = taskEvidenceIndex(session);
    return supportedStep(session, step, index);
}

/// A receipt list can contain observations, edits and checks together. Every
/// reference must be real and successful; at least one must prove this outcome.
/// Completion must cite a check the app accepted for the inputs the checker
/// ran against; the historical allowance stays reserved for work already done.
string planCompletionError(const ref ChatSession session, const ref TaskStep step,
    const ref string[string] evidence)
{
    bool compatible;
    foreach (id; step.evidence)
    {
        auto proof = id in evidence;
        if (proof is null)
        {
            string reason = "unknown tool-call ID";
            foreach (message; session.messages)
                if (message.id == id || message.toolCallId == id)
                {
                    reason = message.failed ? "the tool failed" :
                        "outside the active task or not an evidence-producing tool";
                    break;
                }
            return "Error: outcome '" ~ step.id ~ "' cannot use evidence '" ~ id ~ "': " ~ reason ~
                ". Use actual successful toolCallId receipts, not filenames or descriptions. " ~
                "Omit evidence to select a compatible recorded receipt automatically.";
        }
        if (compatibleEvidence(step, *proof, false)) compatible = true;
    }
    if (compatible) return "";
    const expected = step.kind == "verify" ? "a check the app accepted on the inputs it ran (a file write is not a check)"
        : step.kind == "edit" ? "a successful file change or executed action"
        : "a successful observation or action";
    string candidates;
    string stale;
    size_t count;
    foreach_reverse (slot; taskMessagePath(session))
    {
        const ref message = session.messages[slot];
        const id = message.toolCallId.length ? message.toolCallId : message.id;
        if (auto proof = id in evidence)
        {
            if (compatibleEvidence(step, *proof, false))
            {
                candidates ~= (candidates.length ? ", " : "") ~ id;
                if (++count == 3) break;
            }
            else if ((*proof).startsWith("verify|") && message.verificationCheck.length &&
                stale.length < 240)
                stale ~= (stale.length ? ", " : "") ~ id ~ " (" ~ message.verificationCheck ~ ")";
        }
    }
    return "Error: completion needs successful evidence for '" ~ step.text ~ "' (id " ~ step.id ~
        ", kind " ~ step.kind ~ "): " ~ expected ~ ". " ~
        (candidates.length ? "Compatible recorded toolCallId receipts: " ~ candidates ~ "."
            : stale.length ? "A recorded check is no longer current (" ~ stale ~
                "): the inputs changed or a later check failed after it. Run the check again on the current inputs; " ~
                "reusing the historical receipt cannot complete this outcome."
            : "No compatible receipt is recorded for this task. Keep the outcome unfinished and perform the needed work/check.");
}

private string legacyPlanKind(string text)
{
    text = text.toLower();
    if (text.startsWith("verify") || text.startsWith("test") || text.startsWith("check")) return "verify";
    if (requestIntent(text) == RequestIntent.implementation) return "edit";
    if (requestIntent(text) == RequestIntent.analysis ||
        requestIntent(text) == RequestIntent.diagnosis) return "research";
    return "other";
}

string inferredPlanKind(string text)
{
    text = text.strip().toLower();
    if (matchFirst(text, `^(test|check|verify)\s+(whether|if)\b`)) return "research";
    if (matchFirst(text, `^(run|execute|perform)\b.*\b(tests?|unittest|pytest|ctest|checks?|checkers?|suites?|conformance|validation|regressions?|benchmarks?|compilation)\b`) ||
        matchFirst(text, `^(compile|validate|benchmark)\b`)) return "verify";
    return legacyPlanKind(text);
}

string reconciledPlanKind(const ref TaskStep old)
{
    return old.status != "completed" && old.kind == legacyPlanKind(old.text)
        ? inferredPlanKind(old.text) : old.kind;
}

bool taskHasActionEvidence(const ref ChatSession session, bool includeResearch = false)
{
    import auroraopencode.goalmode : goalContinuationActive;
    const current = latestTaskRequest(session);
    const intent = goalContinuationActive(session) ? RequestIntent.continuation : requestIntent(current);
    bool changedArtifact = artifactChangeRequested(current) ||
        ((!current.length || intent == RequestIntent.continuation ||
            intent == RequestIntent.conversation || intent == RequestIntent.clarification ||
            intent == RequestIntent.changeRequest || intent == RequestIntent.indeterminate) &&
            artifactChangeRequested(session.contract.requestedOutcome));
    // An explicit current behavioral receipt can establish that a reported
    // defect is already resolved. Do not force a meaningless implementation edit.
    if (changedArtifact && session.verificationStatus == "passed")
    {
        string[string] proofs;
        bool indexed;
        foreach (index; taskActionPath(session))
        {
            const ref message = session.messages[index];
            if (message.failed || !message.verificationCheck.startsWith("verify:")) continue;
            try
            {
                const report = parseJSON(message.content);
                if (!("noChangeNeeded" in report.object) || report["noChangeNeeded"].type != JSONType.true_) continue;
                if (!indexed) { proofs = taskEvidenceIndex(session); indexed = true; }
                if (auto proof = message.id in proofs)
                    if ((*proof).startsWith("verify-current|")) return true;
            }
            catch (Exception) {}
        }
    }
    // An approval needs a fresh action/check. It need not repeat a delivered
    // parent edit when the newly approved action is verification or execution.
    if (changedArtifact && actionApprovalRequest(current))
    {
        bool parentEdit;
        foreach (index; taskMessagePath(session))
        {
            const ref message = session.messages[index];
            if (!message.failed && (evidenceKind(message) == "edit" || message.workspaceChanged))
            { parentEdit = true; break; }
        }
        if (!parentEdit) return false;
        changedArtifact = false;
    }
    foreach (index; taskActionPath(session))
    {
        const ref message = session.messages[index];
        const kind = evidenceKind(message);
        if (kind == "edit" || (message.workspaceChanged && !message.failed)) return true;
        if (!changedArtifact && ["action", "verify"].canFind(kind)) return true;
        if (includeResearch && kind == "research") return true;
    }
    return false;
}

bool taskRequiresPlan(const ref ChatSession session, bool strictPlan = false)
{
    // Work size may suggest a plan, but only the explicitly enabled strict
    // mode can require one. Completed work must not trigger planning rounds.
    if (!strictPlan) return false;
    bool[string] changedPaths;
    int actions;
    foreach (index; taskMessagePath(session))
    {
        const ref message = session.messages[index];
        const kind = evidenceKind(message);
        if (kind != "edit" && kind != "action") continue;
        ++actions;
        if (kind == "edit")
            try
            {
                auto args = parseJSON(message.toolArgs);
                if (auto path = "filePath" in args.object)
                    if (path.type == JSONType.string) changedPaths[path.str] = true;
            }
            catch (Exception) {}
    }
    return changedPaths.length > 1 || actions >= 6;
}

private bool samePlanStep(const ref TaskStep a, const ref TaskStep b)
{
    return a.id.length && b.id.length ? a.id == b.id : a.text == b.text;
}

private struct PlanRevision
{
    bool added, reordered, changedAcceptance, interrupted, outOfOrder;
    string[] reopened, removed;
    bool needsReason() const
    { return changedAcceptance || interrupted || outOfOrder || reopened.length > 0 || removed.length > 0; }
}

private PlanRevision inspectPlanRevision(const(TaskStep)[] previous, const(TaskStep)[] steps)
{
    PlanRevision result;
    if (!previous.length) return result;
    size_t last;
    bool matched;
    string priorActive, active;
    foreach (old; previous) if (old.status == "in_progress") priorActive = old.id;
    size_t firstUnfinished = steps.length, activeIndex = steps.length;
    foreach (i, step; steps)
    {
        if (step.status != "completed" && firstUnfinished == steps.length) firstUnfinished = i;
        if (step.status == "in_progress") { active = step.id; activeIndex = i; }
        bool found;
        foreach (j, old; previous)
            if (samePlanStep(old, step))
            {
                found = true;
                if (matched && j < last) result.reordered = true;
                matched = true; last = j;
                if ((old.done.length && old.done != step.done) ||
                    (old.kind.length && old.kind != step.kind && reconciledPlanKind(old) != step.kind))
                    result.changedAcceptance = true;
                if (old.status == "completed" && step.status != "completed") result.reopened ~= step.id;
                if (old.status == "in_progress" && step.status == "pending") result.interrupted = true;
                break;
            }
        if (!found) result.added = true;
    }
    result.outOfOrder = active.length && active != priorActive && activeIndex > firstUnfinished;
    // An unfinished outcome that disappears is a path change, not silent
    // cleanup. planUpdateError requires a concrete reason before accepting it.
    foreach (old; previous)
    {
        if (old.status == "completed") continue;
        bool retained;
        foreach (step; steps)
            if (samePlanStep(old, step)) { retained = true; break; }
        if (!retained) result.removed ~= (old.id.length ? old.id : old.text);
    }
    return result;
}

void rememberPlanRevision(ref ChatSession session, JSONValue root, const(TaskStep)[] previous, const(TaskStep)[] steps)
{
    const revision = inspectPlanRevision(previous, steps);
    // Routine additions and reordering are normal plan upkeep. Retain their
    // rationale when the model supplies one; a required rationale is already
    // enforced by planUpdateError before this runs.
    if (!revision.added && !revision.reordered && !revision.needsReason()) return;
    if (auto reason = "explanation" in root.object)
        if (reason.type == JSONType.string && reason.str.strip().length)
        {
            const decision = "Plan change: " ~ reason.str.strip();
            if (!session.contract.decisions.canFind(decision)) session.contract.decisions ~= decision;
        }
}

bool incrementalPlan(JSONValue root)
{
    auto mode = "plan_mode" in root.object;
    if ("replace_entire_plan" in root.object && root["replace_entire_plan"].type == JSONType.true_) return false;
    // Only an explicit patch is a set of row updates. A bare plan array is the
    // ordered checklist the model submits, so its declared order is applied:
    // treating it as a patch anchored known rows in their old slots and
    // appended the new ones, which rewrote the order and left plans reading
    // pending -> completed -> in_progress -> pending.
    return mode !is null && mode.type == JSONType.string && mode.str == "patch";
}

// Validate before the tolerant persistence parser can discard malformed rows.
string planShapeError(JSONValue root)
{
    if (auto mode = "plan_mode" in root.object)
        if (mode.type != JSONType.string || !["merge", "full", "patch"].canFind(mode.str))
            return "Error: plan_mode must be merge, full or patch.";
    const patch = incrementalPlan(root);
    if ("plan_mode" in root.object && root["plan_mode"].str == "patch" &&
        "replace_entire_plan" in root.object && root["replace_entire_plan"].type == JSONType.true_)
        return "Error: patch mode cannot replace the plan.";
    auto plan = "plan" in root.object;
    if (plan is null)
    {
        if (!patch) return "";
        foreach (key; ["work_items", "work_context", "objective", "constraints", "decisions"])
            if (key in root.object) return "";
        return "Error: patch mode requires plan, action or task metadata updates.";
    }
    if (plan.type != JSONType.array || (false && !plan.array.length))
        return "Error: plan must be an array of steps.";
    bool[string] seen;
    const snapshotPlan = ("replace_entire_plan" in root.object && root["replace_entire_plan"].type == JSONType.true_) ||
        ("plan_mode" in root.object && root["plan_mode"].type == JSONType.string && root["plan_mode"].str == "full");
    foreach (row; plan.array)
    {
        if (row.type != JSONType.object) return "Error: every plan update must be an object.";
        foreach (key; ["id", "step", "status", "kind", "done", "blocker"])
            if (auto value = key in row.object)
                if (value.type != JSONType.string) return "Error: plan." ~ key ~ " must be a string.";
        if (patch)
        {
            const id = "id" in row.object ? row["id"].str.strip() : "";
            if (!id.length && (!("step" in row.object) || !("status" in row.object)))
                return "Error: update an existing stable id, or add a new step with its text and status.";
        }
        else if (snapshotPlan)
        {
            if (!("step" in row.object) || !row["step"].str.strip().length || !("status" in row.object))
                return "Error: full plan rows require step and status. For existing outcomes use plan_mode patch and id.";
        }
        else if (!("status" in row.object) ||
            ((!("step" in row.object) || !row["step"].str.strip().length) && !("id" in row.object)))
            return "Error: add a new step with its text and status, or update a known id with its status.";
        if (auto id = "id" in row.object)
            if (id.str.strip().length)
            {
                if (id.str in seen) return "Error: update each outcome ID once per call: " ~ id.str;
                seen[id.str] = true;
            }
        if (auto value = "status" in row.object)
            if (!["pending", "in_progress", "completed"].canFind(value.str)) return "Error: invalid plan status.";
        if (auto value = "step" in row.object)
            if (!value.str.strip().length) return "Error: plan step text must not be empty.";
        if (auto value = "kind" in row.object)
            if (!["research", "edit", "verify", "answer", "other"].canFind(value.str)) return "Error: invalid plan kind.";
        if (auto value = "evidence" in row.object)
        {
            if (value.type != JSONType.array) return "Error: evidence must contain tool-call IDs.";
            foreach (id; value.array)
                if (id.type != JSONType.string || !id.str.strip().length) return "Error: invalid evidence ID.";
        }
    }
    return "";
}

TaskStep[] normalizedPlan(const ref ChatSession session, JSONValue value, const(TaskStep)[] previous,
    bool retainCompleted = true, bool patch = false, string owner = "")
{
    if (patch)
    {
        auto merged = taskStepsToJson(previous);
        foreach (i, ref row; merged.array)
        {
            row["step"] = row["text"]; row.object.remove("text");
            row["kind"] = reconciledPlanKind(previous[i]);
        }
        foreach (update; value.array)
        {
            const id = "id" in update.object ? update["id"].str : "";
            const text = "step" in update.object ? update["step"].str : "";
            size_t at = merged.array.length;
            foreach (i, row; merged.array)
                if ((id.length && "id" in row.object && row["id"].str == id) ||
                    (!id.length && text.length && row["step"].str == text))
                { at = i; break; }
            if (at == merged.array.length) merged.array ~= update;
            else foreach (key, field; update.object) merged.array[at][key] = field;
        }
        value = merged;
    }
    // A terse update names only an id and status. Fill the recorded text before
    // parsing, because the persistence parser drops rows that carry no text.
    foreach (ref row; value.array)
        if (row.type == JSONType.object && "id" in row.object &&
            !("step" in row.object) && !("text" in row.object))
            foreach (old; previous)
                if (old.id == row["id"].str && old.text.length)
                { row["step"] = old.text; break; }
    auto steps = taskStepsFromJson(value);
    bool introducesWork;
    foreach (step; steps)
    {
        bool known;
        foreach (old; previous) if (samePlanStep(old, step)) { known = true; break; }
        if (!known) { introducesWork = true; break; }
    }
    if (!patch && retainCompleted && previous.length && !introducesWork)
    {
        // A submission that only updates existing outcomes is applied in
        // place: one progress row must neither reorder nor truncate the
        // checklist. New work keeps the position the submission declares.
        TaskStep[] updated;
        // `previous` arrives const; a mutable copy lets untouched outcomes be
        // carried into `updated` while the submitted rows replace the rest.
        foreach (old; previous)
        {
            bool replaced;
            foreach (step; steps)
                if (samePlanStep(old, step)) { updated ~= step; replaced = true; break; }
            if (!replaced)
                updated ~= TaskStep(old.text, old.status, old.id, old.kind,
                    old.done, old.evidence.dup, old.blocker);
        }
        steps = updated;
        // Completed rows are history, not current work: lift them above the
        // open rows even when the submission only updated known outcomes. A
        // reopened plan kept its finished final row below four reopened rows,
        // so the card read active -> pending -> done instead of done -> active.
        TaskStep[] doneRows, openRows;
        foreach (step; steps)
        {
            if (step.status == "completed") doneRows ~= step;
            else openRows ~= step;
        }
        if (doneRows.length && openRows.length) steps = doneRows ~ openRows;
    }
    if (retainCompleted && previous.length)
    {
        // A merge keeps the previous outcomes the submission omitted. Finished
        // work is history the checklist must not quietly drop, and it belongs
        // above the submitted rows; anchoring each one at its old neighbour
        // split the submitted sequence and left completed rows between the new
        // first step and its successor, so the card read pending -> completed
        // -> pending. Unfinished rows the submission does not place stay
        // outstanding and follow the declared sequence, as the tool promises
        // that omitted rows persist.
        TaskStep[] finished, outstanding;
        // The submission's own active step is where the plan stands. A row it
        // does not mention is paused there, not concurrently active: keeping
        // its old in_progress status made the card show two current steps and
        // read as pending -> ... -> active with no single position.
        bool submittedActive;
        foreach (step; steps)
            if (step.status == "in_progress") { submittedActive = true; break; }
        foreach (old; previous)
        {
            bool found;
            foreach (step; steps)
                if (samePlanStep(old, step)) found = true;
            if (found) continue;
            auto retained = TaskStep(old.text, old.status, old.id, old.kind,
                old.done, old.evidence.dup, old.blocker);
            if (old.status == "completed") finished ~= retained;
            else
            {
                if (submittedActive && retained.status == "in_progress")
                    retained.status = "pending";
                outstanding ~= retained;
            }
        }
        if (finished.length) steps = finished ~ steps;
        if (outstanding.length) steps ~= outstanding;
    }
    string[string] index;
    size_t[] path;
    bool indexed;
    foreach (ref step; steps)
    {
        foreach (old; previous)
            if ((step.id.length && old.id == step.id) || (!step.id.length && old.text == step.text))
            {
                if (!step.id.length) step.id = old.id;
                if (!step.text.length) step.text = old.text;
                if (!step.kind.length) step.kind = reconciledPlanKind(old);
                if (!step.done.length) step.done = old.done;
                if (old.status == "completed" && step.status != "completed") step.evidence = null;
                else if (!step.evidence.length) step.evidence = old.evidence.dup;
                break;
            }
        if (!step.id.length) step.id = "step-" ~ sha256Of(session.contract.id ~ "\n" ~ owner ~ "\n" ~ step.text).toHexString()[0 .. 16].idup;
        if (!step.kind.length) step.kind = inferredPlanKind(step.text);
        if (!step.done.length) step.done = step.text;
        // A completed outcome cites the successful receipt that established it,
        // so plan progress is evidence, not a self-declaration.
        if (step.status == "completed" && !step.evidence.length)
        {
            if (!indexed) { index = taskEvidenceIndex(session); path = taskMessagePath(session); indexed = true; }
            foreach_reverse (slot; path)
            {
                const ref message = session.messages[slot];
                const id = message.toolCallId.length ? message.toolCallId : message.id;
                if (auto proof = id in index)
                    if (compatibleEvidence(step, *proof, false))
                    { step.evidence = [id]; break; }
            }
        }
    }
    // The submitted array is the order the model declared its work in, so it
    // is applied as given. Pulling known rows ahead and pushing discoveries to
    // the end silently rewrote that order: a plan updated with a new first step
    // kept the old first row in place and appended the new one, and the card
    // showed a pending step above completed ones.
    return steps;
}

string planUpdateText(const ref ChatSession session, string arguments)
{
    const root = parseJSON(arguments);
    if ("parent_id" in root.object)
    {
        import auroraopencode.taskmutation : subplanUpdateText;
        return subplanUpdateText(session,arguments);
    }
    const replacement = "replace_entire_plan" in root.object && root["replace_entire_plan"].type == JSONType.true_;
    const snapshot = replacement || ("plan_mode" in root.object &&
        root["plan_mode"].type == JSONType.string && root["plan_mode"].str == "full");
    const(TaskStep)[] steps = "plan" in root.object ? normalizedPlan(session, root["plan"], session.taskSteps, !snapshot, incrementalPlan(root)) : session.taskSteps;
    auto output = appender!string();
    output.put("Plan updated");
    if (auto reason = "explanation" in root.object)
        if (reason.type == JSONType.string && reason.str.length) output.put(" (" ~ reason.str ~ ")");
    output.put(":");
    if ("plan" in root.object)
    {
        const changes = planChangeLines(session.taskSteps, steps);
        if (changes.length > 0)
            foreach (change; changes) output.put("\n- " ~ change);
        else output.put("\n- No checklist changes.");
    }
    if ("plan" in root.object) foreach (i, step; steps)
    {
        const marker = step.status == "completed" ? "[x]" : step.status == "in_progress" ? "[>]" : "[ ]";
        output.put("\n" ~ to!string(i + 1) ~ ". " ~ marker ~ " " ~ step.text);
        if (step.done.length) output.put(" (done: " ~ step.done ~ ")");
        output.put(" [id: " ~ step.id ~ "]");
    }
    if (!("plan" in root.object)) output.put(" checklist retained.");
    if ("work_items" in root.object)
    {
        import auroraopencode.worktracking : normalizedWorkItems;
        foreach (item; normalizedWorkItems(session, root, steps))
            foreach (row; root["work_items"].array)
                if (("id" in row.object && row["id"].str == item.step.id) ||
                    (!("id" in row.object) && "step" in row.object && row["step"].str == item.step.text))
                {
                    output.put("\nWork " ~ item.step.id ~ " [" ~ item.step.status ~ "] " ~ item.step.text ~
                        (item.required ? " (required)" : " (follow-up)"));
                    break;
                }
    }
    return output.data;
}

private string planStatusLabel(string status)
{
    return status == "in_progress" ? "in progress" : status;
}

/// Name the deltas between the live checklist and the submitted one. This is
/// the tool result's content, so it explains what a plan update changed even
/// when experimental strict-plan formatting is disabled.
private string[] planChangeLines(const(TaskStep)[] previous,
    const(TaskStep)[] steps)
{
    string[] changes;
    bool[] matched;
    matched.length = previous.length;
    size_t lastIndex = size_t.max;
    int matchedCount;
    bool reordered;
    foreach (step; steps)
    {
        size_t oldIndex = size_t.max;
        foreach (i, old; previous)
            if (samePlanStep(old, step))
            {
                oldIndex = i;
                break;
            }
        if (oldIndex == size_t.max)
        {
            changes ~= "Added \"" ~ step.text ~ "\" (" ~
                planStatusLabel(step.status) ~ ")";
            continue;
        }
        matched[oldIndex] = true;
        if (matchedCount > 0 && oldIndex < lastIndex) reordered = true;
        lastIndex = oldIndex;
        ++matchedCount;
        const old = previous[oldIndex];
        if (old.status != step.status)
            changes ~= "\"" ~ step.text ~ "\": " ~
                planStatusLabel(old.status) ~ " -> " ~
                planStatusLabel(step.status);
        if (old.text != step.text)
            changes ~= "Renamed \"" ~ old.text ~ "\" to \"" ~ step.text ~ "\"";
        if (old.done != step.done)
            changes ~= "Acceptance updated for \"" ~ step.text ~ "\"";
        if (old.blocker != step.blocker)
            changes ~= step.blocker.length
                ? "Blocker for \"" ~ step.text ~ "\": " ~ step.blocker
                : "Blocker cleared for \"" ~ step.text ~ "\"";
    }
    foreach (i, old; previous)
        if (!matched[i] && old.status != "completed")
            changes ~= "Removed \"" ~ old.text ~ "\"";
    if (reordered) changes ~= "Reordered outcomes";
    return changes;
}

TaskWorkContext workContextForPlan(const ref ChatSession session, const(TaskStep)[] steps, JSONValue root = JSONValue.init)
{
    TaskWorkContext result;
    size_t current = steps.length;
    foreach (i, step; steps) if (step.status == "in_progress") { current = i; break; }
    if (current == steps.length)
        foreach (i, step; steps) if (step.status != "completed") { current = i; break; }
    if (current == steps.length && steps.length) return result;
    if (!steps.length)
    {
        result = session.contract.work;
        result.stepId = ""; result.nextStepId = "";
        if (!result.action.length) result.action = session.objective;
    }
    if (current < steps.length && session.contract.work.stepId == steps[current].id) result = session.contract.work;
    if (current < steps.length)
    {
        result.stepId = steps[current].id;
        if (!result.action.length) result.action = steps[current].text;
    }
    size_t next = steps.length;
    foreach (i, step; steps[min(current + 1, steps.length) .. $])
        if (step.status != "completed") { next = current + 1 + i; break; }
    if (next == steps.length)
        foreach (i, step; steps[0 .. current])
            if (step.status != "completed") { next = i; break; }
    const nextId = next < steps.length ? steps[next].id : "";
    if (result.nextStepId != nextId || !result.nextAction.length)
        result.nextAction = next < steps.length ? steps[next].text : "";
    result.nextStepId = nextId;
    string activeItem;
    foreach (item; session.contract.workItems)
        if (item.parentId == result.stepId && item.step.status == "in_progress" && item.required)
        {
            activeItem = item.step.id;
            if (result.workItemId != activeItem)
            {
                result.action = item.step.text;
                result.nextAction = next < steps.length ? steps[next].text : "";
                foreach (remaining; session.contract.workItems)
                    if (remaining.parentId == result.stepId && remaining.required && remaining.step.status == "pending")
                    { result.nextAction = remaining.step.text; break; }
            }
            break;
        }
    if (!activeItem.length && result.workItemId.length)
    {
        result.action = current < steps.length ? steps[current].text : session.objective;
        result.nextAction = next < steps.length ? steps[next].text : "";
        foreach (remaining; session.contract.workItems)
            if (remaining.parentId == result.stepId && remaining.required && remaining.step.status == "pending")
            { result.nextAction = remaining.step.text; break; }
    }
    result.workItemId = activeItem;
    if (root.type != JSONType.object) return result;
    if (auto context = "work_context" in root.object)
    {
        if (context.type == JSONType.null_)
        { ChatSession empty; result = workContextForPlan(empty, steps); }
        else if (context.type == JSONType.object)
        {
            const originalAction = session.contract.work.action.length ? session.contract.work.action : result.action;
            foreach (i, key; ["action", "next_action", "detour_reason", "done_when", "return_to"])
                if (auto field = key in context.object)
                    if (field.type == JSONType.string)
                    {
                        const text = field.str.strip();
                        switch (i)
                        {
                            case 0: result.action = text; break;
                            case 1: result.nextAction = text; break;
                            case 2:
                                if (result.detourReason != text) { result.doneWhen = ""; result.returnTo = ""; }
                                result.detourReason = text; break;
                            case 3: result.doneWhen = text; break;
                            case 4: result.returnTo = text; break;
                            default: break;
                        }
                    }
            if (result.detourReason.length && !result.returnTo.length) result.returnTo = originalAction;
            if (result.detourReason.length && !result.doneWhen.length) result.doneWhen = current < steps.length ? steps[current].done : session.objective;
            if (!result.detourReason.length) { result.doneWhen = ""; result.returnTo = ""; }
            if (!result.action.length) result.action = current < steps.length ? steps[current].text : session.objective;
        }
    }
    // Moving to independent work can be legitimate. Keep the paused outcome's
    // return point even when the model supplied only the explanation.
    bool explicitReturn;
    if (auto context = "work_context" in root.object)
        if (context.type == JSONType.object)
            if (auto field = "return_to" in context.object)
                explicitReturn = field.type == JSONType.string && field.str.strip().length > 0;
    foreach (old; session.taskSteps)
            if (old.status == "in_progress" && old.id != result.stepId)
                foreach (step; steps)
                    if (samePlanStep(old, step) && step.status == "pending")
                        if (auto reason = "explanation" in root.object)
                            if (reason.type == JSONType.string && reason.str.strip().length)
                            {
                                if (!result.detourReason.length) result.detourReason = reason.str.strip();
                                if (!result.doneWhen.length) result.doneWhen = steps[current].done;
                                if (!explicitReturn)
                                    result.returnTo = session.contract.work.stepId == old.id && session.contract.work.action.length
                                        ? session.contract.work.action : old.text;
                            }
    return result;
}

NestedPlan[] retainNestedWork(const(TaskStep)[] previous, const(TaskStep)[] steps, const(NestedPlan)[] plans)
{
    NestedPlan[] result;
    foreach (plan; plans)
        if (nestedPlanParentIndex(plan, previous) != size_t.max)
        {
            const parent = previous[nestedPlanParentIndex(plan, previous)];
            foreach (i, step; steps)
                if ((parent.id.length && step.id == parent.id) || (!parent.id.length && step.text == parent.text))
                {
                    TaskStep[] children;
                    foreach (child; plan.steps)
                        children ~= TaskStep(child.text, child.status, child.id, child.kind, child.done, child.evidence.dup, child.blocker);
                    auto retained = NestedPlan(i + 1, children, plan.expanded);
                    retained.parentId = step.id;
                    if (parent.status != "in_progress" && step.status == "in_progress") retained.expanded = true;
                    result ~= retained;
                    break;
                }
        }
    return result;
}

string planUpdateError(const ref ChatSession session, string arguments, const(TaskStep)[] previous)
{
    JSONValue root;
    try root = parseJSON(arguments);
    catch (Exception) return "Error: invalid plan JSON.";
    if (root.type != JSONType.object) return "Error: update_plan requires an object.";
    const shapeError = planShapeError(root);
    if (shapeError.length) return shapeError;
    // A full snapshot or explicit replacement is the model's whole plan. An
    // empty one would erase the checklist the user is watching with no outcome
    // to show; refuse it while a plan exists. Clearing a plan is a user-facing
    // task/goal change, not a plan update.
    const snapshotRequest = ("replace_entire_plan" in root.object &&
        root["replace_entire_plan"].type == JSONType.true_) ||
        ("plan_mode" in root.object && root["plan_mode"].type == JSONType.string &&
         root["plan_mode"].str == "full");
    if (snapshotRequest && previous.length)
        if (auto rows = "plan" in root.object)
            if (rows.type == JSONType.array && rows.array.length == 0)
                return "Error: an empty snapshot cannot clear the existing " ~
                    to!string(previous.length) ~ "-outcome plan. Update the outcomes " ~
                    "in place, or submit the replacement outcomes explicitly.";
    // A row that only names an id and status updates that recorded outcome, so
    // the id must exist. Rows that carry their own text may still add work.
    if (auto rows = "plan" in root.object)
        foreach (row; rows.array)
            if ("id" in row.object && (!("step" in row.object) || !("status" in row.object)))
            {
                bool found;
                foreach (step; previous) if (step.id == row["id"].str) found=true;
                if (!found) return "Error: unknown stable step ID. Add a new outcome with step and status, or reuse an existing ID.";
            }
    if (!false)
    {
        if (auto explanation = "explanation" in root.object)
            if (explanation.type != JSONType.string) return "Error: explanation must be a string.";
        const(TaskStep)[] steps = previous;
        if (auto plan = "plan" in root.object)
        {
            // An empty merge is a no-op; explicit replacement can clear the
            // ordinary plan. Tracked mode requires at least one outcome.
            if (plan.type != JSONType.array)
                return "Error: plan must be an array.";
            foreach (row; plan.array)
                if (auto id = "id" in row.object)
                    foreach (item; session.contract.workItems)
                        if (item.step.id == id.str)
                            return "Error: '" ~ id.str ~ "' is an action ID. Update it in work_items, not plan. " ~
                                "read_plan view=details collection=outcomes returns outcome IDs; collection=actions returns action IDs.";
            steps = normalizedPlan(session, *plan, previous, false, incrementalPlan(root));
            // Advisory plans may reflect concurrent work. Ordering and a
            // single active step belong only to explicitly enabled strict mode.
        }
        // Ordinary mode does not enforce the tracked-plan upkeep cycle, but
        // work items still record real outcomes. Completing one with invented
        // evidence, an invalid status or an unfinished required child is a
        // state error in either mode.
        if (auto replacement = "replace_entire_plan" in root.object)
            if (replacement.type == JSONType.true_)
            {
                // A recorded outcome is the model's own commitment. Replacing
                // the plan cannot silently delete unfinished work: it needs a
                // new user scope, an explicit request to replace it, or a
                // concrete explanation.
                string reason;
                if (auto field = "explanation" in root.object)
                    if (field.type == JSONType.string) reason = field.str.strip();
                bool unfinished;
                foreach (step; previous) if (step.status != "completed") unfinished = true;
                const request = latestTaskRequest(session).toLower();
                if (unfinished && !explicitlyNewTask(request) &&
                    !explicitPlanReplacementRequested(request) && !reason.length)
                    return "Error: replacing unfinished outcomes requires an explicit user scope change or a concrete explanation. Preserve their IDs and statuses, or explain why the evidence changes the plan.";
            }
        // Completing an outcome is a claim about executed work: it must cite a
        // compatible successful receipt. A file write cannot tick a check.
        auto evidence = taskEvidenceIndex(session);
        foreach (step; steps)
        {
            if (step.status != "completed") continue;
            // Without an accepted task scope there is no receipt ledger to
            // hold an advisory checklist to.
            if (!session.contract.id.length) continue;
            bool wasCompleted;
            foreach (old; previous)
                if (samePlanStep(old, step) && old.status == "completed") wasCompleted = true;
            if (wasCompleted) continue;
            const completionError = planCompletionError(session, step, evidence);
            if (completionError.length) return completionError;
        }
        import auroraopencode.worktracking : workItemsError;
        return workItemsError(session, root, steps);
    }
    if (auto rows = "plan" in root.object)
        foreach (row; rows.array)
            if (auto id = "id" in row.object)
            {
                bool outcome;
                foreach (old; previous) if (old.id == id.str) outcome = true;
                if (!outcome)
                    foreach (item; session.contract.workItems)
                        if (item.step.id == id.str)
                            return "Error: '" ~ id.str ~ "' is an action ID. Update it in work_items, not plan. " ~
                                "read_plan view=details collection=outcomes returns outcome IDs; collection=actions returns action IDs.";
            }
    if ("plan_mode" in root.object && root["plan_mode"].str == "patch" && "plan" in root.object)
        foreach (row; root["plan"].array)
        {
            bool found;
            foreach (old; previous) if ("id" in row.object && old.id == row["id"].str) { found = true; break; }
            if (!found) return "Error: patch mode updates existing stable IDs; use merge mode to add a new outcome.";
        }
    bool update;
    foreach (key; ["plan", "work_items", "work_context", "objective", "constraints", "decisions"]) if (key in root.object) update = true;
    if (!update) return "Error: provide plan, work_items, work_context or task metadata.";
    if (auto plan = "plan" in root.object)
        if (plan.type != JSONType.array || !plan.array.length) return "Error: plan must be a non-empty array.";
    string[string] evidenceIndex;
    bool indexed;
    string reason;
    if (auto field = "explanation" in root.object)
    {
        if (field.type != JSONType.string) return "Error: explanation must be a string.";
        reason = field.str.strip();
    }
    bool replacement;
    if (auto f = "replace_entire_plan" in root.object) replacement = f.type == JSONType.true_;
    if (replacement)
    {
        const request = latestTaskRequest(session).toLower();
        if (!explicitlyNewTask(request) && !explicitPlanReplacementRequested(request) && !reason.length)
            return "Error: replacing unfinished outcomes requires an explicit user scope change or a concrete explanation. Preserve their IDs and statuses, or explain why the evidence changes the plan.";
    }
    const(TaskStep)[] steps = "plan" in root.object ? normalizedPlan(session, root["plan"], previous, !replacement, incrementalPlan(root)) : previous;
    string[] reopened;
    if (auto field = "reopen_steps" in root.object)
    {
        if (field.type != JSONType.array) return "Error: reopen_steps must contain stable outcome IDs.";
        foreach (entry; field.array)
        {
            if (entry.type != JSONType.string || !entry.str.strip().length)
                return "Error: reopen_steps must contain stable outcome IDs.";
            reopened ~= entry.str;
        }
    }
    const revision = inspectPlanRevision(previous, steps);
    if (!replacement)
    {
        if (revision.needsReason() && !reason.length)
            return "Error: explain a dropped unfinished outcome, changed acceptance, or a paused/skipped outcome in explanation. Tie the change to the user's goal or a concrete finding; preserve unfinished work.";
        foreach (id; revision.reopened)
            if (!reopened.canFind(id))
                return "Error: completed outcome '" ~ id ~ "' cannot silently become unfinished. List its ID in reopen_steps and explain the new defect or changed requirement.";
        foreach (id; reopened)
            if (!revision.reopened.canFind(id)) return "Error: reopen_steps names an outcome that is not being reopened: " ~ id;
    }
    if (auto context = "work_context" in root.object)
    {
        if (context.type != JSONType.object && context.type != JSONType.null_)
            return "Error: work_context must be an object, or null to clear a detour.";
        if (context.type == JSONType.object)
        {
            foreach (key; ["step_id", "action", "next_action", "detour_reason", "done_when", "return_to"])
                if (auto field = key in context.object)
                    if (field.type != JSONType.string) return "Error: work_context." ~ key ~ " must be a string.";
            const work = workContextForPlan(session, steps, root);
            if (auto id = "step_id" in context.object)
                if (id.str.length && id.str != work.stepId)
                    return "Error: work_context belongs to the active step " ~ work.stepId ~ ". Omit step_id to bind it automatically.";
            if (work.detourReason.length && (!work.doneWhen.length || !work.returnTo.length))
                return "Error: record done_when and return_to for the detour, preserving its parent outcome.";
        }
    }
    foreach (old; previous)
        if (old.status != "completed" && !replacement)
        {
            bool retained;
            foreach (step; steps) if (samePlanStep(old, step)) retained = true;
            if (!retained)
            {
                // A stable ID is part of the outcome's identity. Reusing its
                // text under a new ID breaks evidence and history links.
                foreach (step; steps)
                    if (step.text == old.text && step.id != old.id)
                        return "Error: unfinished outcome omitted: " ~ old.text ~ " [id: " ~ old.id ~
                            "]. Reuse its existing stable ID; do not rename outcome IDs. Use plan_mode=patch with existing outcome IDs to preserve untouched outcomes.";
                if (!reason.length)
                    return "Error: unfinished outcome omitted: " ~ old.text ~ " [id: " ~ old.id ~
                        "]. Use plan_mode=patch with existing outcome IDs to preserve untouched outcomes, or explain why the evidence makes this outcome obsolete. Action IDs belong in work_items.";
            }
        }
    if (!("plan" in root.object))
    {
        import auroraopencode.worktracking : workItemsError;
        return workItemsError(session, root, steps);
    }
    bool[string] ids;
    bool[string] texts;
    int active;
    foreach (step; steps)
    {
        if (step.id in ids) return "Error: duplicate plan step ID: " ~ step.id;
        ids[step.id] = true;
        const text = step.text.strip().toLower();
        if (text in texts) return "Error: duplicate plan outcome: " ~ step.text ~ ". Reuse its existing stable ID.";
        texts[text] = true;
        if (step.status == "in_progress" && ++active > 1) return "Error: at most one plan outcome may be in_progress.";
        bool unchangedCompleted;
        foreach (old; previous)
        {
            if (samePlanStep(old, step) && old.status == "completed" && step.status == "completed" &&
                ((old.done.length && old.done != step.done) || (old.kind.length && old.kind != step.kind)))
                return "Error: completed acceptance cannot silently change. Reopen the outcome with a reason, or add a justified follow-up outcome.";
            if (old.status == "completed" && step.status == "completed" && samePlanStep(old, step) &&
                old.kind == step.kind && old.done == step.done && old.evidence == step.evidence)
                unchangedCompleted = true;
        }
        if (unchangedCompleted || step.status != "completed") continue;
        if (!indexed) { evidenceIndex = taskEvidenceIndex(session); indexed = true; }
        const completionError = planCompletionError(session, step, evidenceIndex);
        if (completionError.length) return completionError;
    }
    import auroraopencode.worktracking : workItemsError;
    return workItemsError(session, root, steps);
}

string explorationGuidance(const ref ChatSession session)
{
    const intent = requestIntent(latestTaskRequest(session));
    if (intent == RequestIntent.analysis || intent == RequestIntent.clarification)
        return "Exploration checkpoint: synthesize the supported findings for the current request. " ~
            "Before another lookup, name the remaining unknown. Reuse recorded evidence, batch independent reads, " ~
            "and stop when the requested analysis is supported. Analysis alone does not authorize edits.";
    return "Exploration checkpoint: act when the target and intended behavior are supported. " ~
        "Before another lookup, name the remaining unknown. Batch independent reads and related edits. " ~
        "Record a short outcome plan if this has become substantial work. Verify proportionally; " ~
        "after repeated failure, change the hypothesis or reduce the failing case.";
}
