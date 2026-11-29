module two_level_plan_contracts;

import auroraopencode.core;
import auroraopencode.taskmutation;
import auroraopencode.taskflow : incrementalPlan, planUpdateError;
import auroraopencode.taskstate : taskCompletionValid, taskStateContext;
import auroraopencode.toolsettlement;
import auroraopencode.opencode_client : OpenCodeEvent;
import auroraopencode.planmode : setStrictPlanSetting;
import auroraopencode.tools : nativeOnlyToolDefinitions;
import auroraopencode.requestpolicy;
import auroraopencode.contextpolicy : durableTaskPrompt;
import auroraopencode.turnpolicy;
import std.algorithm : canFind;
import std.array : replicate;
import std.conv : to;
import std.json : JSONValue, parseJSON;
import std.stdio : writeln;

size_t serial;
string update(ref ChatSession session,string arguments,string tool="update_plan")
{
    OpenCodeEvent e;e.toolName=tool;e.toolCallId="planning-"~to!string(++serial);e.text="Submitted plan update";
    const oldStatus=session.verificationStatus,oldScope=session.verificationScope;
    ToolResultPolicy policy;policy.nestedPlans=false; // Persisted pre-feature setting must not disable detail.
    auto result=settleToolResult(session,e,arguments,policy);
    assert(!result.message.failed,result.message.content);
    auto m=result.message;m.id=e.toolCallId;m.parentId=session.activeLeafId;
    session.activeLeafId=m.id;session.messages~=m;
    if(tool=="update_plan")applyTaskPlan(session,arguments);else applyTaskSubplan(session,arguments);
    advanceToolTaskState(session,result,e,arguments,oldStatus,oldScope);
    return result.message.content;
}

int main()
{
    setStrictPlanSetting(false);
    ChatSession s;s.id="two-level";s.objective="Deliver a complete chat program";
    s.contract.id=s.contract.startMessageId="request";s.contract.intent=s.contract.currentIntent=s.contract.purpose="implementation";
    s.taskStatus="active";s.verificationStatus="required";
    ChatMessage user;user.id="request";user.role="user";user.content=s.objective;s.messages=[user];s.activeLeafId=user.id;
    const main=`{"plan":[{"id":"sessions","step":"Sessions persist correctly","status":"completed","done":"A conversation survives restart"},{"id":"followups","step":"Follow-ups run reliably","status":"in_progress","done":"Queued work survives failures"},{"id":"delivery","step":"Integrated experience is verified","status":"pending"}]}`;
    const feedback=update(s,main);
    assert(feedback.canFind("[id: followups]"),"Ordinary tool feedback hid the stable IDs");
    const original=s.taskSteps.dup;
    const children=`{"parent_id":"followups","plan":[{"step":"Queue for the next whole turn","status":"completed"},{"step":"Recover provider/tool failures","status":"in_progress"},{"step":"Verify interrupted queue recovery","status":"pending"}]}`;
    const childFeedback=update(s,children);
    assert(s.taskSteps==original && s.nestedPlans.length==1 && s.nestedPlans[0].parentId=="followups");
    assert(childFeedback.canFind("parent_id: followups") && childFeedback.canFind(s.nestedPlans[0].steps[1].id));
    assert(s.nestedPlans[0].expanded && s.verificationStatus=="required" && !taskCompletionValid(s));
    const ids=[s.nestedPlans[0].steps[0].id,s.nestedPlans[0].steps[1].id,s.nestedPlans[0].steps[2].id];
    JSONValue patch;patch["parent_id"]="followups";
    patch["plan"]=parseJSON(`[{"id":"`~ids[1]~`","status":"completed"}]`);
    update(s,patch.toString());
    assert(s.nestedPlans[0].steps.length==3 && s.nestedPlans[0].steps[0].id==ids[0] && s.nestedPlans[0].steps[2].id==ids[2],
        "A detail patch replaced sibling work");
    update(s,`{"plan":[{"id":"followups","step":"Queued follow-ups recover reliably"}]}`);
    assert(s.taskSteps.length==3 && s.taskSteps[0].status=="completed" && s.taskSteps[1].id=="followups");
    assert(s.nestedPlans[0].parentId=="followups","Renaming detached the subplan");
    update(s,`{"plan_mode":"full","plan":[{"id":"followups","step":"Queued follow-ups recover reliably","status":"in_progress"},{"id":"delivery","step":"Integrated experience is verified","status":"pending"},{"id":"sessions","step":"Sessions persist correctly","status":"completed"}]}`);
    assert(s.taskSteps[0].id=="followups" && s.nestedPlans[0].parentStep==1 && s.nestedPlans[0].parentId=="followups",
        "Reordering changed subplan ownership");
    auto stored=parseJSON(activeTaskStateJson(s));stored["nestedPlans"][0]["parentStep"]=3;
    ChatSession restored;restoreActiveTaskState(restored,stored.toString());
    assert(restored.nestedPlans[0].parentStep==1 && restored.nestedPlans[0].steps[1].id==ids[1],
        "A stale row-number cache overrode the saved parent ID");
    patch["plan"]=parseJSON(`[{"id":"`~ids[2]~`","status":"completed"}]`);
    update(s,patch.toString(),"update_subplan");
    assert(!s.nestedPlans[0].expanded && s.nestedPlans[0].steps.length==3 && s.taskSteps[0].status=="in_progress",
        "Completing child checkboxes completed the user outcome or discarded history");
    assert(s.taskStatus!="completed" && s.verificationStatus=="required");
    const historyCount=s.planHistory.length;
    update(s,patch.toString());assert(s.planHistory.length==historyCount,"An unchanged patch created another revision");
    assert(s.planHistory[1].nestedPlans[0].steps[1].status=="in_progress","Later detail updates mutated older revisions");
    assert(durableTaskPrompt(s,true).canFind("Subplan parent_id=followups"),"Context restoration lost the child ownership");
    patch["plan"]=parseJSON(`[{"id":"`~ids[2]~`","status":"in_progress"}]`);
    update(s,patch.toString());
    assert(s.nestedPlans[0].expanded,"Reopened active detail stayed hidden as completed");
    s.nestedPlans[0].expanded=false;update(s,patch.toString());
    assert(!s.nestedPlans[0].expanded,"Ordinary progress overrode the user's collapsed detail view");

    ChatSession legacy;
    restoreActiveTaskState(legacy,`{"objective":"Legacy plan","taskSteps":[{"text":"First outcome","status":"completed"},{"text":"Second outcome","status":"in_progress"}],"nestedPlans":[{"parentStep":2,"steps":[{"text":"Original detail","status":"pending"}]}]}`);
    assert(legacy.taskSteps[0].id.length && legacy.nestedPlans[0].parentId==legacy.taskSteps[1].id);
    ChatSession again;restoreActiveTaskState(again,activeTaskStateJson(legacy));
    assert(again.taskSteps==legacy.taskSteps && again.nestedPlans[0].parentId==legacy.nestedPlans[0].parentId &&
        again.nestedPlans[0].steps[0].id==legacy.nestedPlans[0].steps[0].id,"Legacy IDs changed across reloads");

    RequestPolicy request;request.toolsEnabled=true;request.nestedPlans=false;request.availableTools=nativeOnlyToolDefinitions();
    const prepared=prepareAgentRequest(s,request);
    bool schema,aliasTool;
    foreach(tool;prepared.tools)
    {
        if(tool.name=="update_plan")
        {
            const parameters=parseJSON(tool.parametersJson);
            schema="parent_id" in parameters["properties"].object && "id" in parameters["properties"]["plan"]["items"]["properties"].object;
        }
        if(tool.name=="update_subplan")aliasTool=true;
    }
    assert(schema && aliasTool,"The default/legacy setting hid native two-level planning");
    assert(incrementalPlan(parseJSON(`{}`)),"Default updates still replace the main plan");
    ChatSession mixed;
    applyTaskPlan(mixed,`{"plan":[{"step":"Generated identity","status":"pending"},{"id":"explicit","step":"Explicit identity","status":"pending"}]}`);
    assert(mixed.taskSteps.length==2 && mixed.taskSteps[0].id.length && mixed.taskSteps[1].id=="explicit",
        "Mixed generated and explicit IDs could not be merged");
    assert(planUpdateError(s,`{"plan_mode":"full","plan":[{"id":"same","step":"A","status":"pending"},{"id":"same","step":"B","status":"pending"}]}`,s.taskSteps).length,
        "A full snapshot accepted ambiguous duplicate identities");
    auto crowded=s;
    ChatMessage context;context.id="retained-context";context.role="user";context.content="Keep the existing settings and verification evidence.";
    context.parentId=crowded.activeLeafId;crowded.messages=crowded.messages.dup~context;crowded.activeLeafId=context.id;
    crowded.contract.referenceIds=[context.id];
    crowded.contract.dependency=`{"kind":"external","reason":"Independent work remains possible"}`;
    crowded.taskSteps=[TaskStep("Long advisory detail ".replicate(200),"in_progress","large")];
    const bounded=taskStateContext(crowded,3000);
    assert(bounded.canFind(context.content) && bounded.canFind("Checks: required") && bounded.canFind("Recorded dependency"),
        "Planning detail displaced authoritative user context or verification/recovery state");
    assert(planReplacementError(s,`{"parent_id":"missing","plan":[]}`).length,"Unknown parent metadata was silently accepted");
    assert(planUpdateError(s,`{"plan":[{"id":"not-an-outcome","status":"completed"}]}`,s.taskSteps).length,
        "An unknown row ID was silently discarded");
    ChatSession reply;ChatMessage question;question.id="hello";question.role="user";question.content="Say hello.";
    ChatMessage answer;answer.id="hello-answer";answer.parentId=question.id;answer.role="assistant";answer.content="Hello.";
    reply.messages=[question,answer];reply.activeLeafId=answer.id;TurnPolicy turn;turn.toolsEnabled=true;
    assert(decideTurn(reply,turn).action==TurnAction.settle,"A small reply acquired a planning prerequisite");
    writeln("PASS stable main outcomes, ID-owned subplans, merge updates, rename/reorder/reload, legacy migration, immutable history, default tool availability and advisory completion");
    return 0;
}
