module auroraopencode.requestpolicy;

import auroraopencode.core : ChatSession, ChatRequestMessage, OpenCodeToolDef;
import auroraopencode.contextcheckpoint : requestMessageBytes;
import auroraopencode.contextpolicy : checkpointOnActivePath, compactRequestMessages,
    compactionBudgetBytes, compactionSummaryCapacity, prepareCompactedRequest,
    sessionInstructionsBlock;
import auroraopencode.desktoproute : desktopRoute;
import auroraopencode.planmode : planModeEnabledBySetting, planModePromptBlock;

import auroraopencode.projectioncache : RequestProjectionCache, ProjectionRevision, projectContext;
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
/// appended. The model decides what to do and when to stop.
PreparedRequest prepareAgentRequest(ref ChatSession session, const ref RequestPolicy policy,
    RequestProjectionCache projection = null)
{
    PreparedRequest result;
    import auroraopencode.verificationstate : reconcileTaskVerification;
    reconcileTaskVerification(session);

    string systemText = policy.baseSystemPrompt;
    if (session.planMode && planModeEnabledBySetting)
        systemText ~= planModePromptBlock();

    systemText ~= sessionInstructionsBlock(session) ~ policy.verbosity;
    if (systemText.length)
    {
        ChatRequestMessage system;
        system.role = "system";
        system.content = systemText;
        result.messages ~= system;
    }

    if (policy.toolsEnabled)
    {
        const desktop = desktopRoute(session);
        foreach (tool; policy.availableTools)
        {
            if (tool.name == "screen" && !desktop.observe) continue;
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

    const fixedBytes = requestMessageBytes(result.messages) +
        requestToolDefinitionBytesFallback(result.tools) + 64;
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

    result.messages ~= history;
    result.checkpointCreated = created;
    result.fallbackCompacted = fallback;
    result.contextCompacted = policy.compactionEnabled &&
        (checkpointOnActivePath(session) || fallback);
    result.oldAnchor = checkpointOnActivePath(session) ? session.compactedThroughMessageId : "";
    result.oldSummary = result.oldAnchor.length ? session.compactionSummary : "";
    result.summaryByteBudget = compactionSummaryCapacity(policy.contextLimit, fixedBytes);
    result.operationDispatch = false;
    return result;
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
