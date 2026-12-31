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
    if(!id.length)return null;
    const path = activeMessagePath(s);
    const(ChatMessage)* imageOwner(size_t index)
    {
        const ref attachment = s.messages[index];
        if (!attachment.internal || !attachment.images.length) return null;
        foreach_reverse (i; path)
            if (s.messages[i].id == attachment.parentId && s.messages[i].role == "tool" &&
                !s.messages[i].failed && ["view_image", "screen", "computer"].canFind(s.messages[i].toolName))
                return &s.messages[i];
        return null;
    }
    foreach_reverse (i; path) if (s.messages[i].id == id)
    { auto owner = imageOwner(i); return owner is null ? &s.messages[i] : owner; }
    foreach_reverse (i; path) if (s.messages[i].toolCallId == id) return &s.messages[i];
    import auroraopencode.imagecontext : imageReferenceId;
    foreach_reverse (i; path)
    {
        auto owner = imageOwner(i); if (owner is null) continue;
        foreach (slot, picture; s.messages[i].images)
        {
            if (id == imageReferenceId(s,i,slot) || id == picture.originalBlob || id == picture.blob) return owner;
            if (picture.sourcePath.length && s.contract.workspace.length)
                try { if (canonicalPath(absolutePath(id,s.contract.workspace)) == canonicalPath(picture.sourcePath)) return owner; }
                catch (Exception) {}
        }
    }
    return null;
}
/// Models cite an observation by its id, often followed by a short explanation
/// ("call_xxx: README says ..."). The id binds the claim to an executed
/// observation; rejecting the citation over a trailing note made every natural
/// retry fail with no new information.
private const(ChatMessage)* citedMessage(const ref ChatSession s, string reference)
{
    const text = reference.strip;
    if (!text.length) return null;
    if (auto exact = message(s, text)) return exact;
    size_t at;
    while (at < text.length && (text[at] == '`' || text[at] == '"' || text[at] == '\'')) ++at;
    size_t end = at;
    while (end < text.length)
    {
        const c = text[end];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
            (c >= '0' && c <= '9') || c == '_' || c == '-') { ++end; continue; }
        break;
    }
    if (end == at) return null;
    const token = text[at .. end];
    if (at == 0 && end == text.length) return null;
    return message(s, token);
}
bool taskBookkeepingTool(string tool)
{
    return ["task", "update_plan", "update_subplan", "read_plan", "read_history", "request_input",
        "task_blocker", "ask_user", "retire_images", "tool_status", "assign", "finish", "goal_complete"].canFind(tool);
}

bool taskControlMessage(const ref ChatMessage m)
{
    return m.role=="tool" && taskBookkeepingTool(m.toolName);
}

/// An image reference resolves only through the native tool/attachment pair.
bool observedTaskImage(const ref ChatSession s, string reference)
{
    auto observed = citedMessage(s,reference);
    if (observed is null || observed.failed || observed.role != "tool") return false;
    if (["view_image", "screen"].canFind(observed.toolName) || observed.images.length) return true;
    if(observed.toolName=="computer")
        foreach(index;activeMessagePath(s))
            if(s.messages[index].internal && s.messages[index].parentId==observed.id && s.messages[index].images.length)return true;
    if (observed.verificationCheck.length)
        try
        {
            const end=observed.content.indexOf("\nVerification receipt:");
            const report=parseJSON(end<0?observed.content:observed.content[0..end]);
            auto root=field(report,"workspace"); if(!root.length)root=s.contract.workspace;
            foreach(input;strings(report,"inputs"))
                if(observedTaskImage(s,canonicalPath(absolutePath(input,root))))return true;
        }
        catch(Exception){}
    return false;
}

private string citableExcerpt(string text)
{
    const end=text.indexOf('\n');
    const line=(end<0?text:text[0..end]).strip;
    return line.length>70?line[0..70]~"…":line;
}

/// Evidence is cited by message id, and a model cannot invent one. Naming the
/// rule without the ids it accepts left every retry of the same assessment
/// failing with no new information, which became an unbounded recovery loop.
private string availableTaskEvidence(const ref ChatSession s)
{
    string result;
    bool image,check;
    string[] recent;
    bool[string] listed;
    int inspected;
    foreach_reverse(index;taskMessagePath(s))
    {
        const ref m=s.messages[index];if(m.role!="tool"||m.failed||taskBookkeepingTool(m.toolName))continue;
        if(++inspected>128)break;
        const id=m.toolCallId.length?m.toolCallId:m.id;
        if(!image && ["view_image","screen"].canFind(m.toolName))
        {result~="Observed pixels: "~id~" ("~m.toolName~"). ";image=true;}
        if(!check && m.verificationCheck.length)
        {result~="Recorded check: "~id~" ("~m.verificationCheck~"; current task verification="~s.verificationStatus~"). ";check=true;}
        if(recent.length<6 && !(id in listed))
        {listed[id]=true;recent~=id~" ("~m.toolName~": "~citableExcerpt(m.content)~")";}
    }
    if(recent.length)result~="Citable observation ids for review and coverage evidence: "~recent.join("; ")~". ";
    return result;
}

private string constraintError(const ref ChatSession s, JSONValue dependency)
{
    if(field(dependency,"kind")!="constraint")return "";
    bool locked, checked;
    const proofs=taskEvidenceIndex(s);
    foreach(id;strings(dependency,"evidence"))
    {
        auto m=citedMessage(s,id);if(m is null)continue;
        const text=m.content.toLower;
        bool build;
        try
        {
            import std.path:baseName,stripExtension;
            const program=stripExtension(baseName(field(parseJSON(m.toolArgs),"program"))).toLower;
            build=["dub","dmd","ldc2","gdc","link","cl","gcc","g++","clang","cmake","ninja","msbuild","dotnet","cargo","rustc","go"].canFind(program);
        }
        catch(Exception){}
        if(build && m.failed && m.toolName=="run" && (text.canFind("access is denied") || text.canFind("sharing violation") ||
            text.canFind("mapped image") || text.canFind("file in use"))) locked=true;
        const key=m.toolCallId.length?m.toolCallId:m.id;
        if(auto proof=key in proofs) if((*proof).startsWith("verify-current|") &&
            (m.verificationCheck.canFind("tests")||m.verificationCheck.canFind("interaction"))) checked=true;
    }
    return locked&&!checked ? "A locked output does not establish that source work is blocked. Keep the live app open; " ~
        "use verify's isolated output or a separate build target, implement and check the remaining behavior on the actual source, " ~
        "then record a deployment-only dependency with that current check if applying it still requires a forbidden restart." : "";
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
        `{"type":"object","properties":{"action":{"type":"string","enum":["scope","complete","dependency"]},"request_id":{"type":"string"},"intent":{"type":"string","enum":["reply","research","implementation","operation"]},"references":{"type":"array","items":{"type":"string"}},"workspace":{"type":"string"},"workspace_evidence":{"type":"string"},"summary":{"type":"string"},"coverage":{"type":"array","items":{"type":"object","properties":{"request_id":{"type":"string"},"outcome":{"type":"string"},"evidence":{"type":"array","items":{"type":"string","description":"Observation id from this conversation (a tool call id such as call_...), optionally followed by a short explanation."}}},"required":["request_id","outcome","evidence"]}},"review":{"type":"object","properties":{"assessment":{"type":"string"},"evidence":{"type":"array","items":{"type":"string","description":"Observation id from this conversation (a tool call id such as call_...), optionally followed by a short explanation."}},"findings":{"type":"array","items":{"type":"string"}}},"required":["assessment","evidence","findings"]},"remaining":{"type":"array","items":{"type":"string"}},"kind":{"type":"string","enum":["constraint","external"]},"reason":{"type":"string"},"constraint_ids":{"type":"array","items":{"type":"string"}},"evidence":{"type":"array","items":{"type":"string","description":"Observation id from this conversation (a tool call id such as call_...), optionally followed by a short explanation."}},"independent_work_complete":{"type":"boolean"}},"required":["action"]}`);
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
        // A verification receipt names the files it hashed. That is an
        // observation of those source paths, so a check outside a single-file
        // tool can still bind the checkout it ran in; without it a scope call
        // could only cite read/write/grep arguments.
        foreach (entry; strings(args, "inputs")) add(entry);
        if (m.toolName == "run") add(field(args, "workdir"));
        foreach (key; ["patch", "input", "text"])
            foreach (line; field(args, key).splitLines)
                foreach (prefix; ["*** Add File: ", "*** Update File: ", "*** Delete File: ", "*** Move to: "])
                    if (line.startsWith(prefix)) add(line[prefix.length .. $].strip);
    }
    catch (Exception) {}
    return result;
}

/// The failed calls a completion assessment may not waive. The task tool
/// repeated a generic verification objection while these invocations were the
/// actual obstacle, so the refusal names them directly.
private string pendingCheckIds(string pending)
{
    string[] ids;
    foreach (line; pending.splitLines)
    {
        const marker = "Behavioral check ";
        const at = line.indexOf(marker);
        if (at < 0) continue;
        const rest = line[at + marker.length .. $];
        const end = rest.indexOf(" failed and has not passed");
        if (end > 0 && !ids.canFind(rest[0 .. end])) ids ~= rest[0 .. end];
    }
    return ids.join(", ");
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

/// Reconcile loaded chats before requesting a model decision. This must also
/// run for contracts created by previous builds, without a synthetic scope call.
bool reconcileTaskContext(ref ChatSession s, const(size_t)[] knownPath = null)
{
    if(s.contract.contextRevision>=1 || !s.contract.startMessageId.length)return false;
    const wasParked=s.taskStatus=="waiting_dependency";
    const path=knownPath is null ? activeMessagePath(s) : knownPath;
    size_t anchor=path.length;
    foreach(i,index;path)if(s.messages[index].id==s.contract.startMessageId){anchor=i;break;}
    if(anchor==path.length)return false; // Header loaded without its history.
    const request=s.messages[path[anchor]].content;
    if(!explicitlyNewTask(request) && !workRestrictionRequest(request) && !explicitObservationRequest(request))
        for(auto before=anchor;before>0;)
        {
            const ref prior=s.messages[path[--before]];
            if(prior.internal)continue;
            if(prior.role=="user")break;
            if(prior.role!="assistant" || prior.failed || !prior.taskStateJson.length)continue;
            ChatSession parent;restoreActiveTaskState(parent,prior.taskStateJson);
            if(parent.contract.id!=s.contract.id && parent.contract.intent=="implementation" &&
                ["clarification","analysis","conversation"].canFind(parent.contract.currentIntent) &&
                requestIntent(request)!=RequestIntent.implementation)
                inheritTaskScope(s,[prior.id]);
            break;
        }
    bool explicitBinding;
    foreach(index;path[anchor..$])
    {
        const ref m=s.messages[index];
        if(m.failed||m.toolName!="task")continue;
        try{const a=parseJSON(m.toolArgs);if(field(a,"action")=="scope" && ["implementation","operation"].canFind(field(a,"intent")) && field(a,"workspace").length &&
            canonicalPath(field(a,"workspace"))==canonicalPath(s.contract.workspace))explicitBinding=true;}
        catch(Exception){}
    }
    if(!explicitBinding && !workRestrictionRequest(request) && !explicitObservationRequest(request))
        foreach(index;path[anchor..$])
        {
            const ref m=s.messages[index];
            if(m.failed || !["write","edit","apply_patch"].canFind(m.toolName))continue;
            const paths=observedTaskPaths(m,s.contract.workspace);
            if(!paths.length)continue;
            import std.path:dirName;
            const root=checkoutIdentity(exists(paths[0])&&isDir(paths[0])?paths[0]:dirName(paths[0]));
            if(canonicalPath(root)!=canonicalPath(s.contract.workspace))
            {
                s.contract.workspace=root;s.verificationScope="";s.verificationStatus="required";
                s.contract.completion="";
                if(s.taskStatus!="waiting_input")s.taskStatus="active";
            }
            s.contract.workspaceEvidence=m.toolCallId.length?m.toolCallId:m.id;
            s.contract.intent="implementation";
            if(s.contract.currentIntent=="analysis" && latestActualUserRequest(s)==request)s.contract.currentIntent="implementation";
            if(!s.contract.purpose.length)s.contract.purpose="implementation";
            break;
        }
    if(!s.contract.scopeIds.length)s.contract.scopeIds=[s.contract.startMessageId];
    if(s.contract.dependency.length)
        try
        {
            if(constraintError(s,parseJSON(s.contract.dependency)).length)
            {
                const wasWaiting=wasParked || s.turnStatus=="completed";
                s.contract.dependency="";s.contract.blocker="";s.taskStatus="active";
                s.contract.recoveryPending=wasWaiting && s.goalStatus!="paused" && !workRestrictionRequest(latestActualUserRequest(s));
            }
        }
        catch(Exception){}
    s.contract.contextRevision=1;
    return true;
}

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

/// A rejected completion is a repair request, but a series of rejections that
/// no new attempt satisfies cannot be cleared by repeating the call. The turn
/// owner surfaces the outstanding objection instead of paying for another
/// provider round that reproduces it; a new user message starts a fresh
/// assessment interval.
enum completionAssessmentLimit = 3;

string openCompletionAssessment(const ref ChatSession s)
{
    string latest;
    size_t rejections;
    foreach_reverse (index; taskMessagePath(s))
    {
        const ref m = s.messages[index];
        if (m.role == "user" && !m.internal) break;
        if (m.role == "assistant") continue;
        if (m.role != "tool" || m.toolName != "task") continue;
        // A recorded scope or dependency changed the contract; the next
        // assessment is not a repetition of this one.
        if (!m.failed) break;
        string action;
        try { action = field(parseJSON(m.toolArgs), "action"); }
        catch (Exception) { break; }
        if (action != "complete") break;
        if (!latest.length) latest = m.content;
        ++rejections;
    }
    return rejections >= completionAssessmentLimit ? latest.strip : "";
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
            // The documented default is the request this turn continues.
            // Omitting the id used to be an unrecoverable bookkeeping refusal
            // even though the conversation already owned that request.
            if (request is null || !taskInstruction(s, *request))
                foreach_reverse (i; activeMessagePath(s))
                    if (taskInstruction(s, s.messages[i]))
                    {
                        request = &s.messages[i];
                        break;
                    }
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
                auto source = citedMessage(s, id);
                if (source is null || source.failed) return "references must name actual successful messages on this branch.";
            }
            const root = field(v, "workspace");
            if (root.length)
            {
                if (!exists(root) || !isDir(root)) return "The workspace directory does not exist.";
                auto source = citedMessage(s, field(v, "workspace_evidence"));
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
            const recoverable=constraintError(s,v);if(recoverable.length)return recoverable;
            if (!["constraint", "external"].canFind(field(v, "kind")) || !field(v, "reason").length)
                return "dependency requires kind and the concrete reason.";
            if (!("independent_work_complete" in v.object) || v["independent_work_complete"].type != JSONType.true_)
                return "Complete feasible independent work before recording a dependency.";
            if (field(v, "kind") == "constraint")
            {
                if (!strings(v, "constraint_ids").length) return "Name the actual user constraint_ids; a technical failure is not a user restriction.";
                foreach (id; strings(v, "constraint_ids"))
                {
                    auto m = citedMessage(s, id);
                    if (m is null || !taskInstruction(s, *m)) return "constraint_ids must be real user instructions.";
                }
            }
            if (!strings(v, "evidence").length) return "Record the inspected dependency and feasible alternatives as evidence.";
            foreach (id; strings(v, "evidence"))
            {
                auto observed = citedMessage(s, id);
                if (observed is null || observed.role != "tool" || taskBookkeepingTool(observed.toolName))
                    return "Dependency evidence must be an actual observation or failed operation, not a declaration.";
            }
            return "";
        }
        if (action != "complete") return "Unknown task action.";
        if (workRestrictionRequest(latestActualUserRequest(s))) return "The user limited this turn to a reply or hold; preserve the parent delivery state.";
        if (s.planMode) return "The user selected Plan mode; delivery cannot be completed before approval.";

        // Shape problems are gathered together instead of returning at the
        // first one: the model used to discover the completion schema one
        // rejection per provider round, and a missing `remaining` heard only
        // "keep unfinished outcomes open" instead of being told the field.
        string[] problems;
        void problem(string text)
        {
            if (text.length && !problems.canFind(text)) problems ~= text;
        }
        if (!field(v, "summary").length)
            problem("Completion requires a result summary.");
        if (!("remaining" in v.object) || v["remaining"].type != JSONType.array)
            problem("Completion requires `remaining` as an array; pass remaining:[] when nothing remains unfinished.");
        else if (v["remaining"].array.length)
            problem("Keep unfinished outcomes open. Report progress or record an evidenced dependency instead of completion.");
        foreach (step; s.taskSteps)
            if (step.status != "completed")
                problem("The recorded plan still has open outcomes. Finish each one, or reconcile the plan with update_plan, before claiming completion.");
        foreach (plan; s.nestedPlans)
            foreach (step; plan.steps)
                if (step.status != "completed")
                    problem("The recorded plan still has open outcomes. Finish each one, or reconcile the plan with update_plan, before claiming completion.");
        if (s.contract.dependency.length) problem("The task has an unresolved dependency.");

        auto review = "review" in v.object;
        if (review is null || review.type != JSONType.object)
            problem("Review integration and design against the requested outcome: review requires an assessment, findings and evidence.");
        else
        {
            if (!field(*review, "assessment").length)
                problem("Review integration and design against the requested outcome: review requires an assessment.");
            auto findings = "findings" in review.object;
            if (findings is null)
                problem("review.findings is required; use [] when the review leaves nothing open.");
            else if (findings.type == JSONType.array ? findings.array.length > 0 : findings.type != JSONType.null_)
                problem("review.findings must be empty for a completion: resolve each finding, or move it into remaining[] and keep the outcome open.");
        }
        auto proofs = taskEvidenceIndex(s);
        bool successful(string id)
        {
            auto m = citedMessage(s, id);
            return m !is null && m.role == "tool" && !m.failed && !taskBookkeepingTool(m.toolName);
        }
        if (review !is null && review.type == JSONType.object)
        {
            auto evidenceField = "evidence" in review.object;
            const listed = strings(*review, "evidence");
            if (listed.length == 0)
                problem("Review requires observed source, runtime or visual evidence. " ~ availableTaskEvidence(s));
            else if (evidenceField.type != JSONType.array || evidenceField.array.length != listed.length)
                problem("Review evidence must name actual successful observations. " ~ availableTaskEvidence(s));
            else
                foreach (id; listed)
                    if (!successful(id))
                    {
                        problem("Review evidence must name actual successful observations. " ~ availableTaskEvidence(s));
                        break;
                    }
        }
        bool visualChange, visualEvidence;
        foreach (i; taskMessagePath(s))
            if (evidenceKind(s.messages[i]) == "edit")
                foreach (path; observedTaskPaths(s.messages[i], s.contract.workspace))
                    if (path.canFind(".scene.json") || path.endsWith(".css") || path.endsWith(".html") || path.endsWith(".jsx") || path.endsWith(".tsx"))
                        visualChange = true;
        if (review !is null && review.type == JSONType.object)
            foreach (id; strings(*review, "evidence"))
                if (observedTaskImage(s, id)) visualEvidence = true;
        if (visualChange && !visualEvidence)
            problem("A changed UI needs review of the actual pixels and integration, not only source assertions or node counts. " ~ availableTaskEvidence(s));

        auto coverage = "coverage" in v.object;
        if (coverage is null || coverage.type != JSONType.array)
            problem("Assess coverage of the user's scope, not the plan's rows.");
        else
        {
            string[] listed;
            foreach (row; coverage.array)
            {
                const id = field(row, "request_id");
                if (id.length && !listed.canFind(id)) listed ~= id;
                const rowEvidence = strings(row, "evidence");
                if (!taskScopeIds(s).canFind(id) || !field(row, "outcome").length || !rowEvidence.length)
                {
                    problem("Each coverage row needs an original scope request_id, delivered outcome and real evidence.");
                    continue;
                }
                foreach (proof; rowEvidence)
                {
                    if (!successful(proof))
                    {
                        const trimmed = proof.strip;
                        const shown = trimmed.length > 90 ? trimmed[0 .. 90] ~ "…" : trimmed;
                        problem("Coverage evidence is absent, failed or only bookkeeping: `" ~ shown ~ "`. " ~
                            availableTaskEvidence(s));
                        continue;
                    }
                    auto m = citedMessage(s, proof);
                    if (evidenceKind(*m) == "edit" && s.contract.workspace.length)
                        foreach (p; observedTaskPaths(*m, s.contract.workspace))
                            if (!checkoutOwnsPath(s.contract.workspace, p))
                                problem("Delivery evidence belongs to another checkout. Bind the actual project; do not verify a copied shadow project.");
                    if (m.verificationCheck.length)
                    {
                        const key = m.toolCallId.length ? m.toolCallId : m.id;
                        auto p = key in proofs;
                        if (p is null || !(*p).startsWith("verify-current|"))
                            problem("The cited behavioral check is historical or stale.");
                    }
                }
            }
            foreach (id; taskScopeIds(s))
                if (!listed.canFind(id))
                    problem("Original user scope is missing from the delivery assessment: " ~ id);
        }

        import auroraopencode.executioncontrol : executionState;
        const execution = executionState(s);
        // Name the actual obstacle first. Reporting only the verification status
        // hid the failed invocation that kept that status open, so the model
        // retried the same assessment instead of repairing the check.
        if (execution.pendingChecks.length)
            return "Actual named failed checks remain unresolved, so the changed behavior stays unverified: " ~
                pendingCheckIds(execution.pendingChecks) ~
                ". Fix and rerun each recorded invocation, or record the corrected check with " ~
                "check_revisions; the request's Pending failed checks section carries the exact call and output.";
        if (s.verificationStatus == "required" || s.verificationStatus == "failed")
        {
            // Name the proof that is actually missing. Repeating the category
            // blind let a model rerun the receipt it already had forever.
            import auroraopencode.taskpolicy : verificationCoverage, requiredEvidence, satisfiesEvidence;
            const required = requiredEvidence(s);
            const coverageKinds = verificationCoverage(s);
            string[] missing;
            foreach (kind; required)
                if (!satisfiesEvidence(coverageKinds, [kind])) missing ~= kind;
            if (missing.length)
                return "The changed behavior still needs its relevant verification: no current passing check " ~
                    "establishes " ~ missing.join(", ") ~ ". Run verify on the current inputs; an earlier " ~
                    "receipt or a different category does not cover this change.";
            return "This deliverable has no current accepted check, and this request does not require one; " ~
                "answer from the evidence instead of claiming completion. If work changed, run verify on it.";
        }
        if (execution.actionMissing) return "The requested action is not established by inspection or bookkeeping. Deliver it or check the actual no-change outcome.";
        if (problems.length) return problems.join(" ");
        return "";
    }
    catch (Exception) { return "task requires valid structured arguments; preserved scope and evidence have not changed."; }
}

private void inheritTaskScope(ref ChatSession s, string[] references)
{
    foreach(id;references)if(!s.contract.referenceIds.canFind(id))s.contract.referenceIds~=id;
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
    foreach(id;references)inherit(id);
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
        if (!explicitlyNewTask(latestActualUserRequest(s)) && (role == "implementation" || role == "operation"))
            inheritTaskScope(s,strings(v,"references"));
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
    line("Source workspace: "~s.contract.workspace~"; observed by "~s.contract.workspaceEvidence~".\n"~availableTaskEvidence(s)~"\n");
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
    // Advisory detail must not crowd out source, user context or real failures.
    if (s.taskSteps.length) line("Current advisory plan " ~ s.contract.id ~ "; read_plan recovers full detail:\n");
    foreach (i, step; s.taskSteps)
    {
        line("Outcome [" ~ step.id ~ "] [" ~ step.status ~ "] " ~ step.text ~ "; done: " ~ step.done ~ "\n");
        foreach (plan; s.nestedPlans)
            if (nestedPlanParentIndex(plan,s.taskSteps)==i)
            {
                size_t done; foreach(child;plan.steps)if(child.status=="completed")++done;
                line("  Subplan parent_id=" ~ step.id ~ "; " ~ to!string(done) ~ "/" ~ to!string(plan.steps.length) ~ " detail steps recorded.\n");
                if(step.status=="in_progress")foreach(child;plan.steps)
                    line("  Detail [" ~ child.id ~ "] [" ~ child.status ~ "] " ~ child.text ~ "\n");
            }
    }
    foreach_reverse (saved; s.taskArchive)
    {
        ChatSession background; restoreActiveTaskState(background,saved);
        line("Background task (inactive; read_plan task_id=" ~ background.contract.id ~ "): " ~
            taskExcerpt(background.objective,480) ~ "\n");
        break;
    }
    return outp.data;
}
