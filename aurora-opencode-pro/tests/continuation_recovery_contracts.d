module continuation_recovery_contracts;
import auroraopencode.core;
import auroraopencode.taskpolicy : verificationScope;
import auroraopencode.verificationstate : reconcileTaskVerification;
import auroraopencode.verificationrecipe : runVerificationRecipe,VerificationRun;
import auroraopencode.executioncontrol : executionState;
import auroraopencode.turnpolicy : decideTurn,TurnPolicy;
import auroraopencode.requestpolicy;
import auroraopencode.tools : nativeOnlyToolDefinitions;
import std.file : getcwd,mkdirRecurse,readText,write;
import std.path : buildPath;
import std.json : JSONValue;
import std.algorithm : canFind;
import std.conv : to;
import std.stdio : writeln;

void append(ref ChatSession s,string role,string content,string tool="",string arguments="",bool failed=false)
{
    ChatMessage m;m.id="recovery-"~to!string(s.messages.length);m.parentId=s.activeLeafId;
    m.role=role;m.content=content;m.toolName=tool;m.toolArgs=arguments;m.failed=failed;
    if(tool.length)m.toolCallId=m.id;
    s.messages~=m;s.activeLeafId=m.id;
}
int main()
{
    const root=buildPath(getcwd(),"continuation-state");mkdirRecurse(root);
    const file=buildPath(root,"controller.py");write(file,"VALUE = 41\n");
    ChatSession s;s.id="grounded-recovery";
    append(s,"user","Finish controller.py so VALUE is 42 and verify its behavior.");
    s.contract.id=s.contract.startMessageId=s.messages[0].id;s.contract.scopeIds=[s.messages[0].id];
    s.contract.intent=s.contract.currentIntent=s.contract.purpose="implementation";
    s.contract.requestedOutcome=s.objective=s.messages[0].content;
    s.contract.workspace=root;s.contract.workspaceEvidence="source";s.contract.contextRevision=1;
    s.goal=s.objective;s.goalStatus="active";s.taskStatus="active";
    append(s,"tool","Created the existing implementation","write",`{"filePath":"controller.py"}`);
    s.verificationScope=verificationScope(root,1);
    const args=`{"inputs":["controller.py"],"steps":[{"kind":"tests","command":{"program":"baseline-check"}}]}`;
    const checked=runVerificationRecipe(args,root,(JSONValue){
        return VerificationRun("Observed existing behavior",readText(file)!="VALUE = 41\n",false);
    });assert(checked.passed,checked.output);
    append(s,"tool",checked.output,"verify",args);s.messages[$-1].verificationCheck=checked.check;
    s.messages[$-1].verificationScope=s.verificationScope;
    s.verificationStatus="required";
    append(s,"user",executionState(s).guidance());s.messages[$-1].internal=true;
    // Deliberately different surface text; neither prose similarity nor the
    // absence of a new tool call can create another verification obligation.
    append(s,"assistant","The first implementation is live; the larger outcome remains open.");
    auto before=s.messages.dup;
    RequestPolicy policy;policy.toolsEnabled=true;policy.availableTools=nativeOnlyToolDefinitions();
    const prepared=prepareAgentRequest(s,policy);
    assert(s.verificationStatus=="passed","Current native proof was ignored in favor of a stale status flag");
    assert(prepared.tools.length==policy.availableTools.length,
        "Unfinished goal work lost a capability");
    TurnPolicy turn;turn.toolsEnabled=true;auto decision=decideTurn(s,turn);
    // A goal no longer forces another round by itself; it stays active and the
    // unresolved outcome remains recorded.
    assert(!decision.continues() && decision.taskStatus == "active",
        "A goal with outstanding work settled as completed");
    assert(s.messages==before,"Recovery rewrote the transcript");
    foreach(message;prepared.messages)
        assert(!message.content.canFind("Current recovery (supersedes prior recovery notes):\nExecution recovery:"),
            "A superseded verification instruction survived native reconciliation");
    assert(reconcileTaskVerification(s,verificationScope(root,2)) && s.verificationStatus=="passed",
        "An unrelated checkout epoch discarded the unchanged explicit proof");
    // A successful observation keeps ordinary reasoning available, but a
    // subsequent terminal summary still owes the actual remaining action.
    append(s,"tool","Existing source observed","read",`{"filePath":"controller.py"}`);
    assert(prepareAgentRequest(s,policy).tools.length==policy.availableTools.length);
    append(s,"assistant","Structural progress is verified; completion is still pending.");
    // The summary settles; the goal/task stays active instead of forcing
    // another round that would only restate it.
    const summaryTurn = decideTurn(s,turn);
    assert(!summaryTurn.continues() && summaryTurn.taskStatus != "completed",
        "A terminal summary claimed completion of unfinished work");
    write(file,"VALUE = 42\n");reconcileTaskVerification(s);
    assert(s.verificationStatus=="required","External changed bytes reused a stale receipt");
    write(file,"VALUE = 41\n");s.verificationScope=verificationScope(root,3);
    append(s,"tool","FAIL original named checker","run",`{"program":"python","args":["-m","unittest","original"]}`,true);
    s.messages[$-1].verificationCheck="unittest";s.messages[$-1].verificationScope=s.verificationScope;
    append(s,"tool",checked.output,"verify",args);s.messages[$-1].verificationCheck=checked.check;
    s.messages[$-1].verificationScope=s.verificationScope;
    reconcileTaskVerification(s);
    assert(s.verificationStatus=="required" && executionState(s).pendingChecks.length,
        "An unrelated passing proof erased an actual named failure");
    ChatSession reply;append(reply,"user","Say hello.");append(reply,"assistant","Hello.");
    assert(!decideTurn(reply,turn).continues(),"A direct reply acquired unnecessary tool work");
    writeln("PASS current-proof reconciliation, cross-epoch reuse, actual remaining action selection, external edit invalidation, named failures, transcript preservation and ordinary replies");
    return 0;
}
