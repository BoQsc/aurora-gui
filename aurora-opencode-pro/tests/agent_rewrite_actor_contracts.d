module agent_rewrite_actor_contracts;
import auroraopencode.core;
import auroraopencode.conversationencode : sessionToJson;
import auroraopencode.conversationactor;
import auroraopencode.taskstate : taskCompletionValid;
import auroraopencode.tools : buildSystemPrompt, nativeOnlyToolDefinitions;
import actorview : ActorTestView;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.conv : to;
import std.file : mkdirRecurse, tempDir, readText, write;
import std.path : buildPath;
import std.process : environment;
import std.stdio : writeln;

int main()
{
    const base = environment.get("AURORA_CONTRACT_PROVIDER_BASE", ""); assert(base.length);
    foreach (persistent; [false, true])
    {
    const mode = persistent ? "goal" : "task";
    const workspace = buildPath(tempDir(),"aurora-rewrite-actor-"~mode~"-"~to!string(MonoTime.currTime.ticks));
    mkdirRecurse(workspace); setOpencodeStateDirectoryForTesting(buildPath(workspace,"state"));
    ChatSession initial; initial.id="rewrite-local-"~mode; initial.model="rewrite-"~mode;
    if (persistent) { initial.goal="Implement controller.py with VALUE=42 and verify its behavior."; initial.goalStatus="active"; }
    initial.taskSteps = [TaskStep("Provisional implementation step", "pending")];
    TaskWorkItem provisional; provisional.required=true; provisional.step=TaskStep("Provisional substep", "pending");
    initial.contract.workItems=[provisional];
    ActorConfiguration c; c.baseUrl=base; c.apiKey="fixture"; c.workspace=workspace; c.quickTitle=false;
    c.recordTrace=true; c.request.toolsEnabled=true; c.request.contextLimit=64000; c.request.availableTools=nativeOnlyToolDefinitions();
    c.request.baseSystemPrompt=buildSystemPrompt(true,workspace,"win32","auto");
    auto actor=new ConversationActor(initial,c,null); auto view=new ActorTestView(initial,actor);
    scope(exit) actor.close();
    assert(actor.post(ActorCommand(ActorCommandKind.start,"Implement controller.py with VALUE=42 and verify its behavior."))==ActorAdmission.accepted);
    const deadline=MonoTime.currTime+30.seconds; bool settled;
    while(MonoTime.currTime<deadline)
    {
        foreach(change;view.take()) assert(change.kind!=ActorChangeKind.fault,change.text);
        if(view.model.turnStatus=="completed"){settled=true;break;}
        Thread.sleep(5.msecs);
    }
    if(!settled){write("rewrite-actor-"~mode~"-failed.json",sessionToJson(view.model).toString());actor.close();write("rewrite-actor-"~mode~"-trace.json",actor.recordedTrace());}
    assert(settled,"Local actor did not finish automatically: "~view.model.taskStatus~"/"~view.model.turnStatus);
    assert(view.model.taskStatus=="completed"&&view.model.verificationStatus=="passed"&&taskCompletionValid(view.model),
        "Actor finished without a current delivery assessment");
    assert(readText(buildPath(workspace,"controller.py"))=="VALUE = 42\n");
    assert(!view.model.queuedFollowUps.length&&!view.model.queuedGuidance.length);
    if (persistent) assert(view.model.goalStatus=="completed", "The persistent goal did not finish");
    actor.close();
    write("rewrite-actor-"~mode~"-trace.json",actor.recordedTrace());
    write("rewrite-actor-"~mode~"-final.json",actor.finalSnapshot());
    writeln("PASS actual ",mode," actor + HTTP + native tools: provider 503, printed tool markup, failing behavior check, false final claim, correction, inline assessment, automatic finish");
    }
    return 0;
}
