module agent_rewrite_actor_contracts;
import auroraopencode.core;
import auroraopencode.conversationencode : sessionToJson;
import auroraopencode.conversationactor;
import auroraopencode.taskstate : taskCompletionValid;
import auroraopencode.tools : buildSystemPrompt, nativeOnlyToolDefinitions,executeTool;
import auroraopencode.taskpolicy : verificationScope;
import actorview : ActorTestView;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.conv : to;
import std.file : exists, mkdirRecurse, tempDir, readText, write;
import std.json : JSONValue;
import std.path : buildPath;
import std.process : environment;
import std.stdio : writeln;

int main()
{
    const base = environment.get("AURORA_CONTRACT_PROVIDER_BASE", ""); assert(base.length);
    foreach (mode; ["task", "goal", "restored", "planned", "recovery"])
    {
    const persistent=mode=="goal" || mode=="recovery";
    const workspace = buildPath(tempDir(),"aurora-rewrite-actor-"~mode~"-"~to!string(MonoTime.currTime.ticks));
    mkdirRecurse(workspace); setOpencodeStateDirectoryForTesting(buildPath(workspace,"state"));
    ChatSession initial; initial.id="rewrite-local-"~mode; initial.model="rewrite-"~mode;
    const shadow=buildPath(workspace,"shadow");
    if(mode=="restored")
    {
        mkdirRecurse(shadow);write(buildPath(workspace,"controller.py"),"VALUE = 41\n");
        ChatMessage user;user.id="original";user.role="user";user.content="Implement controller.py with VALUE=42 and verify its behavior.";
        ChatMessage source;source.id="source";source.parentId=user.id;source.role="tool";source.toolName="write";source.toolCallId="source-write";
        JSONValue args;args["filePath"]=buildPath(workspace,"controller.py");source.toolArgs=args.toString();source.content="Created the actual source.";
        ChatMessage locked;locked.id="locked";locked.parentId=source.id;locked.role="tool";locked.toolName="run";locked.toolCallId="locked-build";
        locked.failed=true;locked.toolArgs=`{"program":"dub","args":["build"]}`;locked.content="The running build output: Access is denied.";
        initial.messages=[user,source,locked];initial.activeLeafId=locked.id;
        initial.objective=initial.contract.requestedOutcome=user.content;initial.contract.id=initial.contract.startMessageId=user.id;
        initial.contract.intent=initial.contract.currentIntent="implementation";initial.contract.workspace=shadow;initial.contract.workspaceEvidence="late-scratch-write";
        initial.taskStatus="waiting_dependency";initial.turnStatus="completed";initial.verificationStatus="passed";
        initial.contract.dependency=`{"action":"dependency","kind":"constraint","reason":"The running output cannot be overwritten","evidence":["locked-build"],"independent_work_complete":true}`;
    }
    if (persistent) { initial.goal="Implement controller.py with VALUE=42 and verify its behavior."; initial.goalStatus="active"; }
    initial.taskSteps = [TaskStep("Provisional implementation step", "pending")];
    TaskWorkItem provisional; provisional.required=true; provisional.step=TaskStep("Provisional substep", "pending");
    initial.contract.workItems=[provisional];
    if(mode=="planned"){initial.taskSteps=null;initial.contract.workItems=null;}
    if(mode=="recovery")
    {
        write(buildPath(workspace,"controller.py"),"VALUE = 41\n");
        ChatMessage user;user.id="original-recovery";user.role="user";user.content=initial.goal;
        initial.messages=[user];initial.activeLeafId=user.id;
        initial.objective=initial.contract.requestedOutcome=user.content;
        initial.contract.id=initial.contract.startMessageId=user.id;initial.contract.scopeIds=[user.id];
        initial.contract.intent=initial.contract.currentIntent=initial.contract.purpose="implementation";
        initial.contract.contextRevision=1;initial.contract.workspace=workspace;initial.contract.workspaceEvidence="retained-source";
        initial.taskSteps=null;initial.contract.workItems=null;
        ChatMessage source;source.id="retained-source";source.parentId=user.id;source.role="tool";
        source.toolName="write";source.toolCallId=source.id;source.toolArgs=`{"filePath":"controller.py"}`;source.content="Created the existing partial implementation VALUE=41.";
        initial.messages~=source;initial.activeLeafId=source.id;
        JSONValue command;command["program"]=environment.get("AURORA_CONTRACT_PYTHON","python");
        command["args"]=JSONValue(["-B","-c","import runpy; assert runpy.run_path('controller.py')['VALUE'] == 41"]);
        JSONValue step;step["kind"]="tests";step["command"]=command;
        JSONValue recipe;recipe["inputs"]=JSONValue(["controller.py"]);recipe["steps"]=JSONValue([step]);
        const checked=executeTool(OpenCodeToolCall("retained-check","verify",recipe.toString()),workspace);
        assert(!checked.failed,checked.output);
        initial.verificationScope=verificationScope(workspace,1);
        ChatMessage proof;proof.id="retained-check";proof.parentId=source.id;proof.role="tool";proof.toolName="verify";
        proof.toolCallId=proof.id;proof.toolArgs=recipe.toString();proof.content=checked.output;
        proof.verificationCheck="verify:tests";proof.verificationScope=initial.verificationScope;
        initial.messages~=proof;
        ChatMessage summary;summary.id="retained-summary";summary.parentId=proof.id;summary.role="assistant";summary.finishReason="stop";
        summary.content="The first implementation is live and verified. VALUE=42 remains the next required outcome; the persistent goal stays open.";
        initial.messages~=summary;initial.activeLeafId=summary.id;
        initial.taskStatus="active";initial.turnStatus="interrupted";initial.verificationStatus="required";
    }
    ActorConfiguration c; c.baseUrl=base; c.apiKey="fixture"; c.workspace=mode=="restored"?shadow:workspace; c.quickTitle=false;
    c.recordTrace=true; c.request.toolsEnabled=true; c.request.contextLimit=64000; c.request.availableTools=nativeOnlyToolDefinitions();
    c.request.baseSystemPrompt=buildSystemPrompt(true,workspace,"win32","auto");
    auto actor=new ConversationActor(initial,c,null); auto view=new ActorTestView(initial,actor);
    scope(exit) actor.close();
    assert(actor.post(ActorCommand(ActorCommandKind.start,mode=="restored" || mode=="recovery"?"":"Implement controller.py with VALUE=42 and verify its behavior."))==ActorAdmission.accepted);
    const deadline=MonoTime.currTime+30.seconds; bool settled;
    while(MonoTime.currTime<deadline)
    {
        foreach(change;view.take()) assert(change.kind!=ActorChangeKind.fault,change.text);
        if(view.model.turnStatus=="completed"&&taskCompletionValid(view.model)){settled=true;break;}
        Thread.sleep(5.msecs);
    }
    if(!settled){write("rewrite-actor-"~mode~"-failed.json",sessionToJson(view.model).toString());actor.close();write("rewrite-actor-"~mode~"-trace.json",actor.recordedTrace());}
    assert(settled,"Local actor did not finish automatically: "~view.model.taskStatus~"/"~view.model.turnStatus);
    assert(view.model.taskStatus=="completed"&&view.model.verificationStatus=="passed"&&taskCompletionValid(view.model),
        "Actor finished without a current delivery assessment");
    assert(readText(buildPath(workspace,"controller.py"))=="VALUE = 42\n");
    assert(!view.model.queuedFollowUps.length&&!view.model.queuedGuidance.length);
    if (persistent) assert(view.model.goalStatus=="completed", "The persistent goal did not finish");
    if(mode=="restored")assert(!exists(buildPath(shadow,"controller.py")),"Restoration executed tools against the shadow source");
    if(mode=="recovery")
    {
        size_t summaries,failures;
        bool retained;
        write("rewrite-actor-recovery-observed.json",sessionToJson(view.model).toString());
        foreach(m;view.model.messages)
        {
            if(m.id=="retained-summary")
            {
                retained=true;
                assert(m.content==initial.messages[$-1].content && m.finishReason=="stop" &&
                    !m.toolCalls.length && !m.failed && !m.error.length,
                    "A new request modified the previously completed assistant answer");
            }
            if(m.role=="assistant" && !m.failed && !m.toolCalls.length && m.content.length)++summaries;
            if(m.toolCallId=="recovery-edit-failure" && m.failed)++failures;
        }
        assert(retained && summaries==2,"Unexpected retained/final summary count: "~to!string(summaries));
        assert(failures==1,"The state-driven fixture did not exercise actual native tool failure");
    }
    if(mode=="planned")
    {
        assert(view.model.taskSteps.length==2 && view.model.taskSteps[0].id=="implementation");
        assert(view.model.nestedPlans.length==1 && view.model.nestedPlans[0].parentId=="implementation");
        assert(view.model.nestedPlans[0].steps.length==2 && !view.model.nestedPlans[0].expanded);
        assert(view.model.taskSteps[0].status=="in_progress","Advisory plan status was rewritten to satisfy completion");
    }
    actor.close();
    write("rewrite-actor-"~mode~"-trace.json",actor.recordedTrace());
    write("rewrite-actor-"~mode~"-final.json",actor.finalSnapshot());
    writeln("PASS actual ",mode," actor + HTTP + native tools: provider 503, printed tool markup, failing behavior check, false final claim, correction, inline assessment, automatic finish");
    }
    return 0;
}
