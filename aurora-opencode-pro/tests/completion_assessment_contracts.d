module completion_assessment_contracts;

import auroraopencode.core;
import auroraopencode.opencode_client : OpenCodeEvent;
import auroraopencode.taskflow : acceptTaskRequest;
import auroraopencode.taskpolicy : verificationScope;
import auroraopencode.taskstate : completionAssessmentLimit, openCompletionAssessment,
    taskControlError;
import auroraopencode.toolsettlement;
import auroraopencode.verificationrecipe : runVerificationRecipe, VerificationRun;
import std.conv : to;
import std.file : mkdirRecurse, write;
import std.json : JSONValue, parseJSON;
import std.path : absolutePath;
import std.stdio : writeln;
import std.string : indexOf;

string workspace, checkedArguments, checkedOutput;

void add(ref ChatSession s, ChatMessage m)
{
    if (!m.id.length) m.id = "fixture-" ~ to!string(s.messages.length);
    m.parentId = s.activeLeafId; s.activeLeafId = m.id; s.messages ~= m;
}
void user(ref ChatSession s, string text)
{
    ChatMessage m; m.role = "user"; m.content = text; add(s, m);
    acceptTaskRequest(s, text, s.activeLeafId);
}
void tool(ref ChatSession s, string name, string text, string arguments = "{}", bool checked = false)
{
    OpenCodeEvent event; event.toolName = name; event.toolCallId = "call-" ~ to!string(s.messages.length);
    event.text = text;
    if (checked)
    {
        event.verificationWorkspace = workspace; event.verificationPassed = true;
        event.verificationExitCode = 0; event.verificationCheck = "verify:tests";
    }
    const oldStatus = s.verificationStatus, oldScope = s.verificationScope;
    const p = ToolResultPolicy(false, workspace, workspace, "now", 1);
    auto settled = settleToolResult(s, event, arguments, p);
    assert(!settled.message.failed, settled.message.content);
    add(s, settled.message);
    advanceToolTaskState(s, settled, event, arguments, oldStatus, oldScope);
}
/// A completion the native owner rejected. Production stores the validation
/// message on the failed tool result, exactly as this fixture does.
void reject(ref ChatSession s, string reason)
{
    ChatMessage m; m.role = "tool"; m.toolName = "task"; m.failed = true;
    m.content = reason; m.toolArgs = `{"action":"complete"}`;
    m.toolCallId = "rejected-" ~ to!string(s.messages.length);
    add(s, m);
}
ChatSession delivered()
{
    ChatSession s; s.id = "completion-assessment";
    user(s, "Write the terminology document and verify the delivered document.");
    s.contract.workspace = workspace;
    s.verificationScope = verificationScope(workspace, 1);
    tool(s, "edit", "Wrote glossary.md.", `{"filePath":"deliverable.txt"}`);
    tool(s, "verify", checkedOutput, checkedArguments, true);
    assert(s.verificationStatus == "passed", s.verificationStatus);
    return s;
}

int main()
{
    workspace = absolutePath("completion-assessment-workspace"); mkdirRecurse(workspace);
    write(absolutePath("completion-assessment-workspace/deliverable.txt"), "delivered document bytes");
    checkedArguments = `{"inputs":["deliverable.txt"],"steps":[{"kind":"tests","command":{"program":"fixture-checker"}}]}`;
    const checked = runVerificationRecipe(checkedArguments, workspace,
        (JSONValue) => VerificationRun("Fixture behavior checked", false, false));
    assert(checked.passed, checked.output); checkedOutput = checked.output;

    import task_delivery_support : deliveryAssessment;
    auto s = delivered();
    const editCall = s.messages[2].toolCallId;
    assert(editCall.length);
    auto assessment = deliveryAssessment(s, editCall);
    assert(taskControlError(s, assessment.toString()).length == 0,
        "A valid assessment citing a real observation was rejected: " ~ taskControlError(s, assessment.toString()));

    // Models naturally append an explanation to an observation id. A citation
    // that starts with a real successful observation id is still grounded in
    // that observation; the rejected retries in the reported conversation were
    // exactly "call_xxx: description" strings.
    auto annotated = parseJSON(assessment.toString());
    annotated["coverage"][0]["evidence"] = JSONValue([editCall ~ ": wrote deliverable.txt"]);
    annotated["review"]["evidence"] = JSONValue(["`" ~ editCall ~ "` — edit result"]);
    const annotatedError = taskControlError(s, annotated.toString());
    assert(annotatedError.length == 0,
        "An observation id with a trailing explanation was rejected: " ~ annotatedError);

    // A citation that names no real observation still fails and names both the
    // rejected citation and the ids a retry would accept.
    auto unknown = parseJSON(assessment.toString());
    unknown["coverage"][0]["evidence"] = JSONValue(["call_missing: claimed observation"]);
    const unknownError = taskControlError(s, unknown.toString());
    assert(unknownError.indexOf("Coverage evidence") >= 0 &&
        unknownError.indexOf("call_missing") >= 0 && unknownError.indexOf(editCall) >= 0,
        "An unknown coverage citation did not name the citation and citable ids: " ~ unknownError);

    // A review finding is a schema field that must be empty; an open finding
    // belongs in remaining. Wording the rule only as "unresolved findings
    // prevent completion" had the model resubmit its actual findings.
    // JSONValue assignment shares its backing storage; each case needs its own
    // document or an earlier edit rewrites the later ones.
    auto finding = parseJSON(assessment.toString());
    finding["review"]["findings"] = JSONValue(["The seed domain is a placeholder."]);
    const findingError = taskControlError(s, finding.toString());
    assert(findingError.indexOf("remaining") >= 0,
        "A finding rejection must say where an open finding goes: " ~ findingError);

    // Evidence is cited by opaque message id. The rejection must name the ids
    // it accepts, or the same call fails again with no new information.
    auto prose = parseJSON(assessment.toString());
    prose["review"]["evidence"] = JSONValue(["glossary.md lines 1-15"]);
    prose["coverage"][0]["evidence"] = JSONValue(["glossary.md lines 1-15"]);
    const proseError = taskControlError(s, prose.toString());
    assert(proseError.indexOf("actual successful observations") >= 0, proseError);
    assert(proseError.indexOf(editCall) >= 0,
        "The evidence rejection named no citable observation id: " ~ proseError);

    // A completion that omitted `remaining` and `review` used to hear only
    // "Keep unfinished outcomes open", so its retry dropped coverage instead
    // of adding remaining:[]. The refusal names the missing field and reports
    // every malformed completion field in one response.
    auto shape = parseJSON(assessment.toString());
    shape.object.remove("remaining");
    shape.object.remove("review");
    const shapeError = taskControlError(s, shape.toString());
    assert(shapeError.indexOf("remaining:[]") >= 0,
        "An omitted remaining field did not name the field: " ~ shapeError);
    assert(shapeError.indexOf("review") >= 0,
        "A missing review was not reported together with remaining: " ~ shapeError);
    assert(shapeError.indexOf("Keep unfinished outcomes open") < 0,
        "An omitted remaining field was reported as unfinished work: " ~ shapeError);
    auto shapeCoverage = parseJSON(assessment.toString());
    shapeCoverage.object.remove("remaining");
    shapeCoverage["coverage"] = JSONValue("not an array");
    const combinedError = taskControlError(s, shapeCoverage.toString());
    assert(combinedError.indexOf("remaining:[]") >= 0 && combinedError.indexOf("coverage") >= 0,
        "Combined completion shape problems were not reported together: " ~ combinedError);

    // The natural loop's repair round is the tool result itself: a verify call
    // that carries a rejected delivery assessment keeps its own success but
    // appends the exact objection, which is what the next model round reads.
    auto repair = delivered();
    auto rejectedDelivery = parseJSON(assessment.toString());
    rejectedDelivery["evidence"] = JSONValue(["glossary.md lines 1-15"]);
    rejectedDelivery["coverage"][0]["evidence"] = JSONValue(["glossary.md lines 1-15"]);
    rejectedDelivery["review"]["evidence"] = JSONValue(["glossary.md lines 1-15"]);
    auto verifyArguments = parseJSON(checkedArguments);
    verifyArguments["delivery"] = rejectedDelivery;
    tool(repair, "verify", checkedOutput, verifyArguments.toString(), true);
    const repairResult = repair.messages[$ - 1].content;
    assert(repairResult.indexOf("Delivery assessment remains open") >= 0,
        "A rejected assessment left no objection for the repair round: " ~ repairResult);
    assert(repairResult.indexOf("actual successful observations") >= 0,
        "The visible objection lost its cause: " ~ repairResult);

    // A series of rejections is retained as one outstanding objection instead
    // of an endless repair loop; a new user message starts a fresh interval.
    auto stuck = delivered();
    const rejection = "Review evidence must name actual successful observations. ";
    foreach (i; 0 .. completionAssessmentLimit - 1)
    {
        reject(stuck, rejection ~ to!string(i));
        assert(openCompletionAssessment(stuck).length == 0);
    }
    reject(stuck, rejection ~ "last");
    assert(openCompletionAssessment(stuck).length,
        "Repeated assessment rejections were not counted");
    assert(openCompletionAssessment(stuck).indexOf("actual successful observations") >= 0,
        "The outstanding objection lost its cause");

    // A saved scope or dependency changed the contract; the interval restarts.
    auto resumed = delivered();
    foreach (_; 0 .. completionAssessmentLimit) reject(resumed, rejection);
    assert(openCompletionAssessment(resumed).length);
    user(resumed, "Continue and finish the delivery.");
    assert(openCompletionAssessment(resumed).length == 0,
        "A new user message did not start a fresh assessment interval");

    writeln("PASS actionable assessment rejections and bounded delivery recovery");
    return 0;
}
