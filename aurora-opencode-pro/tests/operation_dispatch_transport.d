module operation_dispatch_transport;
import auroraopencode.core : ChatRequestMessage,OpenCodeToolDef,setOpencodeStateDirectoryForTesting;
import auroraopencode.logging : setLogDirectory,flushLogs;
import auroraopencode.opencode_client : OpenCodeClient,ChatStartResult,OpenCodeEvent,OpenCodeEventKind;
import core.time : MonoTime,seconds,msecs;
import core.thread : Thread;
import std.stdio : writeln;
import std.file : mkdirRecurse,getcwd;
import std.path : buildPath;
int main(string[] args)
{
 const state=buildPath(getcwd(),"state"),logs=buildPath(getcwd(),"logs");
 mkdirRecurse(state);mkdirRecurse(logs);setOpencodeStateDirectoryForTesting(state);setLogDirectory(logs);scope(exit)flushLogs();
 auto client=new OpenCodeClient(args[1],"offline-fixture");scope(exit)client.closeSession();
 ChatRequestMessage message;message.role="user";message.content="Select the next grounded operation for the pending check.";
 auto tools=[OpenCodeToolDef("read","Inspect the actual input",`{"type":"object","properties":{"filePath":{"type":"string"}},"required":["filePath"]}`)];
 foreach(round;1..7)
 {
  const model=round==6?"ordinary-model":round>=4?"ignore-required-model":round==3?"other-model":"fallback-model";
  assert(client.startChatMessages([message],tools,model,round==6,round,"",0,false,0,round!=6)==ChatStartResult.accepted);
  bool finished,sawText;const deadline=MonoTime.currTime+8.seconds;
  while(!finished&&MonoTime.currTime<deadline)
  {
   OpenCodeEvent[] events;client.drain(events);
   foreach(event;events)
   {
    if(event.kind==OpenCodeEventKind.delta&&!event.reasoning&&event.text.length)sawText=true;
    if(event.kind==OpenCodeEventKind.error)
    {
     assert(round==4&&event.outputIssue=="tool_action_missing",event.text);
     assert(!sawText,"A rejected operation reply leaked another visible summary");finished=true;
    }
    if(event.kind==OpenCodeEventKind.toolCalls)
    {assert(event.toolCalls.length==1&&event.toolCalls[0].name=="read");finished=true;}
    if(event.kind==OpenCodeEventKind.done)
    {assert(round==6&&sawText,"Operation selection returned another final answer or ordinary text was suppressed");finished=true;}
   }
   if(!finished)Thread.sleep(5.msecs);
  }
  assert(finished,"Local compatibility fixture did not finish");
 }
 writeln("PASS local transport repairs unsupported tool_choice, rejects tool-free operation replies, preserves ordinary text and finishes all operations");
 return 0;
}
