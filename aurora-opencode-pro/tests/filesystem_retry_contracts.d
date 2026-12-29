module filesystem_retry_contracts;
import auroraopencode.core : OpenCodeToolCall,setOpencodeStateDirectoryForTesting;
import auroraopencode.tools : executeTool,ToolCancellation,ChangeContext;
import auroraopencode.logging : setLogDirectory,flushLogs;
import auroraopencode.readprogress : ReadProgress,decodeReadProgress;
import std.file : mkdirRecurse,write,readText,dirEntries,SpanMode,exists;
import std.path : absolutePath,buildPath;
import std.string : indexOf,count;
import std.conv : to;
import std.stdio : writeln;
import core.time : MonoTime;
int main()
{
    const workspace=absolutePath("filesystem-retry-"~to!string(MonoTime.currTime.ticks));mkdirRecurse(workspace);
    setOpencodeStateDirectoryForTesting(buildPath(workspace,"state"));
    const logs=buildPath(workspace,"logs");mkdirRecurse(logs);setLogDirectory(logs);
    write(buildPath(workspace,"source.txt"),"Known original bytes\n");
    const result=executeTool(OpenCodeToolCall("retry-read","read",`{"filePath":"source.txt","_fixtureDropCount":3}`),workspace);
    assert(!result.failed && result.output.indexOf("Known original bytes")>=0,result.output);
    assert(exists(buildPath(workspace,".fixture-host-drop-2")),"The third real host failure was not exercised");
    assert(flushLogs());string logged;
    foreach(entry;dirEntries(logs,SpanMode.shallow))if(entry.isFile)logged~=readText(entry.name);
    assert(logged.count("filesystem-host-retry")==3,"Every hidden host failure must remain logged");
    assert(logged.indexOf("Known original bytes")<0,"Lifecycle recovery logs copied source text");
    const absent=executeTool(OpenCodeToolCall("missing","read",`{"filePath":"absent.txt"}`),workspace);
    assert(absent.failed && absent.output.indexOf("not found")>=0,absent.output);
    assert(flushLogs());string after;
    foreach(entry;dirEntries(logs,SpanMode.shallow))if(entry.isFile)after~=readText(entry.name);
    assert(after.count("filesystem-host-retry")==3,"An actual missing file was retried as infrastructure");
    const missingGrepStart=MonoTime.currTime;
    const missingGrep=executeTool(OpenCodeToolCall("missing-grep","grep",
        `{"pattern":"needle","path":"absent-directory"}`),workspace);
    assert(missingGrep.failed,"An absent grep path must fail cleanly");
    assert((MonoTime.currTime-missingGrepStart).total!"msecs"<2000,
        "An absent grep path was retried as a filesystem-host infrastructure failure");
    assert(flushLogs());string afterGrep;
    foreach(entry;dirEntries(logs,SpanMode.shallow))if(entry.isFile)afterGrep~=readText(entry.name);
    assert(afterGrep.count("filesystem-host-retry")==3,
        "An absent grep path was retried as infrastructure");
    auto cancel=new ToolCancellation();int starts;const begin=MonoTime.currTime;
    const stopped=executeTool(OpenCodeToolCall("stop-retry","read",`{"filePath":"source.txt","_fixtureDropCount":20}`),workspace,cancel,ChangeContext.init,(string payload){
        ReadProgress progress;
        if(decodeReadProgress(payload,progress) && progress.phase=="Starting read host" && ++starts==2)cancel.cancel();
    });
    assert(cancel.cancelled() && stopped.failed && (MonoTime.currTime-begin).total!"msecs"<2000,"Cancellation did not stop host retries promptly");
    writeln("PASS repeated real startup failures replay the same read, all failures are logged, application errors remain errors and cancellation wins");
    return 0;
}
