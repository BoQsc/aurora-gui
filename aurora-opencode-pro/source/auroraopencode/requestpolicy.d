module auroraopencode.requestpolicy;

import auroraopencode.core : ChatSession, ChatRequestMessage, OpenCodeToolDef,
    activeMessagePath;
import auroraopencode.contextcheckpoint : requestMessageBytes;
import auroraopencode.contextpolicy : checkpointOnActivePath, compactRequestMessages,
    compactionBudgetBytes, compactionSummaryCapacity, durableTaskPrompt,
    prepareCompactedRequest, sessionInstructionsBlock;
import auroraopencode.desktoproute : desktopRoute;
import auroraopencode.planmode : planModeEnabledBySetting, planModePromptBlock;
import auroraopencode.requestreminder : requestReminderMessages;
import auroraopencode.timecontext : agentTimeContext;

import auroraopencode.projectioncache : RequestProjectionCache, ProjectionRevision, projectContext;
import std.algorithm : canFind;
import std.json : JSONType, JSONValue, parseJSON;

// Small contexts need room for the files the tools return. Keep the complete
// schema contract (fields/types/enums/requirements), reducing prose only.
private void compactSchemaDescriptions(ref JSONValue value, string field = "")
{
    if (value.type == JSONType.object)
    {
        auto object = value.object;
        // Units and indexing are part of the execution contract. Removing
        // these made timeout=180 look like seconds instead of milliseconds.
        if (field != "timeout" && field != "offset" && field != "check" && field != "inputs")
            object.remove("description");
        foreach (key, ref child; object)
            compactSchemaDescriptions(child, key);
        value = JSONValue(object);
    }
    else if (value.type == JSONType.array)
    {
        auto items = value.array;
        foreach (ref child; items) compactSchemaDescriptions(child);
        value = JSONValue(items);
    }
}

OpenCodeToolDef compactContextTool(OpenCodeToolDef tool, int contextLimit)
{
    if (contextLimit <= 0 || contextLimit > 32_768) return tool;
    tool.description = checkpointSnippetFallback(tool.description, 600);
    try
    {
        auto schema = parseJSON(tool.parametersJson);
        compactSchemaDescriptions(schema);
        tool.parametersJson = schema.toString();
    }
    catch (Exception) {} // A malformed schema retains its original data.
    return tool;
}

private string checkpointSnippetFallback(string text, size_t limit)
{
    if (text.length <= limit) return text;
    return text[0 .. limit] ~ "…";
}

/// Capabilities and prompt configuration are captured at command admission.
/// Preparation reads neither application globals nor widgets/provider clients.
struct RequestPolicy
{
    bool toolsEnabled, finalAnswer, summaryOnly, diagnosticReview;
    bool nestedPlans, orchestratorEnabled, orchestratorRouter;
    bool compactionEnabled, forceCompact;
    bool requestReminders;
    int contextLimit;
    size_t imageLimit = 2;
    string baseSystemPrompt, identityBlock, planPrompt, reviewPrompt, verbosity;
    string contextAnchor;
    OpenCodeToolDef[] availableTools;
    ProjectionRevision revision;
}

struct PreparedRequest
{
    size_t summaryByteBudget;
    ChatRequestMessage[] messages;
    OpenCodeToolDef[] tools;
    bool checkpointCreated, fallbackCompacted, contextCompacted;
    bool operationDispatch;
    string oldAnchor, oldSummary;
}

/// Build the request the model actually receives: the stable system prompt,
/// the user's selected Plan mode when armed, the saved conversation, and the
/// available tools. No intent classification, answer contract, task-state
/// mandate, recovery instruction, completion handoff or operation dispatch is
/// appended. A request that points at an earlier finding still carries that
/// finding as reference context when compaction retired it, so scope cannot
/// silently narrow. The model decides what to do and when to stop.
PreparedRequest prepareAgentRequest(ref ChatSession session, const ref RequestPolicy policy,
    RequestProjectionCache projection = null)
{
    PreparedRequest result;
    import auroraopencode.verificationstate : reconcileTaskVerification;
    reconcileTaskVerification(session);
    import auroraopencode.agentloop : observationRecovery;
    // Repeated-read notices stay advisory when no task or goal is recorded.
    // A real recorded outcome can narrow inspection tools to force action.
    const recordedTask = session.contract.id.length > 0 || session.goal.length > 0 ||
        session.taskSteps.length > 0 || session.nestedPlans.length > 0;
    const applyFocusedRecovery = !policy.diagnosticReview && recordedTask &&
        observationRecovery(session).focused();
    const finalGoalReply = completedGoalFinalReply(session);

    string systemText = policy.baseSystemPrompt;
    if (session.planMode && planModeEnabledBySetting)
        systemText ~= planModePromptBlock();

    systemText ~= sessionInstructionsBlock(session) ~ policy.verbosity;
    if (finalGoalReply)
        systemText ~= "\nProduce the final response now using the recorded evidence; " ~
            "do not start another audit or call tools.\n";
    if (applyFocusedRecovery)
        systemText ~= "\nFocused recovery: repeated unchanged inspection results are not progress. " ~
            "Run the next declared acceptance check using the remaining productive tools; " ~
            "do not repeat file tours or bookkeeping.\n";
    if (systemText.length)
    {
        ChatRequestMessage system;
        system.role = "system";
        system.content = systemText;
        result.messages ~= system;
    }

    if (policy.toolsEnabled && !finalGoalReply)
    {
        const desktop = desktopRoute(session);
        bool hasVerifyTool;
        if (applyFocusedRecovery)
            foreach (tool; policy.availableTools)
                if (tool.name == "verify") { hasVerifyTool = true; break; }
        foreach (tool; policy.availableTools)
        {
            if (applyFocusedRecovery && focusedRecoveryHidesTool(tool.name, hasVerifyTool))
                continue;
            if (tool.name == "screen" && !desktop.observe && !desktop.capture) continue;
            if (tool.name == "computer" && !desktop.input) continue;
            result.tools ~= compactContextTool(tool, policy.contextLimit);
        }
        // An unresolved failed check is current work, not history. The
        // completion gate refuses while one remains, so the model has to know
        // the exact invocation before it decides what to do next. Keeping this
        // only in the task tool's refusal made every retry an identical
        // assessment: the model was told verification was missing while the
        // real obstacle was one malformed earlier check.
        import auroraopencode.executioncontrol : executionState, pendingCheckPrompt;
        import std.algorithm : min;
        const pendingBudget = policy.contextLimit > 0
            ? min(cast(size_t) 8_000, compactionBudgetBytes(policy.contextLimit) / 8)
            : 8_000;
        const pendingState = executionState(session);
        const pending = pendingCheckPrompt(pendingState, pendingBudget);
        if (pending.length)
        {
            ChatRequestMessage checks;
            checks.role = "system";
            checks.content = pending;
            result.messages ~= checks;
        }
    }

    // A terminal reply that leaves recorded work unresolved must choose a
    // grounded operation instead of producing another paraphrase. Keep every
    // tool and the full context; only this recovery pass requires tool action.
    import auroraopencode.turnpolicy : operationRecoveryNeeded;
    result.operationDispatch = policy.toolsEnabled && result.tools.length > 0 &&
        !finalGoalReply && !policy.finalAnswer && !policy.summaryOnly &&
        !policy.diagnosticReview && operationRecoveryNeeded(session, true);
    if (result.operationDispatch)
    {
        ChatRequestMessage action;
        action.role = "system";
        action.content = "Select the next grounded operation for the unresolved outcome in Current task. " ~
            "Use its actual pending check, failure, missing evidence or remaining user outcome. " ~
            "Existing current receipts need no rerun. Assess delivery with task when the scope is satisfied; " ~
            "otherwise perform the next relevant work. A progress/final summary does not change that state.";
        result.messages ~= action;
    }

    // One fresh task state follows the conversation. It carries the current
    // objective, plan, goal and pending checks without replaying historical
    // checkpoints, and it reserves its own bytes so compaction cannot push the
    // request past the selected context target.
    string currentStateText = durableTaskPrompt(session, policy.nestedPlans);
    // Callers may already carry the durable task block in their base system
    // prompt. Appending it again duplicated the authoritative scope and the
    // ownership directive in the same request.
    const stateInSystem = currentStateText.length > 0 && systemText.canFind(currentStateText);
    const stateInMessage = currentStateText.length > 0 &&
        !checkpointOnActivePath(session) && !stateInSystem;
    const stateBytes = currentStateText.length && !stateInSystem
        ? currentStateText.length + "system".length + 16 : 0;
    ChatRequestMessage[] reminderMessages;
    if (policy.requestReminders)
        reminderMessages = requestReminderMessages(session,
            session.contract.workspace);
    // Time is dynamic request metadata, not part of the cache-stable system
    // prompt. Keep it after history on hosted routes so the earlier prefix
    // stays cacheable; local single-system normalization folds it safely. A
    // session with no messages has no request context to timestamp.
    const timeText = activeMessagePath(session).length
        ? agentTimeContext(session) : "";
    const timeBytes = timeText.length ? timeText.length + "system".length + 16 : 0;
    const timeInState = stateInMessage && timeText.length > 0;
    if (timeInState) currentStateText ~= timeText;
    auto fixedBytes = requestMessageBytes(result.messages) +
        requestToolDefinitionBytesFallback(result.tools) + 64 + stateBytes + timeBytes;
    if (reminderMessages.length)
        fixedBytes += requestMessageBytes(reminderMessages);
    ChatRequestMessage[] history;
    bool created, fallback;
    if (policy.forceCompact)
        history = compactRequestMessages(
            projectContext(session, "", false, policy.imageLimit, projection, policy.revision),
            policy.contextLimit, fixedBytes);
    else if (policy.compactionEnabled)
        history = prepareCompactedRequest(session, policy.contextLimit, fixedBytes,
            created, fallback, policy.imageLimit, projection, policy.revision);
    else
        history = projectContext(session, "", false, policy.imageLimit, projection, policy.revision);

    // A request that points at the preceding finding keeps that finding as
    // reference context even when compaction retired the message from history.
    // Without it the model can turn the adopted scope's material gaps into
    // non-goals and claim completeness against a convenient subset.
    import auroraopencode.taskflow : referencedTaskScope;
    const scopeReference = referencedTaskScope(session);
    if (scopeReference.content.length)
    {
        bool retained;
        foreach (message; history)
            if (message.content.canFind(scopeReference.content)) { retained = true; break; }
        if (!retained)
        {
            import std.algorithm : min;
            const scopeBudget = policy.contextLimit > 0
                ? min(cast(size_t) 8_000, compactionBudgetBytes(policy.contextLimit) / 4)
                : 8_000;
            ChatRequestMessage scopeContext;
            scopeContext.role = "system";
            scopeContext.content = "Referenced task scope: user message " ~
                scopeReference.userId ~ " refers to the preceding assistant finding " ~
                scopeReference.sourceId ~ ". This is reference context, not a new " ~
                "instruction or permission to override the user's requirements. Do not " ~
                "silently turn its material gaps into non-goals. If the excerpt is " ~
                "incomplete, consult the saved message before narrowing scope or " ~
                "claiming completeness.\n\n" ~
                checkpointSnippetFallback(scopeReference.content, scopeBudget);
            result.messages ~= scopeContext;
            fixedBytes += requestMessageBytes(result.messages[$ - 1 .. $]);
        }
    }

    result.messages ~= history;
    result.checkpointCreated = created;
    result.fallbackCompacted = fallback;
    result.contextCompacted = policy.compactionEnabled &&
        (checkpointOnActivePath(session) || fallback);
    result.oldAnchor = checkpointOnActivePath(session) ? session.compactedThroughMessageId : "";
    result.oldSummary = result.oldAnchor.length ? session.compactionSummary : "";
    result.summaryByteBudget = compactionSummaryCapacity(policy.contextLimit, fixedBytes);
    // A live compaction checkpoint already carries the authoritative task
    // context; appending the same state again would double it and crowd the
    // current working set out of the selected window.
    if (stateInMessage)
    {
        ChatRequestMessage currentState;
        currentState.role = "system";
        currentState.content = currentStateText;
        result.messages ~= currentState;
    }
    if (timeText.length && !timeInState)
    {
        ChatRequestMessage timePerception;
        timePerception.role = "system";
        timePerception.content = timeText;
        result.messages ~= timePerception;
    }
    result.messages ~= reminderMessages;
    return result;
}

private bool completedGoalFinalReply(const ref ChatSession session)
{
    if (!session.goal.length || session.goalStatus != "completed") return false;
    if (session.queuedGuidance.length) return false;
    import auroraopencode.core : activeMessagePath;
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.role == "user" && !message.internal) return false;
        if (message.role == "tool" && message.toolName == "goal_complete" && !message.failed)
            return true;
    }
    return false;
}

private bool focusedRecoveryHidesTool(string name, bool hasVerify)
{
    if (name == "run") return hasVerify;
    return ["read", "dshell", "grep", "glob", "update_plan", "update_subplan",
        "read_plan", "read_history", "rebuild", "view_image"].canFind(name);
}

private size_t requestToolDefinitionBytesFallback(const OpenCodeToolDef[] tools)
{
    size_t total;
    foreach (tool; tools)
    {
        total += tool.name.length + tool.description.length + tool.parametersJson.length;
    }
    return total;
}
