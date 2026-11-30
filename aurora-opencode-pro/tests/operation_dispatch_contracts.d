module operation_dispatch_contracts;
import auroraopencode.core;
import auroraopencode.taskflow : acceptTaskRequest;
import auroraopencode.turnpolicy : operationRecoveryNeeded;
import auroraopencode.requestpolicy;
import auroraopencode.provideradapter : buildChatBody,requiredToolChoiceRejected;
import auroraopencode.executioncontrol : executionState;
import std.json : JSONValue,parseJSON;
import std.conv : to;
import std.string : indexOf;
import std.stdio : writeln;
import std.file : mkdirRecurse,getcwd;
import std.path : buildPath;

void add(ref ChatSession s,string role,string content,string tool="",bool failed=false)
{
 ChatMessage m;m.id="m"~to!string(s.messages.length);m.parentId=s.activeLeafId;
 m.role=role;m.content=content;m.toolName=tool;m.failed=failed;
 if(role=="assistant")m.finishReason="stop";
 s.messages~=m;s.activeLeafId=m.id;
 if(role=="user")acceptTaskRequest(s,content,m.id);
}
RequestPolicy policy()
{
 RequestPolicy p;p.toolsEnabled=true;p.baseSystemPrompt="Preserve authoritative requirements and original check inputs.";
 foreach(name;["read","edit","verify","calculate","update_plan","task"])
  p.availableTools~=OpenCodeToolDef(name,name,`{"type":"object"}`);
 return p;
}
int main()
{
 const state=buildPath(getcwd(),"operation-dispatch-state");mkdirRecurse(state);setOpencodeStateDirectoryForTesting(state);
 auto p=policy();ChatSession s;s.id="operation-recovery";s.thinking=true;
 add(s,"user","Fix parser.py and verify the original named test suite.");
 assert(!operationRecoveryNeeded(s,true),"An initial request was forced into recovery");
 add(s,"tool","Edited parser.py","edit");s.messages[$-1].workspaceChanged=true;s.messages[$-1].workspaceEffect="changed";
 s.messages[$-1].toolArgs=`{"filePath":"parser.py"}`;
 s.verificationScope="operation-fixture|1";s.verificationStatus="required";
 add(s,"tool","FAIL: parser still drops quoted fields","run",true);
 s.messages[$-1].toolArgs=`{"program":"python","args":["-B","-m","unittest","parser_tests"]}`;
 s.messages[$-1].verificationCheck="verify:tests";s.messages[$-1].verificationScope=s.verificationScope;
 const failedIndex=s.messages.length-1;
 add(s,"assistant","The parser is fixed and all work is complete.");
 assert(operationRecoveryNeeded(s,true)&&!operationRecoveryNeeded(s,false));
 auto request=prepareAgentRequest(s,p);
 assert(request.operationDispatch&&request.tools==p.availableTools,"An unfinished action returned to summary generation or lost an available operation");
 assert(s.verificationStatus=="required"&&s.messages[failedIndex].failed,"Recovery waived the outstanding check");
 bool failureRetained;
 foreach(m;request.messages)if(m.content.indexOf("parser still drops quoted fields")>=0)failureRetained=true;
 assert(failureRetained,"Operation selection lost the actual failed evidence");
 const wire=parseJSON(buildChatBody(request.messages,request.tools,"deepseek-v4.1-flash",false,
  "https://opencode.ai/zen/go/v1",false,"",0,false,null,request.operationDispatch));
 assert(wire["tool_choice"].str=="required", "Recovery did not select an operation for the actual failed check");
 assert(wire["tools"].array.length==p.availableTools.length);
 const native=parseJSON(buildChatBody(request.messages,request.tools,"deepseek-v4-pro",false,
  "https://api.deepseek.com/v1",false,"",0,false,null,true));
 assert(native["thinking"]["type"].str=="disabled","DeepSeek requires non-thinking operation selection");
 assert(s.thinking,"The temporary dispatcher changed the chat's reasoning preference");

 add(s,"tool","def parse(text): ...","read");
 auto normal=prepareAgentRequest(s,p);
 assert(!normal.operationDispatch,"Normal tool-result reasoning remained in dispatcher mode");
 const normalWire=parseJSON(buildChatBody(normal.messages,normal.tools,"deepseek-v4.1-flash",s.thinking,
  "https://opencode.ai/zen/go/v1",false,"high"));
 assert(!("tool_choice" in normalWire.object)&&normalWire["reasoning_effort"].str=="high");
 add(s,"assistant","Everything is complete.");s.verificationStatus="passed";
 assert(executionState(s).pendingChecks.length && operationRecoveryNeeded(s,true),"A passing status erased an unresolved named checker");
 add(s,"tool","All named parser tests passed","run");
 s.messages[$-1].toolArgs=s.messages[failedIndex].toolArgs;
 s.messages[$-1].verificationCheck="verify:tests";s.messages[$-1].verificationScope=s.verificationScope;
 add(s,"assistant","The original named parser tests now pass.");
 assert(!executionState(s).pendingChecks.length && operationRecoveryNeeded(s,true),
  "Passing a checker incorrectly established delivery of the entire task");

 foreach(text;["Say hello.","Explain what a parser does.","Look up public project activity.","Review the saved API response."])
 {
  ChatSession reply;reply.id="ordinary-reply";add(reply,"user",text);add(reply,"assistant","The requested answer, grounded in the observed source.");
  assert(!prepareAgentRequest(reply,p).operationDispatch,"An ordinary reply was forced to use tools: "~text);
 }
 ChatSession fresh;fresh.id="empty-placeholder";add(fresh,"user","Implement a parser.");
 ChatMessage empty;empty.role="assistant";empty.id="placeholder";empty.parentId=fresh.activeLeafId;
 fresh.messages~=empty;fresh.activeLeafId=empty.id;
 assert(!operationRecoveryNeeded(fresh,true),"An initial empty stream placeholder triggered recovery");
 ChatSession outage;outage.id="ordinary-question-outage";add(outage,"user","Say hello.");
 add(outage,"assistant","","",true);
 assert(!operationRecoveryNeeded(outage,true),"An empty failed ordinary reply acquired unnecessary tool work");
 auto diagnostic=p;diagnostic.diagnosticReview=true;
 assert(!prepareAgentRequest(fresh,diagnostic).operationDispatch);
 assert(requiredToolChoiceRejected("tool_choice required is not supported by this endpoint"));
 assert(requiredToolChoiceRejected("Thinking mode does not support this tool_choice"));
 assert(!requiredToolChoiceRejected("Invalid tool schema: required field missing"));
 assert(!requiredToolChoiceRejected("HTTP 503 temporary outage"));
 writeln("PASS unfinished outcomes select operations while retaining ordinary reasoning, all tools and named failed checks");
 return 0;
}
