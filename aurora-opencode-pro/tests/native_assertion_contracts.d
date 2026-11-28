module native_assertion_contracts;
import auroraopencode.verificationrecipe;
import auroraopencode.nativeassertions;
import auroraopencode.core;
import auroraopencode.recipeevidence;
import auroraopencode.checkout : checkoutIdentity;
import auroraopencode.taskpolicy : satisfiesEvidence;
import auroraopencode.executioncontrol : checkCommands,executionState;
import auroraopencode.checkreconciliation : revisableAdHocCheck,validatedCheckRevisions;
import auroraopencode.tools : ToolCancellation,ChangeContext;
import auroraopencode.toolscheduler : scheduleToolBatch,toolWorkspaceRevision;
import auroraopencode.toolsettlement;
import auroraopencode.opencode_client : OpenCodeEvent,OpenCodeClient;
import auroraopencode.taskflow : acceptTaskRequest;
import std.file : mkdirRecurse,write,readText,exists,tempDir;
import std.path : absolutePath,buildPath;
import std.json : JSONValue,parseJSON;
import std.conv : to;
import std.string : indexOf;
import std.array : replicate;
import std.process : execute;
import std.digest : toHexString;
import std.digest.sha : sha256Of;
import std.stdio : writeln;
import core.time : MonoTime;

void main()
{
    const workspace=absolutePath(buildPath(tempDir(),"aurora-native-assertions-"~to!string(MonoTime.currTime.ticks)));
    mkdirRecurse(buildPath(workspace,".git"));setOpencodeStateDirectoryForTesting(buildPath(workspace,"state"));
    write(buildPath(workspace,"style.css"),"x".replicate(65535)~"boundary\n.button { padding: 12px; }\r\n");
    write(buildPath(workspace,"copy.css"),readText(buildPath(workspace,"style.css")));
    write(buildPath(workspace,"data.json"),`{"n":9007199254740993,"s":"12","nested":{"a/b~c":[true,null,12.5]}}`);
    write(buildPath(workspace,"data.csv"),"id,note\r\n1,\"quoted, note\"\r\n2,\"two\nlines\"\r\n");
    const created=execute(["python","-B","-c",
        "import sqlite3,sys,shutil,pathlib\np=pathlib.Path(sys.argv[1]);c=sqlite3.connect(str(p/'writer.sqlite'));c.execute('pragma journal_mode=wal');c.execute('pragma wal_autocheckpoint=0');c.execute('create table jobs(id integer, name text, cost real, extra blob)');c.execute('insert into jobs values(?,?,?,?)',(7,'quoted name',12.5,b'abc'));c.commit();shutil.copyfile(p/'writer.sqlite',p/'data.sqlite');shutil.copyfile(p/'writer.sqlite-wal',p/'data.sqlite-wal');c.close()",workspace]);
    assert(created.status==0,created.output);
    int commands;
    RecipeResult verify(JSONValue assertions,string[] inputs=["style.css","copy.css","data.json","data.csv","data.sqlite","data.sqlite-wal"])
    {
        JSONValue step;step["kind"]="artifacts";step["assertions"]=assertions;
        JSONValue recipe;recipe["inputs"]=inputs;recipe["steps"]=[step];
        return runVerificationRecipe(recipe.toString(),workspace,(JSONValue){++commands;return VerificationRun("unexpected",true,false);});
    }
    auto assertions=parseJSON(`[
        {"type":"text_contains","path":"style.css","expected":"boundary"},
        {"type":"text_not_contains","path":"style.css","expected":"padding: 8px"},
        {"type":"files_equal","path":"style.css","otherPath":"copy.css"},
        {"type":"json_equals","path":"data.json","pointer":"/n","expected":9007199254740993},
        {"type":"json_equals","path":"data.json","pointer":"/nested/a~1b~0c/1","expected":null},
        {"type":"csv_equals","path":"data.csv","pointer":"/1/1","expected":"quoted, note"},
        {"type":"csv_equals","path":"data.csv","pointer":"/2/1","expected":"two\nlines"},
        {"type":"sqlite_rows","path":"data.sqlite","query":"SELECT id,name,cost,hex(extra) FROM jobs WHERE id=? ORDER BY id","parameters":[7],"expected":[[7,"quoted name",12.5,"616263"]]}
    ]`);
    JSONValue hash;hash["type"]="sha256";hash["path"]="copy.css";hash["expected"]=sha256Of(readText(buildPath(workspace,"copy.css"))).toHexString().idup;
    assertions.array~=hash;
    const databaseBefore=verificationInputsFingerprint(workspace,JSONValue(["data.sqlite","data.sqlite-wal"]));
    const passed=verify(assertions);assert(passed.passed && passed.check=="verify:artifacts" && commands==0,passed.output);
    auto schema=parseJSON(verificationToolDefinition().parametersJson);
    const stepProperties=schema["properties"]["steps"]["items"]["properties"];
    assert("command" in stepProperties.object && "reference" in stepProperties.object && "actual" in stepProperties.object && "referenceSource" in stepProperties.object,
        "The native assertion schema hid existing command/render capabilities");
    assert(!("maxItems" in schema["properties"]["steps"]["items"]["properties"]["assertions"].object),"An assertion-count cap was introduced");
    auto batchAssertions=JSONValue.emptyArray;
    foreach(i;0..24)batchAssertions.array~=parseJSON(`{"type":"text_contains","path":"style.css","expected":"boundary"}`);
    assert(verify(batchAssertions).passed,"Batched assertions acquired an artificial count limit");
    assert(!satisfiesEvidence(passed.check,["tests"]) && !satisfiesEvidence(passed.check,["render"]) && !satisfiesEvidence(passed.check,["interaction"]),"Artifact facts were mislabeled as execution evidence");
    assert(databaseBefore==verificationInputsFingerprint(workspace,JSONValue(["data.sqlite","data.sqlite-wal"])) && !exists(buildPath(workspace,"data.sqlite-shm")),"SQLite assertions changed the source database or sidecars");
    void rejects(string encoded,string message)
    {
        const result=verify(parseJSON(encoded));assert(!result.passed && commands==0,message~": "~result.output);
    }
    rejects(`[{"type":"text_contains","path":"style.css","expected":""}]`,"Vacuous assertion accepted");
    rejects(`[{"type":"text_contains","path":"style.css","expected":"boundary","passed":true}]`,"Caller verdict accepted");
    rejects(`[{"type":"json_equals","path":"data.json","pointer":"/n","expected":9007199254740992}]`,"Integer precision lost");
    rejects(`[{"type":"json_equals","path":"data.json","pointer":"/s","expected":12}]`,"JSON coerced a string to a number");
    rejects(`[{"type":"json_equals","path":"data.json","pointer":"/missing","expected":null}]`,"Missing pointer became null");
    rejects(`[{"type":"csv_equals","path":"data.csv","pointer":"/1/1","expected":"quoted"}]`,"CSV prefix was accepted as the full field");
    rejects(`[{"type":"files_equal","path":"style.css","otherPath":"./style.css"}]`,"Self comparison accepted");
    rejects(`[{"type":"text_equals","path":"missing.txt","expected":""}]`,"Missing file became empty text");
    assert(!verify(parseJSON(`[{"type":"text_contains","path":"copy.css","expected":"boundary"}]`),["style.css"]).passed,"Untracked file was inspected");
    assert(!verify(parseJSON(`[{"type":"sqlite_rows","path":"data.sqlite","query":"SELECT count(*) FROM jobs","expected":[[1]]}]`),["data.sqlite"]).passed,"Untracked WAL was ignored");
    foreach(query;["DELETE FROM jobs","ATTACH DATABASE ':memory:' AS other","PRAGMA user_version=99","BEGIN","SELECT load_extension('anything')","SELECT datetime('now')","SELECT 1; SELECT 2"])
    {
        auto check=parseJSON(`[{"type":"sqlite_rows","path":"data.sqlite","query":"","expected":[]}]`);check.array[0]["query"]=query;
        assert(!verify(check).passed,"Non-select/multiple/unsafe SQL was accepted: "~query);
    }
    assert(databaseBefore==verificationInputsFingerprint(workspace,JSONValue(["data.sqlite","data.sqlite-wal"])),"Rejected SQL mutated database bytes");
    auto injected=parseJSON(`[{"type":"sqlite_rows","path":"data.sqlite","query":"SELECT id FROM jobs WHERE name=?","parameters":["' OR 1=1 --"],"expected":[]}]`);
    assert(verify(injected).passed,"SQLite parameters were interpreted as SQL");
    JSONValue nativeStep;nativeStep["kind"]="artifacts";nativeStep["assertions"]=assertions;
    JSONValue recipe;recipe["inputs"]=["style.css","copy.css","data.json","data.csv","data.sqlite","data.sqlite-wal"];recipe["steps"]=[nativeStep];
    ChatMessage proof;proof.id="artifact-proof";proof.toolCallId="artifact-call";proof.toolName="verify";proof.toolArgs=recipe.toString();proof.content=passed.output;proof.verificationCheck=passed.check;
    proof.verificationScope=checkoutIdentity(workspace)~"|1";
    RecipeEvidenceCache cache;assert(cache.current(proof,proof.verificationScope),"Native receipt could not be revalidated");
    const identities=checkCommands(proof);assert(identities.length==assertions.array.length,"Native expectations lost failed-check identities");
    write(buildPath(workspace,"copy.css"),"modified");RecipeEvidenceCache changed;
    assert(!changed.current(proof,proof.verificationScope),"Changed artifact retained a current receipt");
    write(buildPath(workspace,"copy.css"),readText(buildPath(workspace,"style.css")));
    auto noChange=parseJSON(recipe.toString());noChange["no_change_needed"]=true;
    assert(!runVerificationRecipe(noChange.toString(),workspace,(JSONValue)=>VerificationRun("",false,false)).passed,"Artifact-only proof bypassed behavioral no-change gate");
    JSONValue command;command["kind"]="tests";command["command"]=parseJSON(`{"program":"actual-project-tests"}`);
    auto mixed=parseJSON(recipe.toString());mixed["steps"]=[nativeStep,command];int actual;
    const mixedResult=runVerificationRecipe(mixed.toString(),workspace,(JSONValue){++actual;return VerificationRun("real checker outcome",false,false,"native tests");});
    assert(mixedResult.passed && actual==1 && satisfiesEvidence(mixedResult.check,["tests"]),mixedResult.output);
    const stale=runVerificationRecipe(mixed.toString(),workspace,(JSONValue){write(buildPath(workspace,"copy.css"),"raced");return VerificationRun("passed",false,false,"native tests");});
    assert(!stale.passed && stale.output.indexOf("stale")>=0,"Input mutation during verification was accepted");
    write(buildPath(workspace,"copy.css"),readText(buildPath(workspace,"style.css")));
    auto client=new OpenCodeClient("http://127.0.0.1:1","");scope(exit)client.closeSession();
    auto batch=scheduleToolBatch(client,1,[OpenCodeToolCall("native-e2e","verify",recipe.toString())],workspace,
        new ToolCancellation(),ChangeContext.init);batch.wait();
    OpenCodeEvent[] events;client.drain(events);OpenCodeEvent event;
    foreach(value;events)if(!value.toolRunning)event=value;
    ChatSession session;session.objective="Repair project code";session.contract.intent="implementation";
    session.verificationStatus="required";session.verificationScope=checkoutIdentity(workspace)~"|1";
    const policy=ToolResultPolicy(false,workspace,workspace,"now",toolWorkspaceRevision(workspace));
    const settlement=settleToolResult(session,event,recipe.toString(),policy);
    const receipt=parseJSON(settlement.message.content)["receipt"];
    assert(settlement.scopedVerification && !settlement.acceptedVerification &&
        receipt["evidenceLevel"].str=="artifact_assertions" && !receipt["coverageComplete"].boolean,
        "Native assertions bypassed a required code execution check: "~settlement.message.content);

    ChatSession ledger;ChatMessage user;user.id="request";user.role="user";user.content="Repair and verify the artifacts.";
    ledger.messages=[user];ledger.activeLeafId=user.id;acceptTaskRequest(ledger,user.content,user.id);
    ledger.verificationScope=checkoutIdentity(workspace)~"|1";
    auto badAssertion=parseJSON(`[{"type":"json_equals","path":"data.json","pointer":"/n","expected":1}]`);
    JSONValue badStep;badStep["kind"]="artifacts";badStep["assertions"]=badAssertion;
    auto badRecipe=parseJSON(recipe.toString());badRecipe["steps"]=[badStep];
    const badResult=runVerificationRecipe(badRecipe.toString(),workspace,(JSONValue)=>VerificationRun.init);
    ChatMessage failure;failure.id="failure";failure.parentId=user.id;failure.role="tool";failure.failed=true;
    failure.toolName="verify";failure.toolCallId="bad-native";failure.toolArgs=badRecipe.toString();failure.content=badResult.output;
    failure.verificationCheck="verify:artifacts";failure.verificationScope=ledger.verificationScope;
    ledger.messages~=failure;ledger.activeLeafId=failure.id;
    auto unrelated=proof;unrelated.id="unrelated";unrelated.parentId=failure.id;unrelated.toolCallId="unrelated";
    // A successful same-category receipt that drops the failed JSON target cannot clear it.
    auto unrelatedStep=parseJSON(nativeStep.toString());unrelatedStep["assertions"]=parseJSON(`[{"type":"text_contains","path":"style.css","expected":"boundary"}]`);
    auto unrelatedRecipe=parseJSON(recipe.toString());unrelatedRecipe["steps"]=[unrelatedStep];
    const unrelatedResult=runVerificationRecipe(unrelatedRecipe.toString(),workspace,(JSONValue)=>VerificationRun.init);
    unrelated.toolArgs=unrelatedRecipe.toString();unrelated.content=unrelatedResult.output;
    ledger.messages~=unrelated;ledger.activeLeafId=unrelated.id;
    assert(executionState(ledger).remaining.indexOf("bad-native")>=0,"An unrelated artifact assertion erased a failed expectation");
    JSONValue revision;revision["failed_call_id"]="bad-native";revision["reason"]="The inline expected integer was a mistaken hypothesis; the independently supplied fixture contains the exact larger integer.";
    auto corrected=parseJSON(recipe.toString());corrected["steps"]=[nativeStep];corrected["check_revisions"]=[revision];
    const correctedResult=runVerificationRecipe(corrected.toString(),workspace,(JSONValue)=>VerificationRun.init);
    string error;
    assert(validatedCheckRevisions(ledger,corrected.toString(),workspace,parseJSON(correctedResult.output),error).array.length==1,error);
    auto correctionEvent=event;correctionEvent.text=correctedResult.output;correctionEvent.toolCallId="corrected-native";
    auto correction=settleToolResult(ledger,correctionEvent,corrected.toString(),policy);
    assert(parseJSON(correction.message.content)["receipt"]["checkRevisionsAccepted"].array.length==1,
        "Scoped artifact correction required unrelated behavioral work before it could resolve the hypothesis");
    correction.message.id="corrected-native";correction.message.parentId=ledger.activeLeafId;
    ledger.messages~=correction.message;ledger.activeLeafId=correction.message.id;
    assert(executionState(ledger).remaining.indexOf("bad-native")<0,"An explicit accepted native correction left the original failure stuck");
    assert(revisableAdHocCheck(failure,user.content),"A model-created native hypothesis could not be corrected explicitly");
    assert(!revisableAdHocCheck(failure,`Use exactly { "expected": 1, "pointer": "/n", "path": "data.json", "type": "json_equals" }`),"A user-specified assertion became revisable");
    assert(!revisableAdHocCheck(failure,`Use exactly { "expected": 1, "pointer": "/n", "path": "./data.json", "type": "json_equals" }`),"A path alias bypassed user-specified assertion protection");
    assert(!revisableAdHocCheck(failure,"A literal unmatched quotation \" precedes this rule: "~badAssertion.array[0].toString()),"Prose quoting hid a user-specified assertion");
    auto savedFailure=failure;savedFailure.toolArgs=`{"recipe":"saved.json"}`;
    assert(!revisableAdHocCheck(savedFailure,user.content),"A saved recipe became revisable");
    auto dropped=parseJSON(corrected.toString());dropped["steps"]=[unrelatedStep];
    validatedCheckRevisions(ledger,dropped.toString(),workspace,parseJSON(unrelatedResult.output),error);
    assert(error.length,"Correction dropped the original assertion target");
    auto duplicateOriginal=parseJSON(badRecipe.toString());
    duplicateOriginal["steps"].array[0]["assertions"].array~=badAssertion.array[0];
    auto duplicateFailure=failure;duplicateFailure.toolArgs=duplicateOriginal.toString();duplicateFailure.id="duplicate-native";
    duplicateFailure.toolCallId="duplicate-native";duplicateFailure.parentId=ledger.activeLeafId;
    ledger.messages~=duplicateFailure;ledger.activeLeafId=duplicateFailure.id;
    auto collapsed=parseJSON(corrected.toString());collapsed["check_revisions"].array[0]["failed_call_id"]="duplicate-native";
    collapsed["steps"].array[0]["assertions"]=JSONValue([assertions.array[3]]);
    const collapsedResult=runVerificationRecipe(collapsed.toString(),workspace,(JSONValue)=>VerificationRun.init);
    assert(collapsedResult.passed,collapsedResult.output);
    validatedCheckRevisions(ledger,collapsed.toString(),workspace,parseJSON(collapsedResult.output),error);
    assert(error.length,"Two native assertions were silently collapsed into one");
    auto wrongSql=parseJSON(`{"inputs":["data.sqlite","data.sqlite-wal"],"steps":[{"kind":"artifacts","assertions":[{"type":"sqlite_rows","path":"data.sqlite","query":"SELECT FROM jobs","expected":[]}]}]}`);
    const wrongSqlResult=runVerificationRecipe(wrongSql.toString(),workspace,(JSONValue)=>VerificationRun.init);
    assert(!wrongSqlResult.passed);
    auto sqlFailure=failure;sqlFailure.toolArgs=wrongSql.toString();sqlFailure.content=wrongSqlResult.output;
    sqlFailure.id="wrong-sql";sqlFailure.toolCallId=sqlFailure.id;sqlFailure.parentId=ledger.activeLeafId;
    ledger.messages~=sqlFailure;ledger.activeLeafId=sqlFailure.id;
    auto fixedSql=parseJSON(wrongSql.toString());fixedSql["steps"].array[0]["assertions"].array[0]["query"]="SELECT id FROM jobs ORDER BY id";
    fixedSql["steps"].array[0]["assertions"].array[0]["expected"]=parseJSON(`[[7]]`);
    auto sqlRevision=JSONValue(revision.object.dup);sqlRevision["failed_call_id"]="wrong-sql";
    fixedSql["check_revisions"]=[sqlRevision];
    const fixedSqlResult=runVerificationRecipe(fixedSql.toString(),workspace,(JSONValue)=>VerificationRun.init);
    assert(fixedSqlResult.passed,fixedSqlResult.output);
    assert(validatedCheckRevisions(ledger,fixedSql.toString(),workspace,parseJSON(fixedSqlResult.output),error).array.length==1,
        "A mistaken inline SQL request became a permanent execution blocker: "~error);

    ChatMessage programFailure=failure;programFailure.id="program-failure";programFailure.parentId=ledger.activeLeafId;
    programFailure.toolCallId="named-tests";programFailure.toolName="run";programFailure.toolArgs=`{"program":"python","args":["-B","-m","unittest"]}`;
    programFailure.verificationCheck="unittest";programFailure.content="AssertionError: actual project behavior failed";
    ledger.messages~=programFailure;ledger.activeLeafId=programFailure.id;
    auto later=proof;later.id="later";later.parentId=programFailure.id;ledger.messages~=later;ledger.activeLeafId=later.id;
    assert(executionState(ledger).remaining.indexOf("named-tests")>=0,"Artifact-only evidence cleared failed program tests");
    auto inlineFailure=programFailure;inlineFailure.id="inline-failure";inlineFailure.parentId=ledger.activeLeafId;
    inlineFailure.toolCallId="inline-behavior";inlineFailure.toolName="verify";
    inlineFailure.toolArgs=`{"inputs":["data.json"],"steps":[{"kind":"tests","command":{"program":"python","args":["-c","assert project_behavior()"]}}]}`;
    inlineFailure.verificationCheck="verify:tests";ledger.messages~=inlineFailure;ledger.activeLeafId=inlineFailure.id;
    auto laundering=parseJSON(corrected.toString());laundering["check_revisions"].array[0]["failed_call_id"]="inline-behavior";
    validatedCheckRevisions(ledger,laundering.toString(),workspace,parseJSON(correctedResult.output),error);
    assert(error.length,"A native-only correction waived an ad hoc behavioral check");

    int polls;
    auto longQuery=parseJSON(`[{"type":"sqlite_rows","path":"data.sqlite","query":"WITH RECURSIVE t(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM t) SELECT count(*) FROM t","expected":[[0]]}]`);
    auto longStep=parseJSON(nativeStep.toString());longStep["assertions"]=longQuery;auto longRecipe=parseJSON(recipe.toString());longRecipe["steps"]=[longStep];
    const interrupted=runVerificationRecipe(longRecipe.toString(),workspace,(JSONValue)=>VerificationRun.init,()=>++polls>200);
    assert(!interrupted.passed && polls>200,"SQLite execution did not honor cancellation");
    bool cancel=true;
    assert(!runVerificationRecipe(recipe.toString(),workspace,(JSONValue)=>VerificationRun.init,()=>cancel).passed,"Cancellation became success");
    writeln("PASS native text/JSON/CSV/digest/byte equality and parameterized SQLite WAL snapshot assertions without command execution");
    writeln("PASS mismatches, precise values, no forged verdict, tracked inputs, SQLite side effects, stale receipts, cancellation and behavioral evidence separation");
}
