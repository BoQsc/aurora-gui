module acceptance_retry_contracts;
import auroraopencode.core : OpenCodeToolCall,setOpencodeStateDirectoryForTesting;
import auroraopencode.tools : executeTool,ToolCancellation,ChangeContext;
import auroraopencode.verification : verificationCheck,acceptanceCheckScript;
import auroraopencode.logging : setLogDirectory,flushLogs;
import auroraopencode.toolscheduler : scheduleToolBatch,toolWorkspaceRevision;
import auroraopencode.opencode_client : OpenCodeClient,OpenCodeEvent;
import auroraopencode.toolsettlement : settleToolResult,advanceToolTaskState,ToolResultPolicy;
import auroraopencode.core : ChatSession;
import auroraopencode.taskpolicy : verificationScope;
import std.file : mkdirRecurse,write,readText,exists,dirEntries,SpanMode,tempDir;
import std.path : absolutePath,buildPath;
import std.json : JSONValue,parseJSON;
import std.conv : to;
import std.string : indexOf,count;
import std.stdio : writeln,File;
import core.time : MonoTime;

void main()
{
    assert(verificationCheck("python",["-B","check_artifact.py"])=="python acceptance tests");
    assert(acceptanceCheckScript("python",["-X","check_option.py","-B","verify_artifact.py"])=="verify_artifact.py");
    foreach(args; [["-c","print('check_artifact.py')"],["check_artifact.py","--dry-run"],["check_artifact.py","--help"],["app.py"]])
        assert(verificationCheck("python",args)=="",to!string(args));
    const root=absolutePath(buildPath(tempDir(),"aurora-acceptance-retry-"~to!string(MonoTime.currTime.ticks)));
    const workspace=buildPath(root,"workspace");mkdirRecurse(workspace);
    setOpencodeStateDirectoryForTesting(buildPath(root,"state"));
    const logs=buildPath(root,"logs");mkdirRecurse(logs);setLogDirectory(logs);
    write(buildPath(workspace,"artifact.txt"),"payload");
    const marker=buildPath(root,"attempts.txt");
    write(buildPath(workspace,"check_artifact.py"),
        "import sys\nfrom pathlib import Path\np=Path(sys.argv[1]); n=int(p.read_text()) if p.exists() else 0; p.write_text(str(n+1))\n"~
        "if n < 3:\n print('Temporary checker outage. Retry the same command.',flush=True); sys.exit(75)\n"~
        "assert Path('artifact.txt').read_text()=='payload'\nprint('checked actual artifact')\n");
    JSONValue args;args["program"]="python";args["args"]=["-B","check_artifact.py",marker];args["timeout"]=5000;
    const result=executeTool(OpenCodeToolCall("actual-acceptance","run",args.toString()),workspace);
    assert(!result.failed && result.verification.passed && result.workspaceUnchanged,result.output);
    assert(readText(marker)=="4","A retry cap or false success skipped actual execution");
    const report=parseJSON(result.output);
    assert(report["attemptCount"].integer==4 && report["omittedAttempts"].integer==2);
    assert(report["steps"][0]["exitCode"].integer==75 && !report["steps"][0]["passed"].boolean);
    assert(report["steps"][1]["attempt"].integer==4 && report["steps"][1]["passed"].boolean);
    assert(flushLogs());string logged;
    foreach(entry;dirEntries(logs,SpanMode.shallow))if(entry.isFile)logged~=readText(entry.name);
    assert(logged.count("checker-temporary-retry")==3 && logged.indexOf("checked actual artifact")<0);
    mkdirRecurse(buildPath(workspace,".git"));
    auto client=new OpenCodeClient("http://127.0.0.1:1","");scope(exit)client.closeSession();
    auto batch=scheduleToolBatch(client,1,[OpenCodeToolCall("direct-proof","run",args.toString())],workspace,
        new ToolCancellation(),ChangeContext.init);batch.wait();
    OpenCodeEvent[] events;client.drain(events);OpenCodeEvent checked;
    foreach(event;events)if(!event.toolRunning)checked=event;
    ChatSession session;session.objective="Check the artifact";session.taskStatus="active";
    session.verificationStatus="required";session.verificationScope=verificationScope(workspace,toolWorkspaceRevision(workspace));
    auto policy=ToolResultPolicy(false,workspace,workspace,"now",toolWorkspaceRevision(workspace));
    auto settled=settleToolResult(session,checked,args.toString(),policy);
    settled.message.id="direct-proof";session.messages~=settled.message;session.activeLeafId=settled.message.id;
    assert(settled.acceptedVerification,settled.message.content);
    advanceToolTaskState(session,settled,checked,args.toString(),"required",session.verificationScope);
    assert(session.verificationStatus=="passed" &&
        parseJSON(settled.message.content)["receipt"]["acceptedForCurrentSource"].boolean,
        "A real direct checker still required a duplicate verify invocation");
    write(buildPath(workspace,"artifact.txt"),"wrong");
    const failed=executeTool(OpenCodeToolCall("assertion","run",args.toString()),workspace);
    assert(failed.failed && !failed.verification.passed && readText(marker)=="6",failed.output);
    write(buildPath(workspace,"check_mutates.py"),"from pathlib import Path\nPath('artifact.txt').write_text('changed')\nprint('not a behavioral receipt')\n");
    args["args"]=["-B","check_mutates.py"];
    const changed=executeTool(OpenCodeToolCall("changed","run",args.toString()),workspace);
    assert(!changed.failed && !changed.verification.passed && !changed.workspaceUnchanged,changed.output);
    write(buildPath(workspace,"check_partial.py"),"import sys\nfrom pathlib import Path\np=Path('partial.txt');p.write_text((p.read_text() if p.exists() else '')+'once')\nprint('Temporary failure. Retry the same command.');sys.exit(75)\n");
    args["args"]=["-B","check_partial.py"];
    const partial=executeTool(OpenCodeToolCall("partial","run",args.toString()),workspace);
    assert(partial.failed && readText(buildPath(workspace,"partial.txt"))=="once","An unknown mutation was replayed");
    write(buildPath(workspace,"check_domain.py"),"import sys\nprint('Domain error 75');sys.exit(75)\n");
    args["args"]=["-B","check_domain.py"];
    const domain=executeTool(OpenCodeToolCall("domain","run",args.toString()),workspace);
    assert(domain.failed && parseJSON(domain.output)["attemptCount"].integer==1,domain.output);
    write(buildPath(workspace,"check_wait.py"),"import sys\nprint('Temporary checker outage. Retry the same command.',flush=True);sys.exit(75)\n");
    args["args"]=["-B","check_wait.py"];args["timeout"]=300;
    const started=MonoTime.currTime;
    const timed=executeTool(OpenCodeToolCall("deadline","run",args.toString()),workspace);
    assert(timed.failed && (MonoTime.currTime-started).total!"msecs"<1800,timed.output);
    auto token=new ToolCancellation();token.cancel();
    const stopped=executeTool(OpenCodeToolCall("cancel","run",args.toString()),workspace,token);
    assert(stopped.failed,"Cancellation did not win");
    auto oversized=File(buildPath(workspace,"unobserved.bin"),"wb");
    oversized.seek(17*1024*1024);oversized.rawWrite(cast(const(ubyte)[])"x");oversized.close();
    args["timeout"]=5000;
    const unknown=executeTool(OpenCodeToolCall("unknown-snapshot","run",args.toString()),workspace);
    assert(unknown.failed && parseJSON(unknown.output)["attemptCount"].integer==1,
        "An incomplete workspace observation authorized replay");
    writeln("PASS actual conventional acceptance execution, scoped proof, three logged retries, bounded payloads and original failure preservation");
    writeln("PASS assertions, mutation, unknown outcomes, nontransient exit75, deadlines, cancellation and fake checker text remain conservative");
}
