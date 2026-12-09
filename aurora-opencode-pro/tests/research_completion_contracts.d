module research_completion_contracts;

import auroraopencode.core;
import auroraopencode.events : OpenCodeEvent;
import auroraopencode.conversationencode : sessionToJson;
import auroraopencode.tools : executeTool, ToolExecution;
import auroraopencode.toolsettlement : ToolResultPolicy, settleToolResult, advanceToolTaskState;
import auroraopencode.taskflow : acceptTaskRequest, initializeLegacyTask, turnHasArtifactEdit;
import auroraopencode.turnpolicy : TurnPolicy, TurnAction, decideTurn, settleDeliveredTurn;
import auroraopencode.executioncontrol : executionState, executionShouldContinue;
import auroraopencode.workspaceeffects;
import auroraopencode.conversationcodec : decodeSessionMetadata, decodeMessages;
import std.file : mkdirRecurse, write, readText, tempDir;
import std.stdio : File, writeln;
import std.path : buildPath;
import std.json : JSONValue, parseJSON;
import std.conv : to;
import std.process : environment;
import std.uuid : randomUUID;

private size_t assertions;
void check(bool condition, string message) { ++assertions; assert(condition, message); }
void add(ref ChatSession s, ChatMessage m)
{
    m.id = "m" ~ to!string(s.messages.length); m.parentId = s.activeLeafId;
    s.activeLeafId = m.id; s.messages ~= m;
}
void note(ref ChatSession s, string role, string text, bool internal = false)
{
    ChatMessage m; m.role=role; m.content=text; m.internal=internal;
    if(role=="assistant")m.finishReason="stop";
    add(s,m);
    if(role=="user"&&!internal)acceptTaskRequest(s,text,s.activeLeafId);
}
ChatSession task(string request, string workspace)
{
    ChatSession s;s.id="research-completion";note(s,"user",request);
    s.contract.workspace=workspace;s.verificationScope=workspace~"|1";
    return s;
}
TurnPolicy policy() { TurnPolicy p;p.toolsEnabled=true;return p; }
void receipt(ref ChatSession s, ToolExecution result, string args, string workspace)
{
    OpenCodeEvent e;e.toolName="run";e.toolCallId="read-helper";e.text=result.output;
    e.toolFailed=result.failed;e.workspaceChanged=!result.workspaceUnchanged;
    e.workspaceEffect=result.workspaceEffect;
    ToolResultPolicy p;p.workspace=p.verificationWorkspace=workspace;
    const priorStatus=s.verificationStatus,priorScope=s.verificationScope;
    auto settled=settleToolResult(s,e,args,p);
    add(s,settled.message);
    advanceToolTaskState(s,settled,e,args,priorStatus,priorScope);
}

int main()
{
    const root=buildPath(tempDir(),"aurora-research-completion-"~randomUUID().toString());
    const small=buildPath(root,"small"),large=buildPath(root,"large");
    mkdirRecurse(small);mkdirRecurse(large);setOpencodeStateDirectoryForTesting(buildPath(root,"state"));
    write(buildPath(small,"data.json"),`{"project":"terrain"}`);
    write(buildPath(large,"data.json"),`{"project":"terrain"}`);
    // Existing observation bounds can make a snapshot incomplete. They are
    // unchanged by this fix; no tool limit or optimistic unchanged claim.
    {auto f=File(buildPath(large,"existing-large-artifact.bin"),"wb");f.seek(17*1024*1024);f.rawWrite(cast(const(ubyte)[])"x");f.close();}
    JSONValue args;args["program"]="python";args["args"]=["-B","-c","import json; print(json.load(open('data.json'))['project'])"];
    args["workdir"]=large;
    auto observed=executeTool(OpenCodeToolCall("probe","run",args.toString()),large);
    check(!observed.failed&&observed.workspaceEffect=="unknown"&&!observed.workspaceUnchanged,
        "incomplete observation must remain explicitly unknown, never unchanged");
    foreach(request;["Look up what this developer is doing online.","Research current public project activity.",
            "Review the saved API response.","Explain the fetched JSON.","Summarize the source material."])
    {
        auto s=task(request,large);receipt(s,observed,args.toString(),large);
        check(s.messages[$-1].workspaceChanged&&s.messages[$-1].workspaceEffect=="unknown","conservative invalidation and provenance retained");
        check(!turnHasArtifactEdit(s)&&s.verificationStatus!="required","research helper does not fabricate an artifact edit or checker obligation: "~request~" intent="~s.contract.intent~" current="~s.contract.currentIntent~" verification="~s.verificationStatus~" edit="~to!string(turnHasArtifactEdit(s)));
        check(executionState(s).effects==0,"unknown effects are not progress or completed mutation evidence");
        note(s,"assistant","The observed public activity is terrain development. Sources: https://example.test/project");
        check(decideTurn(s,policy()).action==TurnAction.settle,"one grounded final answer settles research");
        const count=s.messages.length;
        foreach(attempt;0..12)
        {
            // Settlement is decided by the turn policy; a repeated resume must
            // not ask for another provider round or rewrite the delivered answer.
            check(decideTurn(s,policy()).action==TurnAction.settle,
                "repeated empty resume must settle without another provider request");
            check(s.messages.length==count,"settlement must not append or rewrite the answer");
        }
    }
    auto legacy=task("Look up public development activity.",large);
    receipt(legacy,observed,args.toString(),large);
    legacy.messages[$-1].workspaceEffect="";legacy.verificationStatus="required";
    note(legacy,"assistant","The developer is building terrain software. Source: https://example.test/project");
    foreach(i;0..10)
    {
        note(legacy,"user","Execution recovery: repeated outcome",true);
        note(legacy,"assistant","Public work remains terrain software. Source: https://example.test/project");
    }
    const savedCount=legacy.messages.length;
    check(initializeLegacyTask(legacy)&&legacy.verificationStatus=="not_required","repair legacy false edit requirement without certifying code");
    check(decideTurn(legacy,policy()).action==TurnAction.settle&&legacy.messages.length==savedCount,
        "saved recovery loop settles with its entire transcript preserved");
    auto encoded=sessionToJson(legacy);
    ChatSession decoded;decodeMessages(encoded["messages"],decoded);
    check(decoded.messages[1].workspaceEffect==legacy.messages[1].workspaceEffect,"effect provenance survives transcript codec");
    legacy.messages[1].workspaceEffect="unknown";
    encoded=sessionToJson(legacy);decoded=ChatSession.init;decodeMessages(encoded["messages"],decoded);
    check(decoded.messages[1].workspaceEffect=="unknown","nonempty effect provenance survives transcript codec");

    args["workdir"]=small;args["args"]=["-B","-c","from pathlib import Path; Path('implementation.py').write_text('value=7')"];
    auto changed=executeTool(OpenCodeToolCall("edit","run",args.toString()),small);
    check(!changed.failed&&changed.workspaceEffect=="changed"&&!changed.workspaceUnchanged,"a command's actual mutation is positively observed");
    auto edit=task("Review the saved API response.",small);receipt(edit,changed,args.toString(),small);
    note(edit,"assistant","Finished.");
    // The reply is delivered with the task still verifying: a real edit during
    // an analysis keeps its verification obligation instead of closing as done.
    check(turnHasArtifactEdit(edit)&&edit.verificationStatus=="required"&&
        decideTurn(edit,policy()).taskStatus!="completed",
        "real edits during an analysis still require verification");
    auto implementation=task("Implement the package and verify it.",large);receipt(implementation,observed,args.toString(),large);
    note(implementation,"assistant","Finished.");
    check(implementation.verificationStatus=="required"&&!settleDeliveredTurn(implementation,true),"unknown effects cannot certify implementation work");
    auto failed=legacy;failed.verificationStatus="required";failed.messages[1].verificationCheck="verify:tests";
    check(!initializeLegacyTask(failed)&&failed.verificationStatus=="required","explicit checker obligation cannot be discarded by legacy reconciliation");
    auto queued=legacy;queued.queuedGuidance=["Check the new source first."];
    check(!settleDeliveredTurn(queued,true),"queued instructions are work, not duplicate delivery");
    auto followup=legacy;note(followup,"user","Research a different project.");
    check(!settleDeliveredTurn(followup,true),"a new user question cannot reuse an older answer");
    auto truncated=legacy;truncated.messages[$-1].finishReason="length";
    check(!settleDeliveredTurn(truncated,true),"truncated answer still needs repair");
    truncated.messages[$-1].finishReason="max_tokens";
    check(!settleDeliveredTurn(truncated,true),"provider-specific truncation still needs repair");

    // Optional replay reads the affected saved chat; it executes none of its
    // tools, performs no research, and never contacts a model/provider.
    const thread=environment.get("AURORA_REPLAY_THREAD","");
    if(thread.length)
    {
        const index=parseJSON(readText(environment.get("AURORA_REPLAY_INDEX","")));
        ChatSession actual;
        foreach(row;index["sessions"].array)
            if(row["id"].str=="t-m639314995291048011-1") {decodeSessionMetadata(row,actual);break;}
        decodeMessages(parseJSON(readText(thread))["messages"],actual);
        const before=actual.messages.length;
        check(before>40,"expected actual saved research trace");
        check(initializeLegacyTask(actual),"actual trace's false verification obligation must reconcile");
        check(settleDeliveredTurn(actual,true)&&actual.taskStatus=="completed"&&actual.turnStatus=="completed","actual conversation must finish without another provider turn");
        check(actual.messages.length==before,"actual transcript must remain intact");
        writeln("PASS actual saved trace: ",before," messages retained; zero added messages, tools or provider requests");
    }
    writeln("PASS ",assertions," research completion contracts; real edits/checks remain gated; no provider calls");
    return 0;
}
