module auroraopencode.taskstate;

import auroraopencode.core;
import auroraopencode.checkout : canonicalPath, checkoutIdentity, checkoutOwnsPath;
import auroraopencode.contextpolicy : latestActualUserRequest;
import auroraopencode.requestintent : instructionText, workRestrictionRequest, answerOnlyRequest, requestsVerb,
    artifactChangeRequested, explicitlyNewTask, requestIntent, RequestIntent;
import auroraopencode.taskflow : taskMessagePath, taskInstruction, evidenceKind, taskEvidenceIndex, turnHasArtifactEdit, referencedTaskScope;
import std.algorithm : canFind;
import std.array : appender, join;
import std.conv : to;
import std.digest : toHexString;
import std.digest.sha : sha256Of;
import std.file : exists, isDir;
import std.json : JSONValue, JSONType, parseJSON;
import std.path : absolutePath;
import std.string : strip, startsWith, endsWith, splitLines, indexOf, toLower;

private string field(JSONValue value, string key)
{
    if (value.type == JSONType.object)
        if (auto f = key in value.object) if (f.type == JSONType.string) return f.str.strip;
    return "";
}
private string[] strings(JSONValue value, string key)
{
    string[] result;
    if (value.type == JSONType.object)
        if (auto f = key in value.object) if (f.type == JSONType.array)
            foreach (item; f.array) if (item.type == JSONType.string) result ~= item.str;
    return result;
}
private const(ChatMessage)* message(const ref ChatSession s, string id)
{
    foreach_reverse (i; activeMessagePath(s)) if (s.messages[i].id == id) return &s.messages[i];
    foreach_reverse (i; activeMessagePath(s)) if (s.messages[i].toolCallId == id) return &s.messages[i];
    return null;
}
private bool bookkeeping(string tool)
{
    return ["task", "update_plan", "update_subplan", "read_plan", "read_history", "request_input",
        "task_blocker", "ask_user", "retire_images", "tool_status", "assign", "finish", "goal_complete"].canFind(tool);
}

OpenCodeToolDef taskToolDefinition()
{
    return OpenCodeToolDef("task",
        "Manage user scope and delivery, independently of the optional plan. " ~
        "scope interprets the current request using its conversation: intent is a semantic judgment, not a keyword gate. " ~
        "Keep original request IDs; references names the discussed findings adopted by a follow-up. " ~
        "Bind workspace to an observed source with workspace_evidence; never copy a project just to make checks count. " ~
        "complete assesses delivered outcomes against every scope request and current evidence after the relevant checks. " ~
        "review records integration and design judgment; for UI examine existing command placement, redundancy and actual pixels. " ~
        "An unfinished outcome or review finding belongs in remaining, not in a completion claim. " ~
        "dependency records an evidenced user constraint or external dependency after feasible independent work; " ~
        "it does not ask permission for routine work. Ordinary replies/lookups need no task ceremony.",
        `{"type":"object","properties":{"action":{"type":"string","enum":["scope","complete","dependency"]},"request_id":{"type":"string"},"intent":{"type":"string","enum":["reply","research","implementation","operation"]},"references":{"type":"array","items":{"type":"string"}},"workspace":{"type":"string"},"workspace_evidence":{"type":"string"},"summary":{"type":"string"},"coverage":{"type":"array","items":{"type":"object","properties":{"request_id":{"type":"string"},"outcome":{"type":"string"},"evidence":{"type":"array","items":{"type":"string"}}},"required":["request_id","outcome","evidence"]}},"review":{"type":"object","properties":{"assessment":{"type":"string"},"evidence":{"type":"array","items":{"type":"string"}},"findings":{"type":"array","items":{"type":"string"}}},"required":["assessment","evidence","findings"]},"remaining":{"type":"array","items":{"type":"string"}},"kind":{"type":"string","enum":["constraint","external"]},"reason":{"type":"string"},"constraint_ids":{"type":"array","items":{"type":"string"}},"evidence":{"type":"array","items":{"type":"string"}},"independent_work_complete":{"type":"boolean"}},"required":["action"]}`);
}

string[] taskScopeIds(const ref ChatSession s)
{
    auto ids = s.contract.scopeIds.dup;
    if (s.contract.startMessageId.length && !ids.canFind(s.contract.startMessageId)) ids = [s.contract.startMessageId] ~ ids;
    return ids;
}

/// Paths come from executed native calls, not assistant claims about files.
string[] observedTaskPaths(const ref ChatMessage m, string workspace)
{
    string[] result;
    void add(string p)
    {
        if (!p.length) return;
        try { p = canonicalPath(absolutePath(p, workspace)); if (!result.canFind(p)) result ~= p; }
        catch (Exception) {}
    }
    try
    {
        const args = parseJSON(m.toolArgs);
        auto base = field(args, "workdir"); if (base.length) workspace = absolutePath(base, workspace);
        foreach (key; ["filePath", "path"]) add(field(args, key));
        if (m.toolName == "run") add(field(args, "workdir"));
        foreach (key; ["patch", "input", "text"])
            foreach (line; field(args, key).splitLines)
                foreach (prefix; ["*** Add File: ", "*** Update File: ", "*** Delete File: ", "*** Move to: "])
                    if (line.startsWith(prefix)) add(line[prefix.length .. $].strip);
    }
    catch (Exception) {}
    return result;
}

bool explicitObservationRequest(string text)
{
    if (artifactChangeRequested(text) && !workRestrictionRequest(text)) return false;
    if (requestIntent(text) == RequestIntent.implementation && !workRestrictionRequest(text)) return false;
    return answerOnlyRequest(text) || requestsVerb(text,
        ["read", "research", "review", "inspect", "analyze", "analyse", "look", "find", "explain", "describe",
         "check", "compare", "evaluate", "diagnose", "investigate", "audit", "list", "enumerate", "search", "show",
         "measure", "quantify", "count", "identify", "locate"]);
}

bool taskMeaningNeeded(const ref ChatSession s) { return s.contract.purpose == "unresolved"; }

private string completionKey(const ref ChatSession s)
{
    auto value = appender!string();
    foreach (id; taskScopeIds(s))
    {
        auto m = message(s, id); value.put(id ~ "\n" ~ (m is null ? "" : m.content) ~ "\n");
    }
    value.put(s.contract.workspace ~ "\n");
    // A corroborating check on identical declared inputs does not require a
    // second delivery review. Changed bytes or a new mutation still revoke it.
    string checkIdentity = s.verificationScope;
    foreach_reverse (i; taskMessagePath(s))
    {
        const ref m = s.messages[i];
        if (m.failed || !m.verificationCheck.length ||
            !(m.verificationCheck.canFind("test") || m.verificationCheck.canFind("artifacts") || m.verificationCheck.canFind("interaction"))) continue;
        try
        {
            const end = m.content.indexOf("\nVerification receipt:");
            const report = parseJSON(end < 0 ? m.content : m.content[0 .. end]);
            if (field(report,"inputsSha256").length) checkIdentity = field(report,"workspace") ~ "\n" ~ field(report,"inputsSha256");
        }
        catch (Exception) {}
        break;
    }
    value.put(checkIdentity);
    foreach_reverse (i; taskMessagePath(s))
    {
        const ref m = s.messages[i];
        if (m.role == "tool" && (evidenceKind(m) == "edit" || (m.workspaceChanged && !m.verificationCheck.length)))
        {
            value.put(m.id ~ "\n" ~ m.toolArgs ~ "\n" ~ to!string(m.failed));
            break;
        }
    }
    return sha256Of(value.data).toHexString.idup;
}

bool taskCompletionValid(const ref ChatSession s)
{
    return s.contract.completion.length && s.contract.completion.startsWith(completionKey(s) ~ "|") &&
        s.verificationStatus != "required" && s.verificationStatus != "failed" && !s.contract.dependency.length;
}

bool taskCompletionNeeded(const ref ChatSession s)
{
    const current = latestActualUserRequest(s);
    if (!s.contract.id.length || workRestrictionRequest(current) || explicitObservationRequest(current)) return false;
    if (["analysis", "clarification", "conversation"].canFind(s.contract.currentIntent) && !turnHasArtifactEdit(s)) return false;
    if (s.contract.intent == "implementation" && s.contract.scopeIds.length) return true;
    foreach (i; taskMessagePath(s))
        if (evidenceKind(s.messages[i]) == "edit" || s.messages[i].workspaceChanged) return true;
    return false;
}

string taskControlError(const ref ChatSession s, string arguments)
{
    try
    {
        const v = parseJSON(arguments);
        const action = field(v, "action");
        if (action == "scope")
        {
            auto request = message(s, field(v, "request_id"));
            if (request is null || !taskInstruction(s, *request)) return "scope requires a real user request_id on this branch.";
            import auroraopencode.goalmode : goalContinuationActive;
            if (!goalContinuationActive(s))
                foreach_reverse (i; activeMessagePath(s))
                    if (taskInstruction(s,s.messages[i]))
                    {
                        if (request.id != s.messages[i].id) return "Interpret the current user request; older requests remain scope, not a new authorization.";
                        break;
                    }
            const role = field(v, "intent");
            if (!["reply", "research", "implementation", "operation"].canFind(role)) return "scope requires an intent.";
            if (["implementation", "operation"].canFind(role) &&
                (workRestrictionRequest(latestActualUserRequest(s)) || explicitObservationRequest(request.content)))
                return "This user request authorizes an answer or observation. Preserve that boundary.";
            foreach (id; strings(v, "references"))
            {
                auto source = message(s, id);
                if (source is null || source.failed) return "references must name actual successful messages on this branch.";
            }
            const root = field(v, "workspace");
            if (root.length)
            {
                if (!exists(root) || !isDir(root)) return "The workspace directory does not exist.";
                auto source = message(s, field(v, "workspace_evidence"));
                if (source is null || source.role != "tool" || source.failed) return "Bind workspace using a successful native source observation.";
                bool grounded;
                foreach (p; observedTaskPaths(*source, s.contract.workspace))
                    if (checkoutOwnsPath(root, p)) grounded = true;
                if (!grounded) return "The workspace is not the checkout observed by workspace_evidence.";
            }
            return "";
        }
        if (action == "dependency")
        {
            if (!["constraint", "external"].canFind(field(v, "kind")) || !field(v, "reason").length)
                return "dependency requires kind and the concrete reason.";
            if (!("independent_work_complete" in v.object) || v["independent_work_complete"].type != JSONType.true_)
                return "Complete feasible independent work before recording a dependency.";
            if (field(v, "kind") == "constraint")
            {
                if (!strings(v, "constraint_ids").length) return "Name the actual user constraint_ids; a technical failure is not a user restriction.";
                foreach (id; strings(v, "constraint_ids"))
                {
                    auto m = message(s, id);
                    if (m is null || !taskInstruction(s, *m)) return "constraint_ids must be real user instructions.";
                }
            }
            if (!strings(v, "evidence").length) return "Record the inspected dependency and feasible alternatives as evidence.";
            foreach (id; strings(v, "evidence"))
            {
                auto observed = message(s, id);
                if (observed is null || observed.role != "tool" || bookkeeping(observed.toolName))
                    return "Dependency evidence must be an actual observation or failed operation, not a declaration.";
            }
            return "";
        }
        if (action != "complete") return "Unknown task action.";
        if (workRestrictionRequest(latestActualUserRequest(s))) return "The user limited this turn to a reply or hold; preserve the parent delivery state.";
        if (s.planMode) return "The user selected Plan mode; delivery cannot be completed before approval.";
        if (!field(v, "summary").length) return "Completion requires a result summary.";
        if (!("remaining" in v.object) || v["remaining"].type != JSONType.array || v["remaining"].array.length)
            return "Keep unfinished outcomes open. Report progress or record an evidenced dependency instead of completion.";
        if (s.contract.dependency.length) return "The task has an unresolved dependency.";
        if (s.verificationStatus == "required" || s.verificationStatus == "failed") return "The changed behavior still needs its relevant verification.";
        import auroraopencode.executioncontrol : executionState;
        const execution = executionState(s);
        if (execution.pendingChecks.length) return "Actual named failed checks remain unresolved.";
        if (execution.actionMissing) return "The requested action is not established by inspection or bookkeeping. Deliver it or check the actual no-change outcome.";
        auto review = "review" in v.object;
        if (review is null || !field(*review, "assessment").length ||
            !("findings" in review.object) || (*review)["findings"].type != JSONType.array || (*review)["findings"].array.length)
            return "Review integration and design against the requested outcome; unresolved review findings prevent completion.";
        auto proofs = taskEvidenceIndex(s);
        bool successful(string id)
        {
            auto m = message(s, id);
            return m !is null && m.role == "tool" && !m.failed && !bookkeeping(m.toolName);
        }
        if (!strings(*review, "evidence").length) return "Review requires observed source, runtime or visual evidence.";
        foreach (id; strings(*review, "evidence")) if (!successful(id)) return "Review evidence must name actual successful observations.";
        bool visualChange, visualEvidence;
        foreach (i; taskMessagePath(s))
            if (evidenceKind(s.messages[i]) == "edit")
                foreach (path; observedTaskPaths(s.messages[i], s.contract.workspace))
                    if (path.canFind(".scene.json") || path.endsWith(".css") || path.endsWith(".html") || path.endsWith(".jsx") || path.endsWith(".tsx"))
                        visualChange = true;
        foreach (id; strings(*review, "evidence"))
        {
            auto m = message(s, id);
            if (m.images.length || ["view_image", "screen"].canFind(m.toolName)) visualEvidence = true;
        }
        if (visualChange && !visualEvidence) return "A changed UI needs review of the actual pixels and integration, not only source assertions or node counts.";
        const coverage = "coverage" in v.object;
        if (coverage is null || coverage.type != JSONType.array) return "Assess coverage of the user's scope, not the plan's rows.";
        string[] covered;
        foreach (row; coverage.array)
        {
            const id = field(row, "request_id");
            if (!taskScopeIds(s).canFind(id) || !field(row, "outcome").length || !strings(row, "evidence").length)
                return "Each coverage row needs an original scope request_id, delivered outcome and real evidence.";
            foreach (proof; strings(row, "evidence"))
            {
                if (!successful(proof)) return "Coverage evidence is absent, failed or only bookkeeping.";
                auto m = message(s, proof);
                if (evidenceKind(*m) == "edit" && s.contract.workspace.length)
                    foreach (p; observedTaskPaths(*m, s.contract.workspace))
                        if (!checkoutOwnsPath(s.contract.workspace, p))
                            return "Delivery evidence belongs to another checkout. Bind the actual project; do not verify a copied shadow project.";
                if (m.verificationCheck.length)
                {
                    auto p = proof in proofs;
                    if (p is null || !(*p).startsWith("verify-current|")) return "The cited behavioral check is historical or stale.";
                }
            }
            covered ~= id;
        }
        foreach (id; taskScopeIds(s)) if (!covered.canFind(id)) return "Original user scope is missing from the delivery assessment: " ~ id;
        return "";
    }
    catch (Exception) { return "task requires valid structured arguments; preserved scope and evidence have not changed."; }
}

/// Called only by the execution owner after native validation and append.
void applyTaskControl(ref ChatSession s, string arguments, string callId)
{
    const v = parseJSON(arguments);
    const action = field(v, "action");
    if (action == "scope")
    {
        const role = field(v, "intent");
        s.contract.purpose = role;
        s.contract.currentIntent = role == "research" ? "analysis" : role == "reply" ? "clarification" : "implementation";
        if (role == "implementation" || role == "operation")
        {
            s.contract.intent = "implementation";
            foreach (id; [s.contract.startMessageId, field(v, "request_id")])
                if (id.length && !s.contract.scopeIds.canFind(id)) s.contract.scopeIds ~= id;
        }
        foreach (id; strings(v, "references")) if (!s.contract.referenceIds.canFind(id)) s.contract.referenceIds ~= id;
        // An adopted explanation carries its existing project ownership. Walk
        // only the explicit reference chain on this branch, never arbitrary
        // archived tasks or model-written plans.
        bool[string] seen;
        void inherit(string id)
        {
            if (id in seen) return;
            seen[id] = true;
            auto source = message(s, id);
            if (source is null || !source.taskStateJson.length) return;
            ChatSession parent; restoreActiveTaskState(parent, source.taskStateJson);
            parent.messages = s.messages; parent.activeLeafId = source.id;
            foreach (request; taskScopeIds(parent))
                if (message(s, request) !is null && !s.contract.scopeIds.canFind(request)) s.contract.scopeIds ~= request;
            foreach (i; taskMessagePath(parent))
            {
                const ref rule = parent.messages[i];
                if (taskInstruction(parent,rule) && !s.contract.referenceIds.canFind(rule.id))
                    s.contract.referenceIds ~= rule.id;
            }
            const reference = referencedTaskScope(parent);
            if (reference.sourceId.length)
            {
                if (!s.contract.referenceIds.canFind(reference.sourceId)) s.contract.referenceIds ~= reference.sourceId;
                inherit(reference.sourceId);
            }
        }
        if (!explicitlyNewTask(latestActualUserRequest(s)) && (role == "implementation" || role == "operation"))
            foreach (id; strings(v, "references")) inherit(id);
        if (field(v, "workspace").length && (role == "implementation" || role == "operation"))
        {
            s.contract.workspace = canonicalPath(field(v, "workspace"));
            s.contract.workspaceEvidence = field(v, "workspace_evidence");
            s.verificationScope = ""; s.verificationStatus = "required";
        }
        if (role == "implementation" || role == "operation")
        { s.contract.completion = ""; s.contract.dependency = ""; s.taskStatus = "active"; }
    }
    else if (action == "complete")
    {
        if (s.contract.purpose == "unresolved") s.contract.purpose = "implementation";
        s.contract.completion = completionKey(s) ~ "|" ~ callId;
        s.taskStatus = "completed";
    }
    else
    {
        s.contract.dependency = arguments;
        s.contract.blocker = field(v, "reason");
        s.taskStatus = field(v, "kind") == "constraint" ? "waiting_dependency" : "active";
    }
}

bool taskConstraintPending(const ref ChatSession s)
{
    try { return field(parseJSON(s.contract.dependency), "kind") == "constraint"; }
    catch (Exception) { return false; }
}

string taskExternalDependency(const ref ChatSession s)
{
    try
    {
        const dependency = parseJSON(s.contract.dependency);
        if (field(dependency, "kind") == "external") return s.contract.dependency;
    }
    catch (Exception) {}
    return "";
}

string taskStateContext(const ref ChatSession s, size_t budget = 12000)
{
    import auroraopencode.taskcontext : taskExcerpt;
    auto outp = appender!string();
    void line(string text)
    {
        if (outp.data.length < budget) outp.put(taskExcerpt(text, budget-outp.data.length));
    }
    outp.put("\n# Current task\nPurpose: " ~ s.contract.purpose ~ "\nInterpretation hint: " ~ s.contract.currentIntent ~ " (the user's words and context govern).\n");
    foreach (id; taskScopeIds(s))
    {
        auto m = message(s, id);
        if (m !is null) line("User scope " ~ id ~ ": " ~ taskExcerpt(m.content, 2200) ~ "\n");
    }
    foreach (id; s.contract.referenceIds)
    {
        auto m = message(s, id);
        if (m !is null) line((taskInstruction(s,*m) ? "User context " : "Referenced discussion ") ~ id ~
            (taskInstruction(s,*m) ? ":\n" : " (context, not new authority):\n") ~ taskExcerpt(m.content, 2400) ~ "\n");
    }
    outp.put("Workspace: " ~ s.contract.workspace ~ "\nChecks: " ~ s.verificationStatus ~
        "\nDelivery assessed: " ~ (taskCompletionValid(s) ? "yes" : "no") ~ "\n");
    if (s.contract.dependency.length) line("Recorded dependency: " ~ s.contract.dependency ~ "\n");
    import auroraopencode.controlhistory : pendingRecoveryIndex;
    const recovery=pendingRecoveryIndex(s);
    if (recovery != size_t.max) line("Current recovery (supersedes prior recovery notes):\n" ~ taskExcerpt(s.messages[recovery].content,2000) ~ "\n");
    foreach (step; s.taskSteps) if (step.status != "completed") line("Plan position (advisory) " ~ step.id ~ ": " ~ step.text ~ "\n");
    foreach_reverse (saved; s.taskArchive)
    {
        ChatSession background; restoreActiveTaskState(background,saved);
        line("Background task (inactive; read_plan task_id=" ~ background.contract.id ~ "): " ~
            taskExcerpt(background.objective,480) ~ "\n");
        break;
    }
    return outp.data;
}
