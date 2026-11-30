module replay_continuation_failure;
import auroraopencode.core;
import auroraopencode.conversationcodec : decodeSessionMetadata,decodeMessages;
import auroraopencode.verificationstate : reconcileTaskVerification;
import auroraopencode.executioncontrol : executionState;
import auroraopencode.turnpolicy : decideTurn,TurnPolicy;
import auroraopencode.requestpolicy;
import auroraopencode.tools : nativeOnlyToolDefinitions;
import auroraopencode.taskstate : taskScopeIds;
import std.file : readText,write,exists;
import std.json : parseJSON,JSONValue;
import std.path : buildPath;
import std.process : environment;
import std.algorithm : canFind;
import std.stdio : writeln;

int main()
{
    const base=buildPath(environment["APPDATA"],"Aurora OpenCode");
    const tid="t-m639315464733954553-655";
    const source=buildPath(base,"threads",tid~".json");
    assert(exists(source),"Exact saved chat is required for this explicit local replay");
    ChatSession saved;
    foreach(row;parseJSON(readText(buildPath(base,"threads.index.json")))["sessions"].array)
        if(row["id"].str==tid)decodeSessionMetadata(row,saved);
    decodeMessages(parseJSON(readText(source))["messages"],saved);
    const targets=["m639316428902309859-1792","m639316430312332669-1794","m639316431097016721-1796",
        "m639316431777046508-1798","m639316432435034715-1800","m639316510037756849-218",
        "m639316510482637935-222","m639316510789737820-224","m639316511024363810-226",
        "m639316511285018246-228","m639316511582107407-230","m639316511870464973-232"];
    RequestPolicy policy;policy.toolsEnabled=true;policy.availableTools=nativeOnlyToolDefinitions();
    TurnPolicy turn;turn.toolsEnabled=true;
    JSONValue rows=JSONValue.emptyArray;
    foreach(target;targets)
    {
        auto s=saved;size_t at=size_t.max;
        foreach(i,m;s.messages)if(m.id==target){at=i;break;}
        assert(at!=size_t.max,"Recorded failing reply is absent: "~target);
        s.messages=s.messages[0..at+1];s.activeLeafId=target;s.verificationStatus="required";
        const before=s.messages.dup;const scopeIds=taskScopeIds(s);const goalStatus=s.goalStatus;
        reconcileTaskVerification(s);
        assert(s.verificationStatus=="passed","Actual recorded proof did not match current source: "~target);
        const decision=decideTurn(s,turn);
        assert(decision.operationRequired && !decision.guidance.canFind("Verify the reported behavior"),target);
        const prepared=prepareAgentRequest(s,policy);
        assert(prepared.operationDispatch,"Saved failure returned to ordinary summary generation: "~target);
        foreach(m;prepared.messages)
            assert(!m.content.canFind("Current recovery (supersedes prior recovery notes):\nExecution recovery:"),
                "Stale verification recovery was sent again: "~target);
        assert(s.messages==before && taskScopeIds(s)==scopeIds && s.goalStatus==goalStatus,
            "Exact replay changed history, user scope or explicit goal pause");
        assert(!s.contract.completion.length,"Narrow passing checks fabricated whole-task delivery");
        JSONValue row;row["messageId"]=target;row["verification"]="passed";row["operationSelection"]=true;
        row["scopePreserved"]=true;row["historyPreserved"]=true;rows.array~=row;
    }
    JSONValue report;report["threadId"]=tid;report["replayedReplies"]=rows;
    write("replay-continuation-failure.json",report.toString());
    writeln("PASS exact local replay: ",targets.length," recorded replies from both loop episodes; current source hashes, operation selection, retired stale instructions, unchanged history/scope/pause and no false delivery");
    return 0;
}
