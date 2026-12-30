module auroraopencode.turnpolicy;

import auroraopencode.core : ChatSession, activeMessagePath;
import auroraopencode.planmode : planModeProposalPending;

import auroraopencode.executioncontrol : executionState, executionShouldContinue;
import auroraopencode.taskcontinuation : taskAwaitingInput;

import std.string : startsWith, strip, toLower;

enum TurnAction { settle, failed, interrupted, applySteering, request, waitInput, waitChildren, reportChild }

struct TurnPolicy
{
    bool cancelled, toolsEnabled, orchestratorEnabled, pendingChildren, diagnosticAvailable;
    bool strictPlan;
    int speakerToolRoundsBase = -1;
    int toolRounds;
    string finishReason;
}

/// One settlement decision for desktop and actors. A normal reply ends the
/// turn, a tool call continues it, and an operation dispatch is requested only
/// when a terminal reply leaves recorded work unresolved.
struct TurnDecision
{
    TurnAction action;
    string turnStatus, taskStatus, guidance, recordedSummary, status, nextSpeaker;
    string settleGoal;
    bool advanceHop, clearNextSpeaker, clearDiagnostic, clearBlocker, advanceGoal;
    int diagnosticRequests;
    int recoveryDelayMs;
    bool operationRequired;
    // The reply was a premature final answer: the continuation replaces it
    // instead of leaving two answers in the transcript.
    bool supersedeReply;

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

/// A provider stopped the reply at its output-token limit. A truncated prose
/// answer is still deliverable; an empty one (for example reasoning that
/// consumed the whole budget) has to be recovered instead of reported as a
/// terminal "no usable answer" failure.
private bool truncatedFinishReason(string reason)
{
    const lower = reason.toLower();
    return lower == "length" || lower == "max_tokens" ||
        lower == "max_output_tokens" || lower == "max_output_length";
}

/// Remove the trailing assistant answer the outcome ledger rejected as
/// premature. The continuation's reply then becomes the single response for
/// the turn; keeping both was the old double-response bug.
int dropSupersededReply(ref ChatSession session)
{
    int removed;
    while (session.messages.length)
    {
        auto message = &session.messages[$ - 1];
        if (message.role != "assistant" || message.internal ||
            message.toolCalls.length || !message.content.strip.length ||
            message.id != session.activeLeafId) break;
        const parent = message.parentId;
        session.messages.length = session.messages.length - 1;
        session.activeLeafId = parent;
        ++removed;
    }
    return removed;
}

/// A delivered answer is already settled by the natural loop. Kept for callers
/// that resume a saved conversation; it no longer invents a new decision.
bool settleDeliveredTurn(ref ChatSession session, bool toolsEnabled)
{
    return false;
}

/// A completion that leaves real work open needs an operation, not another
/// paraphrase. Initial requests and ordinary tool-result reasoning stay normal.
bool operationRecoveryNeeded(const ref ChatSession session, bool toolsEnabled)
{
    if (!toolsEnabled) return false;
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.internal) continue;
        if (message.role != "assistant" || message.toolCalls.length ||
            (!message.content.strip.length && !message.failed && !message.finishReason.length)) return false;
        TurnPolicy policy;
        policy.toolsEnabled = true;
        return decideTurn(session, policy).operationRequired;
    }
    return false;
}

/// True when a tool-less reply ends by announcing or promising the next action
/// instead of reporting a result: "Clicking the button now." or "I'll run the
/// tests next." Such prose is a progress update; settling it ended the turn on
/// the narration and the announced tool call never ran.
bool announcesPendingAction(string content)
{
    import std.regex : matchFirst;
    import std.string : splitLines, indexOf;
    const text = content.strip;
    if (!text.length || text.length > 600) return false;
    // Code, tables and data dumps are deliverables, not progress narration.
    if (text.indexOf("```") >= 0 || text.indexOf("|") >= 0) return false;
    string last;
    foreach_reverse (line; text.splitLines())
        if (line.strip.length) { last = line.strip; break; }
    if (!last.length) return false;
    // Only the final sentence leaves the next action pending; earlier ones are
    // context or delivered results.
    size_t start;
    foreach (i, ch; last)
        if ((ch == '.' || ch == '!' || ch == '?') && i + 1 < last.length &&
            (last[i + 1] == ' ' || last[i + 1] == '\t'))
            start = i + 1;
    if (start && start < last.length) last = last[start .. $].strip;
    const lower = last.toLower;
    // A closing courtesy or offer is a finished answer, not pending work.
    foreach (phrase; ["let me know", "if you need", "if you'd like", "if you want",
            "anything else", "happy to help", "glad to help", "feel free to",
            "i'll wait", "i will wait", "i'll leave", "i will leave"])
        if (lower.indexOf(phrase) >= 0) return false;
    // Present-progressive narration of the action under way.
    if (matchFirst(lower, `^(?:now\s+)?[a-z]+ing\b[^.!?]*\bnow[.!]?$`)) return true;
    // First-person commitment to the imminent action.
    enum lead = `(?:(?:ok(?:ay)?|alright|sure|great|got it|understood|first|next|now|then)[,:]?\s+)?`;
    if (matchFirst(lower, `^` ~ lead ~
        `(?:i'll|i will|i'm going to|i am going to|i'm about to|i am about to|let me)\b`))
    {
        if (matchFirst(lower, `^` ~ lead ~ `(?:i'll|i will) be\b`)) return false;
        if (matchFirst(lower, `^` ~ lead ~
            `let me (?:explain|describe|summarize|summarise|show|clarify)\b`)) return false;
        return true;
    }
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
    bool emptyReply;
    string replyFinishReason;
    string replyText;
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.internal) continue;
        // A reply before the newest real request answered an earlier turn. It
        // is not this request's answer: treating it as one let a fresh request
        // settle on stale prose instead of starting its work.
        if (message.role == "user") break;
        if (message.role != "assistant") continue;
        sawReply = true;
        hasCalls = message.toolCalls.length > 0;
        replyText = message.content;
        replyFinishReason = policy.finishReason.length
            ? policy.finishReason : message.finishReason;
        usable = !message.failed && !hasCalls &&
            message.content.strip.length > 0;
        emptyReply = !message.failed && !hasCalls &&
            message.content.strip.length == 0 &&
            !replyFinishReason.startsWith("cancelled");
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

    import auroraopencode.goalmode : goalActive, goalAnswerDelivered, goalIsAnswerTurn,
        goalNeedsHumanInput, goalOutstandingWork, goalContinuationInstruction,
        goalContinuationHeader, goalInputContinuesInstruction, goalStallInstruction,
        maxGoalContinuationRecoveryTurns;
    import auroraopencode.requestintent : workRestrictionRequest;
    string humanRequest;
    foreach (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.role == "user" && !message.internal) humanRequest = message.content;
    }
    // An active goal owns the turn until its outcome is delivered. A summary
    // reply is not the goal's answer, and a required user fact holds it open.
    const ownsGoal = goalActive(session) && policy.toolsEnabled &&
        (!goalIsAnswerTurn(session) || goalOutstandingWork(session)) &&
        !workRestrictionRequest(humanRequest);

    // A validated request for a missing user-owned fact is a user boundary: an
    // answer-only reply keeps that wait instead of starting another work round.
    // An action goal does not park on the question; it continues independent
    // work and keeps the recorded request in context.
    if (usable && taskAwaitingInput(session) && !ownsGoal)
    {
        result.action = TurnAction.waitInput;
        result.turnStatus = "completed";
        result.taskStatus = "waiting_input";
        result.status = "Waiting for the required information.";
        return result;
    }

    if (sawReply && !usable)
    {
        // An empty tool-less reply has no result to keep. Spend one recovery
        // round on a concrete answer instead of settling a silent turn.
        import auroraopencode.outputrecovery : outputRecoveryCount;
        if (emptyReply && !taskAwaitingInput(session) && outputRecoveryCount(session) < 2)
        {
            import auroraopencode.agentloop : recoverAgent;
            const recovery = recoverAgent(session, "empty_answer");
            result.action = TurnAction.request;
            result.turnStatus = "running";
            result.taskStatus = "active";
            result.guidance = recovery.guidance;
            if (truncatedFinishReason(replyFinishReason))
                result.guidance ~= "The previous response hit the output limit before producing visible text or a tool call. Keep reasoning brief and produce the next concrete answer or tool call now.\n";
            result.status = "Recovering an empty response…";
            result.recoveryDelayMs = recovery.delayMs;
            return result;
        }
        // A recorded input wait is not an unusable answer: the goal owns the
        // next turn, so fall through to the turn decision instead of failing.
        if (!taskAwaitingInput(session))
        {
            result.action = TurnAction.failed;
            result.turnStatus = "failed";
            result.taskStatus = "active";
            result.status = "The model returned no usable answer.";
            return result;
        }
    }

    // A tool-less reply that only announces the next action is a progress
    // update, not an answer. Settling it stopped the turn on the narration
    // before the tool call it introduced could run. Continue at the same
    // boundary with a bounded directive to pair the update with the call.
    if (usable && policy.toolsEnabled && session.goal.length == 0 &&
        !taskAwaitingInput(session) && announcesPendingAction(replyText))
    {
        import auroraopencode.outputrecovery : outputRecoveryCount;
        if (outputRecoveryCount(session) < 2)
        {
            import auroraopencode.agentloop : recoverAgent;
            const recovery = recoverAgent(session, "announced_action_without_call");
            result.action = TurnAction.request;
            result.turnStatus = "running";
            result.taskStatus = "active";
            result.guidance = recovery.guidance ~
                "The previous reply announced or promised an action but called no tool. " ~
                "Perform that action now by calling the required tool in this reply, " ~
                "or deliver the final answer if no further action is needed. " ~
                "Never end a turn with only a narration of what you are about to do.\n";
            result.status = "Continuing the announced action…";
            result.recoveryDelayMs = recovery.delayMs;
            return result;
        }
    }

    if (usable || !sawReply || taskAwaitingInput(session))
    {
        if (goalActive(session) && goalNeedsHumanInput(session) && !ownsGoal)
        {
            result.action = TurnAction.waitInput;
            result.turnStatus = "completed";
            result.taskStatus = "waiting_input";
            result.status = "Independent work complete · awaiting required information.";
            return result;
        }
        if (goalActive(session) && goalIsAnswerTurn(session) && goalAnswerDelivered(session) &&
            !goalOutstandingWork(session))
        {
            result.action = TurnAction.settle;
            result.turnStatus = "completed";
            result.taskStatus = "completed";
            result.settleGoal = "completed";
            return result;
        }
        // An active work goal continues at the safe boundary while evidence
        // still names open work. Settling here left the goal bar saying
        // "active" while nothing ran. Codex and Claude Code both bound a
        // no-progress streak and return control with the goal still set;
        // neither pauses nor completes it on the app's behalf.
        if (ownsGoal)
        {
            import auroraopencode.outputrecovery : goalContinuationAttempts;
            const state = executionState(session, policy.strictPlan);
            bool openWork = state.remaining.length > 0 || state.pendingChecks.length > 0 ||
                state.verificationRequired || state.actionMissing;
            if (!openWork)
                foreach (step; session.taskSteps)
                    if (step.status != "completed") { openWork = true; break; }
            if (!openWork)
                foreach (plan; session.nestedPlans)
                {
                    foreach (step; plan.steps)
                        if (step.status != "completed") { openWork = true; break; }
                    if (openWork) break;
                }
            // A goal refuses completion with deferred work, so the same work
            // must keep the continuation alive instead of parking the goal.
            if (!openWork)
                foreach (item; session.contract.workItems)
                    if (item.step.status != "completed") { openWork = true; break; }
            // A goal whose task has not yet been anchored, or whose start or
            // resume interval has recorded no substantive work, is still open.
            // Settling here left an active goal idle after one prose reply.
            if (!openWork && session.goal.length && session.contract.goal == session.goal)
            {
                import auroraopencode.goalmode : goalRequestWithoutNewEvidence;
                if (!session.contract.id.length || goalRequestWithoutNewEvidence(session))
                    openWork = true;
            }
            if (openWork && !session.contract.dependency.length && state.attempts < 2)
            {
                const attempts = goalContinuationAttempts(session);
                if (attempts < maxGoalContinuationRecoveryTurns)
                {
                    result.action = TurnAction.request;
                    result.turnStatus = "running";
                    result.taskStatus = "active";
                    result.operationRequired = true;
                    result.advanceGoal = true;
                    if (attempts == 0)
                        result.guidance = goalContinuationInstruction(session);
                    else
                    {
                        import auroraopencode.outputguard : outputRecoveryMarker;
                        result.guidance = outputRecoveryMarker ~
                            " cause=goal_without_action\n" ~
                            goalContinuationHeader(session) ~
                            goalStallInstruction(session, attempts);
                    }
                    // A goal does not park on a missing fact: keep the recorded
                    // request in context and continue the independent work.
                    if (goalNeedsHumanInput(session))
                    {
                        result.clearBlocker = true;
                        result.guidance ~= goalInputContinuesInstruction;
                    }
                    result.status = attempts == 0
                        ? "Continuing the goal…" : "Recovering the goal…";
                    return result;
                }
                result.status = "Goal active · no new progress; send a message or press Start to continue.";
            }
            else if (session.contract.dependency.length)
                result.status = "Goal active · blocked on a recorded dependency.";
            else if (state.attempts >= 2)
                // The shared execution-recovery budget already exhausted this
                // route. Hand the goal back instead of restarting the same
                // failed attempt; the goal itself stays active.
                result.status = "Goal active · recovery stalled; send a message or press Start to continue.";
            else if (goalNeedsHumanInput(session))
            {
                result.clearBlocker = true;
                result.guidance = goalContinuationHeader(session) ~ goalInputContinuesInstruction;
                result.status = "Goal active · awaiting the required information.";
            }
            else result.status = "Goal stays active.";
        }
        // The same safe-boundary rule applies to a turn that has not produced
        // its answer yet: settling it would consume a queued follow-up before
        // the model has replied. A paused or completed goal is never restarted
        // here.
        const goalSuspended = session.goal.length && !goalActive(session);
        if (!ownsGoal && !goalSuspended && policy.toolsEnabled && !sawReply)
        {
            const ordinaryState = executionState(session, policy.strictPlan);
            if (executionShouldContinue(session, policy.toolsEnabled, ordinaryState))
            {
                if (ordinaryState.attempts < 2)
                {
                    result.action = TurnAction.request;
                    result.turnStatus = "running";
                    result.taskStatus = "active";
                    result.operationRequired = true;
                    result.guidance = ordinaryState.guidance();
                    result.status = "Continuing the unfinished request…";
                    return result;
                }
                result.status = "Unfinished work remains; send a message or press Continue.";
            }
        }
    }

    // A queued follow-up waits for the current authorized work. Without this,
    // settling an open checklist would immediately promote the queued message
    // and cut off the unfinished plan. With no queued message (or once every
    // step is complete), the normal delivery/settle path below still applies.
    if (!goalActive(session) && policy.toolsEnabled &&
        session.queuedFollowUps.length > 0 &&
        hasIncompleteTaskSteps(session))
    {
        result.action = TurnAction.request;
        result.turnStatus = "running";
        result.taskStatus = "active";
        result.operationRequired = true;
        result.guidance = "Continue the unfinished plan before starting the queued follow-up.";
        result.status = "Continuing unfinished work before the queued follow-up…";
        return result;
    }

    // A delivered reply settles here. An open checklist stays recorded as
    // unfinished active work (Continue), but it never restarts the turn on its
    // own after the model has written its final answer.
    result.action = TurnAction.settle;
    result.turnStatus = "completed";
    // An open plan means the task is not finished, even when the reply stops
    // here; the transcript keeps the Continue action instead of claiming done.
    const analysisTurn = session.contract.currentIntent == "analysis" &&
        session.contract.intent == "analysis";
    import auroraopencode.goalmode : goalActive;
    const state = executionState(session);
    const unresolvedChecks = state.pendingChecks.length > 0;
    // A reply does not close work whose requested action never ran. Leaving the
    // task "completed" hid Continue and reported a read-only inspection as a
    // delivered implementation.
    result.taskStatus = hasIncompleteTaskSteps(session) || goalActive(session) ? "active" :
        analysisTurn ? "completed" :
        (unresolvedChecks || state.actionMissing || session.verificationStatus == "required" ||
            session.verificationStatus == "failed")
            ? "verifying" : "completed";
    result.operationRequired = state.remaining.length > 0 || state.pendingChecks.length > 0 ||
        state.verificationRequired || state.actionMissing;
    if (!result.operationRequired)
    {
        import auroraopencode.taskstate : taskCompletionNeeded, taskCompletionValid;
        result.operationRequired = taskCompletionNeeded(session) &&
            !taskCompletionValid(session);
    }
    result.clearBlocker = session.taskStatus == "waiting_input";
    return result;
}
