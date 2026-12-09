module auroraopencode.planreminder;

import auroraopencode.core : ChatSession, ChatMessage, activeMessagePath;
import auroraopencode.requestintent : answerOnlyRequest, workRestrictionRequest;
import auroraopencode.toolprogresspolicy : isMutatingTool;
import std.algorithm : canFind;
import std.string : startsWith, toLower;

enum planReminderMarker = "Planning reminder: ";
// A recorded plan is the model's own commitment for this request. Ending the
// turn with steps still open used to be legal because plans were advisory, so
// a final answer could walk away from half the checklist. The first round is
// spent on finishing or reconciling it; the cap keeps a repeating answer from
// looping forever.
enum planContinuationMarker = "Plan continuation: unfinished steps\n";
enum planContinuationLimit = 2;
// An investigation reminder that waits for the whole exploration budget is
// already too late to shape the work. Two meaningful observations are enough
// to know whether the task needs a plan, and a repeat keeps an ignored
// advisory from disappearing for the rest of a long turn.
enum planReminderAfterInvestigations = 2;
enum planReminderAfterMutations = 1;
enum planReminderRepeatAfterToolResults = 4;
enum planReminderMaxPerTurn = 3;
// A recorded plan only helps while it stays current. A plan with unfinished
// steps that runs this many tool results without an update_plan call has
// drifted from the work and gets the same bounded nudge.
enum planUpkeepAfterToolResults = 8;

private bool investigationTool(string name)
{
    switch (name)
    {
        case "read", "grep", "glob", "list", "read_plan", "read_history",
            "process", "tool_status", "environment", "webfetch", "websearch",
            "run", "dshell", "view_image", "screen", "checksum", "computer":
            return true;
        default:
            return false;
    }
}

private bool mutationTool(string name)
{
    return isMutatingTool(name) || name == "sync" || name == "rebuild";
}

struct PlanTurnState
{
    int investigations, mutations, toolResults, reminders;
    int lastReminderAt = -1;
    int toolResultsSincePlan;
    bool planRecorded;
}

/// Count the current user turn only. A new real request resets the reminder.
PlanTurnState planTurnState(const ref ChatSession session)
{
    PlanTurnState result;
    foreach (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.role == "user" && !message.internal)
        {
            result = PlanTurnState.init;
            continue;
        }
        if (message.internal && message.role == "user" &&
            message.content.startsWith(planReminderMarker))
        {
            ++result.reminders;
            result.lastReminderAt = result.toolResults;
            continue;
        }
        if (message.role != "tool") continue;
        ++result.toolResults;
        if (!message.failed &&
            (message.toolName == "update_plan" || message.toolName == "update_subplan"))
        {
            result.planRecorded = true;
            result.toolResultsSincePlan = 0;
            continue;
        }
        if (message.failed) continue;
        ++result.toolResultsSincePlan;
        if (mutationTool(message.toolName))
        {
            ++result.mutations;
            continue;
        }
        if (investigationTool(message.toolName))
            ++result.investigations;
    }
    return result;
}

private bool planHasIncompleteWork(const ref ChatSession session)
{
    foreach (step; session.taskSteps)
        if (step.status != "completed") return true;
    foreach (plan; session.nestedPlans)
        foreach (step; plan.steps)
            if (step.status != "completed") return true;
    return false;
}

/// The open steps of the current plan, newest wording first so the reply can
/// name what is actually missing instead of repeating a generic instruction.
private string[] openPlanSteps(const ref ChatSession session)
{
    string[] open;
    foreach (step; session.taskSteps)
        if (step.status != "completed")
            open ~= (step.id.length ? step.id ~ ": " : "") ~ step.text;
    foreach (plan; session.nestedPlans)
        foreach (step; plan.steps)
            if (step.status != "completed")
                open ~= (step.id.length ? step.id ~ ": " : "") ~ step.text;
    return open;
}

/// Continuations already spent in this turn. The marker records the advisory
/// round, so the decision is stable across requests instead of recomputing an
/// invisible budget.
int planContinuationsThisTurn(const ref ChatSession session)
{
    int count;
    foreach (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.role == "user" && !message.internal) count = 0;
        else if (message.internal && message.role == "user" &&
            message.content.startsWith(planContinuationMarker)) ++count;
    }
    return count;
}

/// True while the reply must not settle on a plan for this task that still has
/// open steps. The plan may have been recorded in an earlier turn; it is the
/// same task's checklist, so the bounded continuation keeps it from being
/// abandoned. A direct question still gets its answer, and a completed plan
/// never gates.
bool planContinuationDue(const ref ChatSession session)
{
    if (!planHasIncompleteWork(session)) return false;
    if (planContinuationsThisTurn(session) >= planContinuationLimit) return false;
    string request;
    foreach (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.role == "user" && !message.internal) request = message.content;
    }
    // A question or an explain-only restriction answers where it stands; it
    // cannot be turned into another work round by an open checklist.
    if (request.length && (answerOnlyRequest(request) || workRestrictionRequest(request))) return false;
    return true;
}

string planContinuationText(const ref ChatSession session)
{
    string steps;
    foreach (step; openPlanSteps(session))
    {
        if (steps.length < 900) steps ~= "- " ~ step ~ "\n";
    }
    string request;
    foreach (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.role == "user" && !message.internal) request = message.content;
    }
    // A scope change leaves outcomes from the earlier scope behind. The model
    // must remove them deliberately (update_plan requires an explanation) or it
    // will carry an obsolete Pro step beside the new work.
    const narrowed = request.length && scopeNarrowedRequest(request);
    return planContinuationMarker ~
        "The reply is settling while its recorded plan still has open steps:\n" ~ steps ~
        (narrowed ? "The current request narrows the scope: remove outcomes that no longer belong " ~
            "(update_plan requires an explanation for dropping an unfinished outcome) and mark the actual outcomes done. " : "") ~
        "Finish them, or call update_plan to mark what is actually done and record a concrete blocker for what is not. " ~
        "Do not drop a step that is still required and do not describe the task as complete. " ~
        "The plan is a tool: keep it current rather than adding bookkeeping steps.";
}

/// The user changed or narrowed the task's scope. The phrase list is a hint for
/// reconciliation, never a gate: an ordinary request still follows the same
/// bounded continuation.
private bool scopeNarrowedRequest(string text)
{
    const value = " " ~ text.toLower ~ " ";
    foreach (phrase; [" leave ", " alone ", " untouched ", " out of scope ",
            " don't touch ", " dont touch ", " do not touch ", " without touching ",
            " only ", " exclude ", " excluding ", " no changes to ", " keep it as is "])
        if (value.canFind(phrase)) return true;
    return false;
}

/// Remind after the initial investigation, after the first change when no plan
/// exists, and again while the reminder is ignored. A recorded plan with
/// unfinished steps is also reconciled after a long run of tool results.
/// It never gates a tool, forces a plan update or repeats without bound.
bool planReminderDue(const ref ChatSession session)
{
    const state = planTurnState(session);
    if (state.reminders >= planReminderMaxPerTurn) return false;
    const planExists = session.taskSteps.length > 0 || session.nestedPlans.length > 0;
    const incomplete = planHasIncompleteWork(session);
    // A completed plan from an earlier turn is history, not a plan for the
    // current request. Treating it as current suppressed every reminder for
    // new work, so the model only recorded the new checklist after finishing
    // it. Only an incomplete plan or one recorded in this turn can own the
    // current work.
    if (!planExists || (!state.planRecorded && !incomplete))
    {
        if (state.investigations < planReminderAfterInvestigations &&
            state.mutations < planReminderAfterMutations) return false;
        return state.reminders == 0 ||
            state.toolResults >= state.lastReminderAt + planReminderRepeatAfterToolResults;
    }
    if (state.toolResultsSincePlan < planUpkeepAfterToolResults) return false;
    return state.reminders == 0 ||
        state.toolResults >= state.lastReminderAt + planUpkeepAfterToolResults;
}

string planReminderText()
{
    return planReminderMarker ~
        "You have completed the initial investigation for this request. Record a short plan with update_plan " ~
        "for the remaining work, then follow it and revise it when unexpected work appears. " ~
        "The plan is a tool, not a gate; do not add bookkeeping steps.";
}

/// The reminder that matches why it is due now. The first advisory stays
/// short; repeats are explicit that the previous reminder was not acted on.
string planReminderText(const ref ChatSession session)
{
    const state = planTurnState(session);
    const planExists = session.taskSteps.length > 0 || session.nestedPlans.length > 0;
    if (planExists && planHasIncompleteWork(session))
        return planReminderMarker ~
            "Your recorded plan still has unfinished steps and has not been updated for several tool results. " ~
            "Reconcile it now with update_plan: mark what is actually done, state what remains, and continue following it. " ~
            "The plan is a tool, not a gate.";
    if (planExists)
        return planReminderMarker ~
            "Your existing plan is complete, but this request is still being worked without a current plan. " ~
            "Record the remaining work for this request with update_plan now, then follow and revise it. " ~
            "The plan is a tool, not a gate.";
    if (state.mutations > 0)
        return planReminderMarker ~
            "You have started changing this request's work without a recorded plan. Record the remaining work with update_plan now, " ~
            "then follow it and revise it as findings change. The plan is a tool, not a gate.";
    if (state.reminders > 0)
        return planReminderMarker ~
            "You still have not recorded a plan for this request. Call update_plan now with the concrete remaining work, " ~
            "then follow it and revise it as findings change. The plan is a tool, not a gate.";
    return planReminderText();
}
