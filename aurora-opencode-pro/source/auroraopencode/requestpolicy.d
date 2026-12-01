module auroraopencode.requestpolicy;

import auroraopencode.core : ChatSession, ChatRequestMessage, OpenCodeToolDef, activeMessagePath;
import auroraopencode.agentloop : observationRecovery;
import auroraopencode.contextcheckpoint : requestMessageBytes;
import auroraopencode.contextpolicy;
import auroraopencode.desktoproute : desktopRoute, desktopRoutePrompt;
import auroraopencode.projectioncache : projectContext, RequestProjectionCache, ProjectionRevision;
import auroraopencode.goalmode : goalActive;
import auroraopencode.taskpolicy : diagnosticToolAllowed;
import auroraopencode.completionhandoff : completionHandoffInstruction;
import auroraopencode.turnpolicy : hasIncompleteTaskSteps;
import auroraopencode.taskflow : taskInvestigation, missingVerificationInput;
import auroraopencode.taskcontext : taskExcerpt;
import auroraopencode.requestintent : answerOnlyRequest, directQuestionRequest,
    requestIntent, stateQuestionRequest, RequestIntent;
import auroraopencode.orchestrator : experimentalOrchestratorFilterTools;
import std.json : JSONValue, JSONType, parseJSON;
import std.algorithm : canFind;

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
    tool.description = checkpointSnippet(tool.description, 600);
    try
    {
        auto schema = parseJSON(tool.parametersJson);
        compactSchemaDescriptions(schema);
        tool.parametersJson = schema.toString();
    }
    catch (Exception) {} // A malformed schema retains its original data.
    return tool;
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

PreparedRequest prepareAgentRequest(ref ChatSession session, const ref RequestPolicy policy,
    RequestProjectionCache projection = null)
{
    PreparedRequest result;
    import auroraopencode.taskflow : initializeLegacyTask;
    initializeLegacyTask(session);
    import auroraopencode.verificationstate : reconcileTaskVerification;
    reconcileTaskVerification(session);
    import auroraopencode.goalmode : goalContinuationActive;
    // Admission is shared by the desktop and actors. Persist the goal's work
    // role once its answered side request has crossed the durable boundary.
    if (goalContinuationActive(session))
    { session.contract.currentIntent = "continuation"; session.contract.purpose = "implementation"; }
    import auroraopencode.executioncontrol : executionReadyToAnswer, executionState, pendingCheckPrompt;
    import auroraopencode.contextpolicy : latestActualUserRequest;
    const requestText = latestActualUserRequest(session);
    const ready = executionReadyToAnswer(session);
    bool goalReply;
    if (!policy.diagnosticReview && session.goalStatus == "completed" && ready)
        foreach_reverse (index; activeMessagePath(session))
        {
            const ref message = session.messages[index];
            if (message.role == "user" && !message.internal) break;
            if (message.role == "tool" && message.toolName == "goal_complete" && !message.failed)
            { goalReply = true; break; }
        }
    const focus = !policy.diagnosticReview && !taskInvestigation(session) &&
        session.contract.intent == "implementation" && session.contract.currentIntent != "analysis" &&
        !ready && observationRecovery(session).focused();
    bool trackedChecks;
    foreach (tool; policy.availableTools) if (tool.name == "verify") trackedChecks = true;
    // A completed earlier task does not ground a new explanation or source
    // lookup. Keep its tools unless this is an explicit final handoff or a
    // question wholly about already recorded task state.
    const finalAnswer = policy.finalAnswer || goalReply || (policy.toolsEnabled && !policy.diagnosticReview &&
        !policy.orchestratorEnabled && ready &&
        answerOnlyRequest(requestText) &&
        stateQuestionRequest(requestText));
    import auroraopencode.answercontract : answerContract;
    const responseContract = answerContract(currentResponseRequest(session), policy.verbosity,
        policy.toolsEnabled && !policy.diagnosticReview && !policy.summaryOnly && !finalAnswer);
    if (policy.toolsEnabled)
    {
        ChatRequestMessage system;
        system.role = "system";
        if (finalAnswer || policy.summaryOnly)
            system.content = "Produce the final response now from " ~
                "the evidence already gathered. No tools are available in " ~
                "this request. Give the concise useful result and accurately state " ~
                "any remaining outcome. Do not ask permission to call tools." ~
                (policy.summaryOnly ? "\n" ~ completionHandoffInstruction : "") ~
                policy.reviewPrompt ~ policy.verbosity;
        else
        {
            system.content = policy.baseSystemPrompt;
            system.content ~= policy.planPrompt;
            if (focus)
                system.content ~= "\nObservation state: unchanged source has already been inspected repeatedly. Reuse its retained contents; identify the actual missing fact before requesting another observation.\n";
        }
        system.content ~= policy.identityBlock ~ sessionInstructionsBlock(session);
        result.messages ~= system;
    }
    else
    {
        const prompt = durableTaskPrompt(session, policy.nestedPlans) ~
            policy.reviewPrompt ~ policy.planPrompt ~ sessionInstructionsBlock(session) ~ policy.verbosity;
        if (prompt.length)
        {
            ChatRequestMessage system;
            system.role = "system"; system.content = prompt;
            result.messages ~= system;
        }
    }
    if (policy.diagnosticReview)
    {
        ChatRequestMessage review;
        review.role = "system";
        review.content = "Perform an independent read-only diagnosis. Identify the exact failing outcome, " ~
            "contradictory evidence, rejected hypotheses and a reduced reproducer or concrete next fix. " ~
            "Do not edit files or mark the task complete. Report your findings for the main model to apply. " ~
            "Source and screenshots are evidence; prior claims are not proof.";
        result.messages ~= review;
    }
    const desktop = desktopRoute(session);
    if (policy.toolsEnabled && !finalAnswer && !policy.summaryOnly)
        foreach (tool; policy.availableTools)
        {
            if (policy.diagnosticReview && !diagnosticToolAllowed(tool.name)) continue;
            if (tool.name == "screen" && !desktop.observe) continue;
            if (tool.name == "computer" && !desktop.input) continue;
            if (!goalActive(session) && tool.name == "goal_complete") continue;
            result.tools ~= compactContextTool(tool, policy.contextLimit);
        }
    if (policy.orchestratorEnabled)
        result.tools = experimentalOrchestratorFilterTools(result.tools, policy.orchestratorRouter);
    // A terminal answer cannot advance an unresolved action. Normal requests,
    // tool-result reasoning, side replies and diagnostics retain normal choice.
    // Recovery selects an operation against the native obligation, preserving
    // every available capability and all original verification requirements.
    import auroraopencode.turnpolicy : operationRecoveryNeeded;
    result.operationDispatch=policy.toolsEnabled && result.tools.length>0 &&
        !finalAnswer && !policy.summaryOnly && !policy.diagnosticReview &&
        operationRecoveryNeeded(session,true);
    if(result.operationDispatch)
    {
        ChatRequestMessage action;
        action.role="system";
        action.content="Select the next grounded operation for the unresolved outcome in Current task. "~
            "Use its actual pending check, failure, missing evidence or remaining user outcome. "~
            "Existing current receipts need no rerun. Assess delivery with task when the scope is satisfied; "~
            "otherwise perform the next relevant work. A progress/final summary does not change that state.";
        result.messages~=action;
    }


    // The answer contract is fixed for this user request. Keep it ahead of
    // append-only tool history: the single-system compatibility projection
    // otherwise inserts each new checkpoint before it and rewrites the prefix.
    ChatRequestMessage contract;
    contract.role = "system"; contract.content = responseContract;
    result.messages ~= contract;
    // The answer contract governs this reply, so it leads the auxiliary policy
    // blocks. Emitting desktop routing ahead of it let background guidance
    // displace the human's requested format in the message order.
    ChatRequestMessage desktopPolicy;
    desktopPolicy.role = "system"; desktopPolicy.content = desktopRoutePrompt(desktop);
    result.messages ~= desktopPolicy;
    if (policy.toolsEnabled && !policy.diagnosticReview && !finalAnswer && !policy.summaryOnly)
    {
        import std.algorithm : min;
        const budget = policy.contextLimit > 0 ? min(cast(size_t)8000, compactionBudgetBytes(policy.contextLimit) / 8) : 8000;
        const observed = executionState(session);
        const pending = pendingCheckPrompt(observed, budget);
        if (pending.length)
        { ChatRequestMessage checks; checks.role="system"; checks.content=pending; result.messages~=checks; }
    }
    if (policy.toolsEnabled && !policy.diagnosticReview && !finalAnswer && !policy.summaryOnly)
    {
        import auroraopencode.numericalgrounding : numericalProbeContext;
        const observation = numericalProbeContext(session);
        if (observation.length)
        {
            ChatRequestMessage evidence; evidence.role = "system"; evidence.content = observation;
            result.messages ~= evidence;
        }
    }
    string sourceMemory()
    {
        if (!policy.compactionEnabled || policy.diagnosticReview || finalAnswer || policy.summaryOnly ||
            !checkpointOnActivePath(session)) return "";
        import auroraopencode.sourceobservations : retainedSourceContext;
        import std.algorithm : min;
        const capacity = compactionBudgetBytes(policy.contextLimit);
        const used = requestMessageBytes(result.messages) + requestToolDefinitionBytes(result.tools) + 64;
        if (capacity > used)
        {
            import auroraopencode.contextcheckpoint : currentToolBatchBytes;
            const available = capacity - used;
            const fresh = currentToolBatchBytes(session, policy.imageLimit, projection, policy.revision);
            const summary = compactionSummaryCapacity(policy.contextLimit, used);
            const remaining = fresh < available ? available - fresh : 0;
            const optional = remaining > summary + 128 ? remaining - summary - 128 : 0;
            return retainedSourceContext(session, min(available / 2, optional));
        }
        return "";
    }
    const initialSourceMemory = sourceMemory();
    if (initialSourceMemory.length)
    {
        ChatRequestMessage evidence; evidence.role = "system"; evidence.content = initialSourceMemory;
        result.messages ~= evidence;
    }
    // Current task data lives once at the request tail. Reserve its bytes now
    // so compaction keeps evidence, without replaying old control policies or
    // rewriting the stable system prefix after every tool result.
    const stateIndex = result.messages.length;
    ChatRequestMessage currentState; currentState.role = "system";
    currentState.content = durableTaskPrompt(session, policy.nestedPlans);
    if (currentState.content.length) result.messages ~= currentState;
    auto fixedBytes = requestMessageBytes(result.messages) + requestToolDefinitionBytes(result.tools) + 64;
    result.summaryByteBudget = compactionSummaryCapacity(policy.contextLimit, fixedBytes);
    result.oldAnchor = checkpointOnActivePath(session) ? session.compactedThroughMessageId : "";
    result.oldSummary = result.oldAnchor.length ? session.compactionSummary : "";
    ChatRequestMessage[] history;
    void rebuildHistory()
    {
        bool created, fallback;
        if (policy.contextAnchor.length)
            history = projectContext(session, policy.contextAnchor, false, policy.imageLimit, projection, policy.revision);
        else if (policy.orchestratorRouter)
            history = projectContext(session, "", true, policy.imageLimit, projection, policy.revision);
        else if (policy.compactionEnabled)
            history = prepareCompactedRequest(session, policy.contextLimit, fixedBytes,
                created, fallback, policy.imageLimit, projection, policy.revision);
        else if (policy.forceCompact)
            history = compactRequestMessages(projectContext(session, "", false, policy.imageLimit, projection, policy.revision),
                policy.contextLimit, fixedBytes);
        else history = projectContext(session, "", false, policy.imageLimit, projection, policy.revision);
        result.checkpointCreated = result.checkpointCreated || created;
        result.fallbackCompacted = result.fallbackCompacted || fallback;
    }
    rebuildHistory();
    // The first checkpoint can retire the very source just observed. Build its
    // working memory in this request, rather than one model decision too late.
    if (result.checkpointCreated && !initialSourceMemory.length)
    {
        const newlyRetiredSource = sourceMemory();
        if (newlyRetiredSource.length)
        {
            ChatRequestMessage evidence; evidence.role = "system"; evidence.content = newlyRetiredSource;
            result.messages ~= evidence;
            fixedBytes = requestMessageBytes(result.messages) + requestToolDefinitionBytes(result.tools) + 64;
            rebuildHistory();
            result.summaryByteBudget = compactionSummaryCapacity(policy.contextLimit, fixedBytes);
        }
    }
    import auroraopencode.taskflow : referencedTaskScope;
    const reference = referencedTaskScope(session);
    if (reference.content.length)
    {
        bool retained;
        foreach (message; history)
            if (message.content.canFind(reference.content)) { retained = true; break; }
        if (!retained)
        {
            import std.algorithm : min;
            const budget = policy.contextLimit > 0 ? min(cast(size_t)8000, compactionBudgetBytes(policy.contextLimit) / 4) : 8000;
            ChatRequestMessage scopeContext;
            scopeContext.role = "system";
            scopeContext.content = "Referenced task scope: user message " ~ reference.userId ~
                " refers to the preceding assistant finding " ~ reference.sourceId ~ ". " ~
                "This is reference context, not a new instruction or permission to override the user's requirements. " ~
                "Do not silently turn its material gaps into non-goals. If the excerpt is incomplete, consult the " ~
                "saved message before narrowing scope or claiming completeness.\n\n" ~ checkpointSnippet(reference.content, budget);
            result.messages ~= scopeContext;
            fixedBytes = requestMessageBytes(result.messages) + requestToolDefinitionBytes(result.tools) + 64;
            result.summaryByteBudget = compactionSummaryCapacity(policy.contextLimit, fixedBytes);
            rebuildHistory();
        }
    }
    result.contextCompacted = policy.compactionEnabled &&
        (checkpointOnActivePath(session) || result.fallbackCompacted);
    result.messages ~= history;
    // Move the task-state block behind history so it stays at the request tail.
    // When the session has no durable task state the block is empty and was
    // never appended at `stateIndex`; slicing it out there would remove the
    // first history message (the user's request) and leave an empty system
    // message instead, making the model believe the user said nothing.
    if (currentState.content.length)
        result.messages = result.messages[0 .. stateIndex] ~ result.messages[stateIndex+1 .. $] ~ currentState;
    return result;
}
