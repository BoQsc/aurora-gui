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
    import auroraopencode.goalmode : goalContinuationActive;
    // Admission is shared by the desktop and actors. Persist the goal's work
    // role once its answered side request has crossed the durable boundary.
    if (goalContinuationActive(session)) session.contract.currentIntent = "continuation";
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
            if (policy.nestedPlans)
                system.content ~= "\n# Experimental nested plans\n" ~
                    "When one existing plan step needs a detailed " ~
                    "checklist, use update_subplan with its 1-based " ~
                    "parent_step. This adds one collapsible level without " ~
                    "replacing the main plan. Keep the parent step " ~
                    "in_progress until its outcome is complete.\n";
            import auroraopencode.planprogress : initialPlanSuggestion;
            if (!policy.diagnosticReview && !focus)
                foreach (tool; policy.availableTools)
                    if (tool.name == "update_plan") { system.content ~= "\n" ~ initialPlanSuggestion ~ "\n"; break; }
            system.content ~= policy.planPrompt;
            if (focus)
                system.content ~= "\nRepeated unchanged inspection has not advanced the task. " ~
                    "For this decision use a command/check or a small necessary edit. Run the next " ~
                    "declared acceptance check" ~ (trackedChecks ? " through verify" : "") ~
                    ", or implement its specific missing behavior. Repeated passing checks and " ~
                    "Python/shell file viewers do not advance this outcome. " ~
                    "All tools remain available. Inspect a missing range or changed dependency when necessary; " ~
                    "reuse unchanged source already supplied. Do not ask for Continue or routine approval.\n";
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
            "Use at most four focused tool rounds. Source and screenshots are evidence; prior claims are not proof.";
        result.messages ~= review;
    }
    const desktop = desktopRoute(session);
    ChatRequestMessage desktopPolicy;
    desktopPolicy.role = "system"; desktopPolicy.content = desktopRoutePrompt(desktop);
    result.messages ~= desktopPolicy;
    if (policy.toolsEnabled && !finalAnswer && !policy.summaryOnly)
        foreach (tool; policy.availableTools)
        {
            if (policy.diagnosticReview && !diagnosticToolAllowed(tool.name)) continue;
            if (tool.name == "screen" && !desktop.observe) continue;
            if (tool.name == "computer" && !desktop.input) continue;
            if (!policy.nestedPlans && tool.name == "update_subplan") continue;
            if (!goalActive(session) && tool.name == "goal_complete") continue;
            result.tools ~= compactContextTool(tool, policy.contextLimit);
        }
    if (policy.orchestratorEnabled)
        result.tools = experimentalOrchestratorFilterTools(result.tools, policy.orchestratorRouter);
    import auroraopencode.turnpolicy : operationRecoveryNeeded;
    result.operationDispatch = result.tools.length && !policy.diagnosticReview &&
        !finalAnswer && !policy.summaryOnly && operationRecoveryNeeded(session, policy.toolsEnabled);
    if (result.operationDispatch)
    {
        ChatRequestMessage operation;
        operation.role = "system";
        operation.content = "Select and invoke the next grounded tool operation for the outstanding outcome. " ~
            "Use the current failure, exact pending invocation and existing evidence. Preserve every verification " ~
            "requirement and all original inputs. Reuse successful observations and side effects. " ~
            "Complete the operation before returning another final answer; make routine choices without requesting approval. " ~
            "Planning records the work and is optional when the next action is already clear.";
        result.messages ~= operation;
    }


    // The answer contract is fixed for this user request. Keep it ahead of
    // append-only tool history: the single-system compatibility projection
    // otherwise inserts each new checkpoint before it and rewrites the prefix.
    ChatRequestMessage contract;
    contract.role = "system"; contract.content = responseContract;
    result.messages ~= contract;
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
    return result;
}
