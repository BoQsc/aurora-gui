module auroraopencode.turnpolicy;

import auroraopencode.core : ChatSession, activeMessagePath;
import auroraopencode.executioncontrol : executionState, executionShouldContinue;
import auroraopencode.taskflow : taskInvestigation;
import auroraopencode.worktracking : requiredWorkRemaining;
import auroraopencode.goalmode : goalActive, goalNeedsHumanInput, goalContinuationInstruction,
    goalInputContinuesInstruction, goalIsAnswerTurn, goalAnswerDelivered, goalOutstandingWork,
    goalContinuationHeader, goalExecutionEscalation, goalStallInstruction;
import auroraopencode.completionhandoff : completionHandoffNeeded, completionHandoffPending,
    recordedCompletionHandoff;
import auroraopencode.orchestrator : experimentalOrchestratorIsRouter, experimentalOrchestratorAgentName;
import auroraopencode.contextpolicy : latestActualUserRequest;
import auroraopencode.requestintent : RequestIntent, actionApprovalRequest, requestIntent, workRestrictionRequest;
import auroraopencode.planmode : planModeProposalPending;
import auroraopencode.outputrecovery : goalAuditStalled, goalAuditRecoveryCount;
import auroraopencode.agentloop : recoverAgent;
import auroraopencode.verificationstate : reconcileTaskVerification;
import std.string : indexOf, strip;

enum TurnAction { settle, failed, interrupted, applySteering, request, waitInput, waitChildren, reportChild }

struct TurnPolicy
{
    bool cancelled, toolsEnabled, orchestratorEnabled, pendingChildren, diagnosticAvailable;
    bool strictPlan;
    int speakerToolRoundsBase = -1;
    int toolRounds;
    string finishReason;
}

/// One settlement decision for desktop and actors. Failed attempts change the
/// next operation, never ownership of unfinished work.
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

private string statusExcerpt(string text)
{
    const end = text.indexOf('\n');
    const line = end < 0 ? text : text[0 .. end];
    return line.length > 200 ? line[0 .. 200] ~ "…" : line;
}

bool hasIncompleteTaskSteps(const ref ChatSession session)
{
    foreach (step; session.taskSteps) if (step.status != "completed") return true;
    foreach (plan; session.nestedPlans)
        foreach (step; plan.steps) if (step.status != "completed") return true;
    return requiredWorkRemaining(session);
}

/// A restart or empty resume command must not ask the provider to paraphrase
/// an already delivered answer. The ordinary outcome decision remains final.
bool settleDeliveredTurn(ref ChatSession session, bool toolsEnabled)
{
    if (goalActive(session) || session.queuedGuidance.length || session.queuedFollowUps.length) return false;
    reconcileTaskVerification(session);
    TurnPolicy policy; policy.toolsEnabled = toolsEnabled;
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.internal) continue;
        if (message.role != "assistant" || message.failed || message.toolCalls.length ||
            !message.content.strip.length || message.finishReason == "length" ||
            message.finishReason == "max_tokens" || message.finishReason == "cancelled") return false;
        policy.finishReason = message.finishReason;
        break;
    }
    const decision = decideTurn(session, policy);
    if (decision.action != TurnAction.settle || decision.turnStatus != "completed" || decision.taskStatus != "completed") return false;
    session.turnStatus = decision.turnStatus; session.taskStatus = decision.taskStatus;
    if (decision.clearBlocker) session.contract.blocker = "";
    return true;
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
        TurnPolicy policy; policy.toolsEnabled = true;
        return decideTurn(session, policy).operationRequired;
    }
    return false;
}

TurnDecision decideTurn(const ref ChatSession session, const TurnPolicy policy)
{
    // Only scalar projection fields change; transcript/contract containers are
    // shared read-only. Owners also reconcile their durable model at admission.
    auto current=cast(ChatSession)session;
    reconcileTaskVerification(current);
    return decideCurrentTurn(current,policy);
}

private TurnDecision decideCurrentTurn(const ref ChatSession session, const TurnPolicy policy)
{
    TurnDecision result;
    result.turnStatus = session.turnStatus;
    result.taskStatus = session.taskStatus;
    void request(string guidance, string status, int delayMs = 0)
    {
        result.action = TurnAction.request;
        result.turnStatus = "running";
        result.taskStatus = "active";
        result.guidance = guidance;
        result.status = status;
        result.recoveryDelayMs = delayMs;
    }
    if (policy.cancelled)
    {
        result.action = TurnAction.interrupted;
        result.turnStatus = "interrupted";
        if (!result.taskStatus.length) result.taskStatus = "active";
        return result;
    }
    if (session.queuedGuidance.length)
    {
        request("", "Applying queued guidance…");
        result.action = TurnAction.applySteering;
        return result;
    }
    // These boundaries belong to the user, not to an internal attempt counter.
    if (planModeProposalPending(session))
    {
        result.action = TurnAction.waitInput;
        result.turnStatus = "completed";
        result.taskStatus = "waiting_input";
        result.status = "Plan proposed · approve or adjust it to continue.";
        return result;
    }
    const humanRequest = latestActualUserRequest(session);
    import auroraopencode.taskstate : taskConstraintPending, taskCompletionNeeded, taskCompletionValid, taskExternalDependency, taskMeaningNeeded;
    if (taskConstraintPending(session) && !workRestrictionRequest(humanRequest))
    {
        result.action = TurnAction.waitInput;
        result.turnStatus = "completed"; result.taskStatus = "waiting_dependency";
        result.status = session.contract.blocker;
        return result;
    }
    const dependency = taskExternalDependency(session);
    if (dependency.length && !workRestrictionRequest(humanRequest))
    {
        // A recorded dependency is a settled boundary. Re-asking the provider
        // cannot clear it and only replays the same summary; keep the blocker
        // visible and let a real user or tool action resume the work.
        result.action = TurnAction.waitInput;
        result.turnStatus = "completed";
        result.taskStatus = "waiting_dependency";
        result.status = session.contract.blocker.length ? session.contract.blocker :
            "Recorded dependency unresolved · resolve it, then continue.";
        return result;
    }
    const ownsGoal = goalActive(session) && policy.toolsEnabled &&
        !goalIsAnswerTurn(session) && !workRestrictionRequest(humanRequest);
    // Only a goal that cannot act waits for the answer. An active goal that
    // still owns work keeps going: the recorded request stays in context and
    // the next turn acts on the best evidence instead of parking the chat.
    if (goalNeedsHumanInput(session) && !ownsGoal)
    {
        result.action = TurnAction.waitInput;
        result.turnStatus = "completed";
        result.taskStatus = "waiting_input";
        result.status = "Independent work complete · awaiting required information.";
        return result;
    }
    // An answer-shaped goal is finished by its delivered reply. Forcing another
    // work turn here made the model repeat the same answer instead of settling.
    if (goalActive(session) && goalIsAnswerTurn(session) && goalAnswerDelivered(session) &&
        !goalOutstandingWork(session) && !session.queuedFollowUps.length)
    {
        result.action = TurnAction.settle;
        result.turnStatus = "completed";
        result.taskStatus = "completed";
        result.settleGoal = "completed";
        return result;
    }
    const execution = executionState(session, policy.strictPlan);
    const unfinished = executionShouldContinue(session, policy.toolsEnabled, execution);
    if (policy.orchestratorEnabled && session.agents.length &&
        !(session.parentSessionId.length && unfinished))
    {
        if (session.parentSessionId.length)
        { result.action = TurnAction.reportChild; return result; }
        if (policy.pendingChildren)
        { result.action = TurnAction.waitChildren; return result; }
        const speaker = session.activeAgentId;
        const router = experimentalOrchestratorIsRouter(session, speaker);
        string next = session.nextSpeakerId;
        if (!next.length && !router) next = "orchestrator";
        const didWork = policy.speakerToolRoundsBase >= 0 && policy.toolRounds > policy.speakerToolRoundsBase;
        if (next == "orchestrator" && !router && !didWork) next = "";
        result.advanceHop = true;
        if (next.length)
        {
            request(next == "orchestrator" && speaker.length && speaker != "orchestrator"
                ? "Multi-agent update: participant " ~ experimentalOrchestratorAgentName(session, speaker) ~
                    " finished. Assess its actual results against the requested outcome and continue unfinished work."
                : "", "Continuing with " ~ next ~ "…");
            result.nextSpeaker = next; result.clearNextSpeaker = true;
            return result;
        }
        result.clearNextSpeaker = router;
    }
    result.clearDiagnostic = true;
    if (policy.toolsEnabled && taskMeaningNeeded(session))
    {
        const recovery=recoverAgent(session,"scope_interpretation");
        request(recovery.guidance ~ "Interpret the current request in its surrounding discussion. Its lexical hint is unresolved. " ~
            "Use task action=scope with the current request_id and the actual purpose; reference the adopted discussion " ~
            "when this continues project work. A request to apply an explained concept is not satisfied by explaining it again.",
            "Resolving the request in context…",recovery.delayMs);
        result.operationRequired=true;
        return result;
    }
    if (unfinished)
    {
        const intent = requestIntent(humanRequest);
        const authorized = intent == RequestIntent.implementation || intent == RequestIntent.continuation ||
            intent == RequestIntent.diagnosis || intent == RequestIntent.changeRequest || actionApprovalRequest(humanRequest);
        if (session.goal.length && session.goalStatus != "active" &&
            !session.queuedFollowUps.length && !authorized && !execution.numericalGroundingMissing)
        {
            result.turnStatus = "completed";
            result.status = "Answer complete · goal remains paused.";
            return result;
        }
        string guidance = execution.guidance();
        // A goal changes strategy after repeated no-progress turns instead of
        // repeating the same recovery question. This is a directive change, not
        // another provider round with identical instructions.
        if (ownsGoal && execution.attempts >= 2)
            guidance ~= goalExecutionEscalation(session, execution.attempts);
        else if (ownsGoal && goalAuditStalled(session))
            guidance ~= goalStallInstruction(session, goalAuditRecoveryCount(session));
        request(guidance,
            execution.attempts ? "Recovering the unresolved outcome…" : "Completing the requested outcome…",
            recoverAgent(session,"unfinished_outcome",execution.attempts).delayMs);
        result.operationRequired=true;
        result.advanceGoal = ownsGoal;
        if (execution.attempts == 1 && policy.diagnosticAvailable) result.diagnosticRequests = 1;
        return result;
    }
    // A paused or completed goal does not own an answer-only question. Its
    // leftover checklist and verification must not restart work the user has
    // not resumed; only an explicit action request does that.
    if (session.goal.length && session.goalStatus != "active" &&
        !session.queuedFollowUps.length && !session.queuedGuidance.length)
    {
        const actionRequest = requestIntent(humanRequest) == RequestIntent.implementation ||
            requestIntent(humanRequest) == RequestIntent.continuation ||
            requestIntent(humanRequest) == RequestIntent.diagnosis ||
            actionApprovalRequest(humanRequest);
        if (!actionRequest)
        {
            result.turnStatus = "completed";
            result.taskStatus = execution.verificationRequired ? "verifying" : "active";
            result.status = "Answer complete · the paused goal's remaining work waits for Start.";
            return result;
        }
    }
    if (ownsGoal)
    {
        result.advanceGoal = true;
        result.operationRequired=true;
        if (goalNeedsHumanInput(session))
        {
            result.clearBlocker = true;
            request(goalContinuationHeader(session) ~ goalInputContinuesInstruction, "Continuing independent goal work…");
        }
        else if (goalAuditStalled(session))
        {
            const round = goalAuditRecoveryCount(session);
            const recovery = recoverAgent(session, "goal_without_action", round);
            request(recovery.guidance ~ goalStallInstruction(session, round),
                "Recovering the goal…", recovery.delayMs);
        }
        else request(goalContinuationInstruction(session), "Continuing toward the goal…");
        return result;
    }
    if (policy.toolsEnabled && taskCompletionNeeded(session) && !taskCompletionValid(session))
    {
        import auroraopencode.taskstate : openCompletionAssessment;
        const open = openCompletionAssessment(session);
        if (open.length)
        {
            // Repeated automatic repairs of the same assessment are not
            // progress: another identical provider round returns blank turns
            // while the user sees nothing. Keep the assessment open and show
            // the actual objection; a new user message resumes the work.
            result.turnStatus = "completed";
            result.taskStatus = "active";
            result.status = "Delivery assessment open · " ~ statusExcerpt(open);
            return result;
        }
        const recovery=recoverAgent(session,"delivery_assessment");
        request(recovery.guidance ~ "Delivery has not been assessed against the user's scope. Use task action=complete with the " ~
            "delivered outcomes, current evidence, integration/design review and remaining=[] only when nothing material is unfinished. " ~
            "If a constraint prevents an outcome, record the actual dependency. A passed checker or completed plan does not establish delivery.",
            "Assessing the requested outcome…",recovery.delayMs);
        result.operationRequired=true;
        return result;
    }
    if (!goalActive(session) && completionHandoffPending(session) &&
        completionHandoffNeeded(session, policy.finishReason))
        result.recordedSummary = recordedCompletionHandoff(session);
    else
    {
        bool delivered;
        foreach_reverse (index; activeMessagePath(session))
        {
            const ref message = session.messages[index];
            if (message.internal) continue;
            // Only this terminal reply counts. An earlier progress message
            // cannot conceal a later empty answer after tools have run.
            if (message.role == "assistant")
                delivered = !message.failed && !message.toolCalls.length && message.content.strip.length > 0;
            break;
        }
        if (!delivered)
        {
            const recovery = recoverAgent(session, "empty_answer");
            request(recovery.guidance, "Recovering an empty response…", recovery.delayMs);
            return result;
        }
    }
    result.turnStatus = "completed";
    result.clearBlocker = session.taskStatus == "waiting_input";
    if (session.contract.currentIntent == "analysis" && session.contract.intent == "analysis")
        result.taskStatus = "completed";
    else if (session.verificationStatus == "required" || session.verificationStatus == "failed")
        result.taskStatus = "verifying";
    // An explanation over already-completed work settles without reopening it.
    // Investigating a task that is still active keeps its unfinished state.
    else if ((taskInvestigation(session) && session.taskStatus == "active") ||
        (policy.strictPlan && hasIncompleteTaskSteps(session))) result.taskStatus = "active";
    else result.taskStatus = "completed";
    if (goalActive(session) && !session.queuedFollowUps.length && goalIsAnswerTurn(session) &&
        !goalOutstandingWork(session) && goalAnswerDelivered(session)) result.settleGoal = "completed";
    return result;
}
