module operation_dispatch_actor;
import auroraopencode.core;
import auroraopencode.conversationactor;
import auroraopencode.taskstate : taskCompletionValid;
import auroraopencode.tools : nativeOnlyToolDefinitions,runFilesystemHelperMode;
import auroraopencode.logging : setLogDirectory,flushLogs;
import actorview : ActorTestView;
import core.time : MonoTime,seconds,msecs;
import core.thread : Thread;
import std.file : getcwd,tempDir,mkdirRecurse,readText;
import std.path : buildPath;
import std.uuid : randomUUID;
import std.string : indexOf;
import std.stdio : writeln;

int main(string[] args)
{
 const helper=runFilesystemHelperMode(args);if(helper>=0)return helper;
 const folder=getcwd(),workspace=buildPath(tempDir(),"aurora-operation-owner-"~randomUUID().toString());
 mkdirRecurse(workspace);mkdirRecurse(buildPath(folder,"actor-state"));mkdirRecurse(buildPath(folder,"actor-logs"));
 setOpencodeStateDirectoryForTesting(buildPath(folder,"actor-state"));setLogDirectory(buildPath(folder,"actor-logs"));scope(exit)flushLogs();
 ChatSession initial;initial.id="offline-operation-owner";initial.model="actor-operation";initial.thinking=true;
 ActorConfiguration config;config.baseUrl=args[1];config.apiKey="offline-fixture";config.workspace=workspace;
 config.outageBudgetMs=10_000;config.request.toolsEnabled=true;config.request.contextLimit=64_000;
 config.request.baseSystemPrompt="Complete the user's requested file from actual tool receipts.";
 config.request.availableTools=nativeOnlyToolDefinitions();
 auto actor=new ConversationActor(initial,config,null);scope(exit)actor.close();
 auto view=new ActorTestView(initial,actor);
 assert(actor.post(ActorCommand(ActorCommandKind.start,"Write report.md containing exactly Done."))==ActorAdmission.accepted);
 const deadline=MonoTime.currTime+25.seconds;bool completed;
 while(MonoTime.currTime<deadline)
 {
  foreach(change;view.take())assert(change.kind!=ActorChangeKind.fault,change.text);
  assert(!actor.fault().length,actor.fault());
  assert(view.model.turnStatus!="failed"&&view.model.taskStatus!="waiting_input","Recovery asked for handholding or failed the turn");
  if(view.model.turnStatus=="completed"&&view.model.taskStatus=="completed"){completed=true;break;}
  Thread.sleep(5.msecs);
 }
 assert(completed,"The actor did not finish automatically");
 assert(readText(buildPath(workspace,"report.md"))=="Done","The actor's actual file did not match the request");
 assert(view.model.verificationStatus=="passed" && taskCompletionValid(view.model),
  "The actor stopped without current verification and accepted delivery");
 foreach(message;view.model.messages)
  assert(message.content.indexOf("UNDELIVERED_REPEAT")<0,"A rejected operation reply became another visible summary");
 assert(view.model.thinking,"Operation dispatch changed the saved reasoning mode");
 writeln("PASS native actor finishes a real file task through HTTP 503 and a tool-free recovery reply, without Continue or user input");
 return 0;
}
