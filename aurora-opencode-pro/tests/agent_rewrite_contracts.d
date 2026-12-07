module agent_rewrite_contracts;

import auroraopencode.core;
import auroraopencode.taskflow;
import auroraopencode.taskstate;
import auroraopencode.checkout : canonicalPath;
import auroraopencode.taskmutation : applyTaskPlan;
import auroraopencode.toolsettlement;
import auroraopencode.taskpolicy : verificationScope, taskWorkspace;
import auroraopencode.turnpolicy;
import auroraopencode.requestpolicy;
import auroraopencode.requestbuilder : projectRequestMessages;
import auroraopencode.contextpolicy : durableTaskPrompt;
import auroraopencode.planprogress : planProgressGuidance;
import auroraopencode.planmode : setStrictPlanSetting;
import auroraopencode.agentloop : recoverAgent;
import auroraopencode.opencode_client : OpenCodeEvent;
import auroraopencode.verificationrecipe : runVerificationRecipe, VerificationRun;
import auroraopencode.conversationcodec : decodeSessionMetadata, decodeMessages;
import auroraopencode.conversationencode : sessionToJson;
import auroraopencode.systemprompt : renderSystemPrompt, SystemPromptContext;
import std.algorithm : canFind;
import std.array : join, replicate;
import std.conv : to;
import std.file : mkdirRecurse, write, readText, tempDir;
import core.time : MonoTime;
import std.json : JSONValue, parseJSON;
import std.path : absolutePath, buildPath;
import std.stdio : writeln;
import std.string : startsWith, toLower, replace;

string workspace, shadow;
size_t operations;
void append(ref ChatSession s, ChatMessage m)
{
    if (!m.id.length) m.id = "replay-" ~ to!string(++operations);
    m.parentId = s.activeLeafId; s.activeLeafId = m.id; s.messages ~= m;
}
void add(ref ChatSession s, string role, string text, string id = "", bool internal = false)
{
    ChatMessage m; m.id = id; m.role = role; m.content = text; m.internal = internal;
    append(s, m);
    if (role == "user" && !internal) acceptTaskRequest(s, text, s.activeLeafId);
}
ToolSettlement result(ref ChatSession s, string tool, string arguments, string output = "Observed", bool failed = false,
    string check = "", string checkedWorkspace = "")
{
    OpenCodeEvent e; e.toolName = tool; e.toolCallId = "call-" ~ to!string(++operations); e.text = output; e.toolFailed = failed;
    e.verificationCheck = check; e.verificationPassed = check.length && !failed; e.verificationExitCode = failed ? 1 : 0;
    e.verificationWorkspace = checkedWorkspace.length ? checkedWorkspace : workspace;
    auto p = ToolResultPolicy(false, workspace, e.verificationWorkspace, "now", 1);
    const status = s.verificationStatus, scope_ = s.verificationScope;
    auto settled = settleToolResult(s, e, arguments, p);
    append(s, settled.message);
    if (!settled.message.failed && tool == "update_plan") applyTaskPlan(s, arguments);
    advanceToolTaskState(s, settled, e, arguments, status, scope_);
    return settled;
}
JSONValue completion(const ref ChatSession s, string proof)
{
    JSONValue v; v["action"] = "complete"; v["summary"] = "The requested deliverable is implemented and checked.";
    v["remaining"] = JSONValue(string[].init);
    auto coverage = JSONValue.emptyArray;
    foreach (id; taskScopeIds(s))
    {
        JSONValue row; row["request_id"] = id; row["outcome"] = "Requested behavior is delivered on the actual path.";
        row["evidence"] = JSONValue([proof]); coverage.array ~= row;
    }
    v["coverage"] = coverage;
    JSONValue review; review["assessment"] = "Existing entry points and behavior were reused; the delivered change adds no duplicate command surface.";
    review["evidence"] = JSONValue([proof]); review["findings"] = JSONValue(string[].init); v["review"] = review;
    return v;
}
TurnPolicy turn() { TurnPolicy p; p.toolsEnabled = true; return p; }
ChatSession project()
{
    ChatSession s; s.id = "agent-rewrite";
    add(s, "user", "Revise the Lite program so the requested workflows are complete.", "project");
    s.contract.workspace = workspace; s.verificationScope = verificationScope(workspace, 1);
    return s;
}
string check(ref ChatSession s)
{
    const args = `{"inputs":["controller.d"],"steps":[{"kind":"tests","command":{"program":"fixture-behavior"}}]}`;
    const checked = runVerificationRecipe(args, workspace, (JSONValue) {
        return VerificationRun("Actual fixture bytes and required behavior checked", readText(buildPath(workspace,"controller.d")) != "correct behavior", false);
    });
    assert(checked.passed, checked.output);
    auto settled = result(s, "verify", args, checked.output, false, checked.check);
    assert(settled.acceptedVerification, settled.message.content);
    return settled.message.toolCallId;
}

int main(string[] args)
{
    setStrictPlanSetting(false);
    workspace = absolutePath("actual-project"); shadow = absolutePath("shadow-project");
    mkdirRecurse(workspace); mkdirRecurse(shadow);
    mkdirRecurse(buildPath(workspace,".git")); mkdirRecurse(buildPath(shadow,".git"));
    write(buildPath(workspace,"controller.d"), "correct behavior"); write(buildPath(shadow,"controller.d"), "correct behavior");
    auto s = project();
    result(s, "write", `{"filePath":"` ~ buildPath(workspace,"controller.d").replace(`\`,`\\`) ~ `","content":"correct behavior"}`);
    assert(s.contract.workspace.toLower==workspace.toLower,"A plain-project source file became the workspace directory");
    const plainRoot=buildPath(tempDir(),"aurora-rewrite-plain-"~to!string(MonoTime.currTime.ticks));
    mkdirRecurse(plainRoot);write(buildPath(plainRoot,"controller.d"),"correct behavior");
    auto plain=project();JSONValue plainArgs;plainArgs["filePath"]=buildPath(plainRoot,"controller.d");
    result(plain,"write",plainArgs.toString());
    assert(plain.contract.workspace==canonicalPath(plainRoot),"A non-repository file became the working directory");
    const checked = check(s);
    assert(s.verificationStatus == "passed" && s.taskStatus != "completed", "A passing checker completed the task");
    result(s, "update_plan", `{"plan":[{"step":"Invented subset","status":"completed"}]}`);
    assert(s.taskStatus != "completed" && !taskCompletionValid(s), "Checklist rows became delivery authority");
    add(s, "assistant", "All interaction and depth completeness is implemented. Some required behaviors remain missing.");
    auto decision = decideTurn(s, turn());
    assert(decision.continues() && decision.operationRequired, "A false completion settled or returned to summary generation");
    auto rejected = completion(s, checked); rejected["remaining"] = JSONValue(["Per-message copy and reasoning display are missing"]);
    assert(result(s,"task",rejected.toString()).message.failed, "Partial delivery was accepted as complete");
    rejected = completion(s, checked); rejected["review"]["findings"] = JSONValue(["Permanent settings panels are duplicated"]);
    assert(result(s,"task",rejected.toString()).message.failed, "Failed design review was overridden by passing tests");
    foreach (name;["update_subplan","request_input","retire_images","goal_complete"])
    {
        ChatMessage metadata;metadata.role="tool";metadata.toolName=name;metadata.content="Control metadata";
        metadata.toolCallId="bookkeeping-"~name;append(s,metadata);
        assert(taskControlError(s,completion(s,metadata.toolCallId).toString()).length,
            "Control metadata became outcome/review evidence: "~name);
    }
    auto accepted = completion(s, checked);
    assert(!result(s,"task",accepted.toString()).message.failed && taskCompletionValid(s));
    add(s,"assistant","The requested change is complete and verified.");
    assert(decideTurn(s,turn()).action == TurnAction.settle, "Verified delivery needed Continue or another round");
    result(s,"read",`{"filePath":"controller.d"}`);
    assert(taskCompletionValid(s), "An unchanged observation discarded the completed assessment");
    check(s);
    assert(taskCompletionValid(s), "An identical corroborating check demanded another delivery review");
    result(s,"edit",`{"filePath":"controller.d"}`);
    assert(!taskCompletionValid(s), "A later mutation retained completion");

    auto side=project();
    JSONValue sourceArgs;sourceArgs["filePath"]=buildPath(workspace,"controller.d");
    result(side,"write",sourceArgs.toString());
    add(side,"user","Define polymorphism.","side-reply");
    assert(!result(side,"task",`{"action":"scope","request_id":"side-reply","intent":"reply"}`).message.failed);
    side.contract.contextRevision=0;side.contract.workspace=shadow;side.contract.workspaceEvidence="legacy-scratch";
    assert(initializeLegacyTask(side) && side.contract.currentIntent=="clarification" && side.verificationStatus=="required",
        "Restoration erased the current reply boundary or the parent check obligation");
    add(side,"assistant","Polymorphism allows one interface to have different implementations.");
    assert(decideTurn(side,turn()).action==TurnAction.settle,"A repaired parent source forced edits during an explicitly interpreted reply");

    auto inlineRejected=project();
    auto inlineArgs=parseJSON(`{"inputs":["controller.d"],"steps":[{"kind":"tests","command":{"program":"fixture-behavior"}}]}`);
    inlineArgs["delivery"]=completion(inlineRejected,"$check");
    inlineArgs["delivery"]["remaining"]=JSONValue(["Required behavior is missing"]);
    const inlineCheck=runVerificationRecipe(inlineArgs.toString(),workspace,(JSONValue){return VerificationRun("Behavior passed",0,false);});
    const inlineResult=result(inlineRejected,"verify",inlineArgs.toString(),inlineCheck.output,false,inlineCheck.check);
    assert(inlineRejected.verificationStatus=="passed" && !taskCompletionValid(inlineRejected), "Rejected assessment discarded a real check or completed missing work");
    assert(inlineRejected.messages[$-1].content.canFind("Delivery assessment remains open:"), "Rejected inline delivery was silent");

    auto pixels=project();
    ChatMessage imageTool;imageTool.role="tool";imageTool.toolName="view_image";imageTool.toolCallId="observed-render";
    imageTool.content="Native image observation";append(pixels,imageTool);
    ChatMessage imageMessage;imageMessage.role="user";imageMessage.internal=true;imageMessage.content="Native image parts";
    ChatImageAttachment picture;picture.blob="native-pixel-blob";picture.sourcePath=buildPath(workspace,"actual-render.png");
    imageMessage.images=[picture];append(pixels,imageMessage);
    assert(observedTaskImage(pixels,pixels.activeLeafId~":1") && observedTaskImage(pixels,pixels.activeLeafId) &&
        observedTaskImage(pixels,"native-pixel-blob") && observedTaskImage(pixels,"actual-render.png"),
        "Native image labels/artifact aliases could not resolve their actual tool owner");
    pixels.messages[$-2].failed=true;
    assert(!observedTaskImage(pixels,pixels.activeLeafId~":1"),"A failed image tool established visual evidence");

    import auroraopencode.outputrecovery:answerReplayed;
    auto repeated=project();
    const summary="The requested interaction and workflow changes are complete, verified and ready. ".replicate(9);
    add(repeated,"assistant",summary);
    add(repeated,"user","Agent output recovery: attempt=1 cause=delivery_assessment","",true);
    result(repeated,"task",`{"action":"complete"}`);
    add(repeated,"assistant",summary);
    assert(answerReplayed(repeated),"Failed bookkeeping erased the no-progress duplicate interval");
    const projectedRepeat=projectRequestMessages(repeated);
    size_t deliveredCopies;foreach(m;projectedRepeat)if(m.content==summary)++deliveredCopies;
    assert(deliveredCopies==1,"Provider projection replayed a rejected delivery summary across bookkeeping");

    ChatSession reviewRequest;
    add(reviewRequest,"user","I would like a review of the existing code.","review-request");
    assert(taskMeaningNeeded(reviewRequest), "Indicative wording bypassed semantic interpretation");
    assert(!result(reviewRequest,"task",`{"action":"scope","request_id":"review-request","intent":"research"}`).message.failed);
    assert(!taskCompletionNeeded(reviewRequest), "A review request acquired implementation delivery requirements");

    // A discussion explains the concepts without replacing project ownership.
    auto follow = project(); const original = follow.contract.id;
    add(follow,"user","What are interaction completeness and depth completeness?","question");
    add(follow,"assistant","Interaction completeness covers the command surface. Depth completeness covers end-to-end workflows.","discussion");
    follow.messages[$-1].taskStateJson = activeTaskStateJson(follow);
    add(follow,"user","Let's do interaction completeness and depth completeness","adoption");
    assert(follow.contract.id == original && taskScopeIds(follow).canFind("project"), "An ambiguous follow-up archived the project");
    assert(taskMeaningNeeded(follow) && decideTurn(follow,turn()).continues() && decideTurn(follow,turn()).operationRequired,
        "A fallback keyword label settled an un-interpreted project follow-up");
    const scoped = `{"action":"scope","request_id":"adoption","intent":"implementation","references":["discussion"]}`;
    assert(!result(follow,"task",scoped).message.failed && follow.contract.currentIntent == "implementation");
    assert(taskScopeIds(follow).canFind("adoption") && follow.contract.referenceIds.canFind("discussion"));
    auto stalled=project();
    add(stalled,"user","Let's do interaction completeness and depth completeness","pending-meaning");
    foreach (attempt;0..4)
    {
        const retry=decideTurn(stalled,turn());
        if(attempt>=2) assert(retry.recoveryDelayMs>0,"Unchanged semantic recovery entered an immediate spin");
        add(stalled,"user",retry.guidance,"",true);
        add(stalled,"assistant","Here is the same explanation again.");
    }
    assert(projectRequestMessages(stalled).length<stalled.messages.length &&
        taskStateContext(stalled).canFind("Current recovery"),"Recovery stacked historical policies or lost the pending diagnosis");
    auto narrowed = completion(follow, checked); narrowed["coverage"].array = narrowed["coverage"].array[1..$];
    assert(taskControlError(follow,narrowed.toString()).length, "Delivery silently removed the original request");
    add(follow,"user","Only explain the findings; do not edit files.","readonly");
    assert(taskControlError(follow,`{"action":"scope","request_id":"readonly","intent":"implementation"}`).length,
        "Semantic interpretation bypassed an explicit read-only boundary");

    auto bound = project(); bound.contract.workspace = shadow; bound.verificationScope = verificationScope(shadow,1);
    const readArgs = `{"filePath":"` ~ buildPath(workspace,"controller.d").replace(`\`,`\\`) ~ `"}`;
    const read = result(bound,"read",readArgs);
    JSONValue bind; bind["action"]="scope"; bind["request_id"]="project"; bind["intent"]="implementation";
    bind["workspace"]=workspace; bind["workspace_evidence"]=read.message.toolCallId;
    assert(!result(bound,"task",bind.toString()).message.failed && taskWorkspace(bound,shadow).toLower==workspace.toLower,
        "The actual observed project could not be bound without copying it");
    add(bound,"user","Why was source copied into "~shadow~"?","shadow-question");
    assert(canonicalPath(taskWorkspace(bound,shadow))==canonicalPath(workspace),"A discussed shadow folder displaced the actual observed source");
    bound.verificationScope=verificationScope(workspace,1);
    const wrong = result(bound,"verify",`{}`,"Copied checks passed",false,"verify:tests",shadow);
    assert(!wrong.acceptedVerification, "A shadow checkout receipt verified the actual deliverable");

    auto dependent = project();
    add(dependent,"user","Never close the live host.","constraint");
    const observed = result(dependent,"read",readArgs,"This component is compiled into the running host.");
    JSONValue dependency; dependency["action"]="dependency"; dependency["kind"]="constraint";
    dependency["reason"]="The remaining host replacement conflicts with the no-close constraint; the alternate reload path was inspected.";
    dependency["constraint_ids"]=JSONValue(["constraint"]);dependency["evidence"]=JSONValue([observed.message.toolCallId]);
    dependency["independent_work_complete"]=true;
    assert(!result(dependent,"task",dependency.toString()).message.failed);
    const wait=decideTurn(dependent,turn());
    assert(wait.action==TurnAction.waitInput && wait.taskStatus=="waiting_dependency" && dependent.taskStatus!="completed",
        "A genuine constraint was rejected, completed or turned into repeated activity");
    add(dependent,"user","Use the supported live reload route instead.","new-route");
    assert(taskConstraintPending(dependent),"A new message silently erased the recorded dependency");
    assert(!result(dependent,"task",`{"action":"scope","request_id":"new-route","intent":"implementation"}`).message.failed);
    assert(!taskConstraintPending(dependent),"A new user route could not resume the preserved work");

    auto external=project(); const failed=result(external,"read",readArgs,"Temporary filesystem failure",true);
    dependency["kind"]="external"; dependency["evidence"]=JSONValue([failed.message.toolCallId]);
    assert(!result(external,"task",dependency.toString()).message.failed);
    const settled=decideTurn(external,turn());
    assert(settled.action==TurnAction.waitInput&&settled.taskStatus=="waiting_dependency"&&!settled.continues(),
        "A recorded external dependency re-opened the turn instead of settling");
    assert(settled.status.length,"The settled dependency lost its visible blocker");
    foreach(_;0..4)
    {
        const again=decideTurn(external,turn());
        assert(again.action==TurnAction.waitInput&&!again.guidance.length,
            "A recorded external dependency kept generating repeated answer turns");
    }
    result(external,"read",readArgs,"Recovered source");
    assert(!taskExternalDependency(external).length,"A recovered dependency remained stuck");

    auto projection=project();
    foreach(i;0..20) add(projection,"user","Execution recovery: obsolete policy "~to!string(i),"",true);
    add(projection,"assistant","Current factual result");
    const saved=projection.messages.dup; const wire=projectRequestMessages(projection);
    foreach(m;wire)assert(!m.content.canFind("obsolete policy"));
    assert(projection.messages==saved && !planProgressGuidance(projection).length,"Removing policy replay changed history or retained plan nagging");
    RequestPolicy rp;rp.toolsEnabled=true;rp.availableTools=[taskToolDefinition()];rp.baseSystemPrompt="Stable policy";
    const prepared=prepareAgentRequest(s,rp);
    assert(!prepared.operationDispatch && prepared.tools.length==1,"Normal tool-result reasoning forced an operation or hid task capabilities");
    foreach(i;0..16) assert(!recoverAgent(projection,"unfinished_outcome",i).guidance.canFind("Take one concrete action"));
    ChatSession restored;const encoded=sessionToJson(follow);decodeSessionMetadata(encoded,restored);decodeMessages(encoded["messages"],restored);
    assert(restored.contract.scopeIds==follow.contract.scopeIds&&restored.contract.referenceIds==follow.contract.referenceIds);
    SystemPromptContext pc;pc.nativeOnly=true; const prompt=renderSystemPrompt(pc);
    assert(!prompt.canFind("Keep the plan current") && !prompt.canFind("Take one concrete action"));
    writeln("PROMPT_BYTES ",prompt.length);

    if(args.length==2)
    {
        const record=parseJSON(readText(args[1]));ChatSession actual;
        decodeSessionMetadata(record,actual);decodeMessages(record["messages"],actual);
        size_t finalIndex=actual.messages.length;
        foreach(i,m;actual.messages)if(m.id=="m639315638396492939-229"){finalIndex=i;break;}
        assert(finalIndex<actual.messages.length,"Exact saved failure is missing");
        for(auto i=finalIndex+1;i>0;){const ref m=actual.messages[--i];if(m.taskStateJson.length){restoreActiveTaskState(actual,m.taskStateJson);break;}}
        actual.messages=actual.messages[0..finalIndex+1];actual.activeLeafId=actual.messages[$-1].id;
        const bad=decideTurn(actual,turn());
        assert(bad.continues()&&bad.operationRequired,"The exact false-completeness reply was still accepted");
        assert(initializeLegacyTask(actual),"Saved contracts did not reconcile through production restoration");
        assert(taskScopeIds(actual).canFind("m639315500305837075-800"),"Exact replay lost the original resolve-all-problems request");
        auto partial=completion(actual,"m639315638332332502-225");
        partial["remaining"]=JSONValue(["Per-message Copy", "Jump to latest", "Reasoning display"]);
        assert(taskControlError(actual,partial.toString()).length,"Exact omitted workflows became completion");
        writeln("PASS EXACT_REPLAY final=m639315638396492939-229 user_scope=",taskScopeIds(actual).join(",")," false_completion=rejected remaining_action_required=true");
        ChatSession latest;decodeMessages(record["messages"],latest);
        latest.activeLeafId=latest.messages[$-1].id;
        foreach_reverse(m;latest.messages)if(m.taskStateJson.length){restoreActiveTaskState(latest,m.taskStateJson);break;}
        const before=latest.messages.dup;
        assert(initializeLegacyTask(latest),"The actual stopped continuation did not migrate");
        assert(taskScopeIds(latest).canFind("m639315500305837075-800"));
        assert(!latest.contract.dependency.length && latest.contract.recoveryPending && latest.taskStatus=="active",
            "A failed in-place build still parked all implementation work");
        assert(!latest.contract.workspace.toLower.canFind("sandbox") && latest.verificationStatus=="required",
            "Copied sandbox proof still verified the actual source");
        assert(observedTaskImage(latest,"m639315707444129104-53:1") &&
            observedTaskImage(latest,"m639315707444129104-53") &&
            observedTaskImage(latest,"call_d9e50e956a9f4b819fea2dec"),"The native image tool/attachment pair was lost");
        assert(!observedTaskImage(latest,"unobserved-render.png"),"A filename became invented visual evidence");
        assert(latest.messages==before && !initializeLegacyTask(latest),"Migration changed history or was not idempotent");
        auto recoveredWire=prepareAgentRequest(latest,rp);
        assert(recoveredWire.messages[$-1].content.canFind("call_d9e50e956a9f4b819fea2dec"),"Available visual proof was not grounded in the current request");
        writeln("PASS LATEST_CONTINUATION native migration; original scope; actual source; observed image references; recoverable lock reopened; no synthetic scope call or history mutation");

    }
    writeln("PASS agent rewrite: scope, delivery, review, actual workspace, constraints, retries, projection and persistence");
    return 0;
}
