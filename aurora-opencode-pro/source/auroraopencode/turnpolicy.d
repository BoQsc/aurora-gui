module auroraopencode.turnpolicy;

import auroraopencode.core : ChatSession, activeMessagePath;
import auroraopencode.planmode : planModeProposalPending;
import std.string : strip;

enum TurnAction { settle, failed, interrupted, applySteering, request, waitInput, waitChildren, reportChild }

struct TurnPolicy
{
    bool cancelled, toolsEnabled, orchestratorEnabled, pendingChildren, diagnosticAvailable;
    bool strictPlan;
    int speakerToolRoundsBase = -1;
    int toolRounds;
    string finishReason;
}

/// One settlement decision for desktop and actors. The model owns the
/// conversation: a normal reply ends the turn, a tool call continues it, and
/// only an explicit user boundary (Stop, queued steering, Plan mode) pauses it.
/// There is no intent classification, goal continuation, completion
/// assessment, handoff or operation dispatch here.
struct TurnDecision
{
    TurnAction action;
    string turnStatus, taskStatus, guidance, recordedSummary, status, nextSpeaker;
    string settleGoal;
    bool advanceHop, clearNextSpeaker, clearDiagnostic, clearBlocker, advanceGoal;
    int diagnosticRequests;
    int recoveryDelayMs;
    bool operationRequired;

    bool continues() const
    {
        return action == TurnAction.request || action == TurnAction.applySteering ||
            action == TurnAction.waitChildren;
    }
}

bool hasIncompleteTaskSteps(const ref ChatSession session)
{
    foreach (step; session.taskSteps) if (step.status != "completed") return true;
    foreach (plan; session.nestedPlans)
        foreach (step; plan.steps) if (step.status != "completed") return true;
    return false;
}

/// A delivered answer is already settled by the natural loop. Kept for callers
/// that resume a saved conversation; it no longer invents a new decision.
bool settleDeliveredTurn(ref ChatSession session, bool toolsEnabled)
{
    return false;
}

/// The natural loop never re-opens a finished reply to select an operation.
bool operationRecoveryNeeded(const ref ChatSession session, bool toolsEnabled)
{
    return false;
}

TurnDecision decideTurn(const ref ChatSession session, const TurnPolicy policy)
{
    return decideCurrentTurn(session, policy);
}

private TurnDecision decideCurrentTurn(const ref ChatSession session, const TurnPolicy policy)
{
    TurnDecision result;
    result.turnStatus = session.turnStatus;
    result.taskStatus = session.taskStatus;

    if (policy.cancelled)
    {
        result.action = TurnAction.interrupted;
        result.turnStatus = "interrupted";
        if (!result.taskStatus.length) result.taskStatus = "active";
        return result;
    }

    if (session.queuedGuidance.length)
    {
        result.action = TurnAction.applySteering;
        result.turnStatus = "running";
        result.taskStatus = "active";
        result.status = "Applying queued guidance…";
        return result;
    }

    // Plan mode is the one user-controlled boundary: a recorded proposal waits
    // for the user's approval. It is not a harness guess about what to do.
    if (planModeProposalPending(session))
    {
        result.action = TurnAction.waitInput;
        result.turnStatus = "completed";
        result.taskStatus = "waiting_input";
        result.status = "Plan proposed · approve or adjust it to continue.";
        return result;
    }

    bool sawReply;
    bool hasCalls;
    bool usable;
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.internal) continue;
        if (message.role != "assistant") continue;
        sawReply = true;
        hasCalls = message.toolCalls.length > 0;
        usable = !message.failed && message.finishReason != "length" &&
            message.finishReason != "max_tokens" && !hasCalls &&
            message.content.strip.length > 0;
        break;
    }

    if (hasCalls)
    {
        // Defensive: normally the tool owner has already executed the batch and
        // requested the next round. Never invent guidance or a new phase.
        result.action = TurnAction.request;
        result.turnStatus = "running";
        result.taskStatus = "active";
        result.status = "Running tools…";
        return result;
    }

    if (sawReply && !usable)
    {
        result.action = TurnAction.failed;
        result.turnStatus = "failed";
        result.taskStatus = "active";
        result.status = "The model returned no usable answer.";
        return result;
    }

    result.action = TurnAction.settle;
    result.turnStatus = "completed";
    result.taskStatus = "completed";
    result.clearBlocker = session.taskStatus == "waiting_input";
    return result;
}
