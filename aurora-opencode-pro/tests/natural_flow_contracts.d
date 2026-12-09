module natural_flow_contracts;

import auroraopencode.core : ChatSession, ChatMessage, TaskStep;
import auroraopencode.requestpolicy : RequestPolicy, prepareAgentRequest;
import auroraopencode.turnpolicy : TurnAction, TurnPolicy, decideTurn;
import std.stdio : writeln;
import std.string : indexOf;

void main()
{
    // Request preparation is plain: the supplied system prompt plus history,
    // with none of the removed case-specific injections.
    ChatSession session;
    RequestPolicy policy;
    policy.toolsEnabled = false;
    policy.baseSystemPrompt = "BASE";
    auto prepared = prepareAgentRequest(session, policy);
    assert(prepared.messages.length == 1, "expected one system message");
    const text = prepared.messages[0].content;
    assert(text == "BASE", text);
    assert(text.indexOf("Current answer contract") < 0);
    assert(text.indexOf("Select the next grounded operation") < 0);
    assert(text.indexOf("Completion handoff") < 0);
    assert(text.indexOf("Current native task state") < 0);
    assert(!prepared.operationDispatch);

    // A normal assistant reply ends the turn by itself.
    ChatMessage user; user.role = "user"; user.content = "hello"; user.id = "u1";
    ChatMessage reply; reply.role = "assistant"; reply.content = "hi";
    reply.id = "a1"; reply.parentId = "u1";
    session.messages ~= user;
    session.messages ~= reply;
    session.activeLeafId = "a1";
    TurnPolicy turn; turn.toolsEnabled = true;
    auto decision = decideTurn(session, turn);
    assert(decision.action == TurnAction.settle, "a plain reply must settle");
    assert(decision.turnStatus == "completed", decision.turnStatus);
    assert(decision.taskStatus == "completed", decision.taskStatus);
    assert(decision.guidance.length == 0, "no invented guidance");

    // A delivered reply must not walk away from the plan it recorded for this
    // request. While rows remain open the turn gets the bounded continuation
    // rounds, then settles with the task still active for Continue. Before this
    // was wired, the reply ended the turn and the next request inherited a
    // stale checklist.
    ChatSession planned;
    ChatMessage planRequest; planRequest.id = "p1"; planRequest.role = "user";
    planRequest.content = "Implement the parser and verify it.";
    ChatMessage planRecorded; planRecorded.id = "pt1"; planRecorded.parentId = "p1";
    planRecorded.role = "tool"; planRecorded.toolName = "update_plan";
    planRecorded.toolCallId = "call-plan"; planRecorded.content = "Plan updated";
    ChatMessage planReply; planReply.id = "pa1"; planReply.parentId = "pt1";
    planReply.role = "assistant"; planReply.content = "The parser is updated.";
    planned.messages = [planRequest, planRecorded, planReply];
    planned.activeLeafId = "pa1";
    planned.taskSteps = [TaskStep("Update the parser", "completed", "edit", "edit"),
        TaskStep("Run the parser tests", "pending", "verify", "verify")];
    auto openPlan = decideTurn(planned, turn);
    assert(openPlan.action == TurnAction.request,
        "A reply with an open recorded plan settled the turn");
    assert(openPlan.guidance.indexOf("Plan continuation: unfinished steps") == 0,
        "The continuation did not carry the bounded plan marker: " ~ openPlan.guidance);
    assert(openPlan.guidance.indexOf("Run the parser tests") >= 0,
        "The continuation did not name the open step");
    assert(openPlan.guidance.indexOf("narrows the scope") < 0,
        "An ordinary request was described as a scope change");
    ChatMessage continuation; continuation.role = "user"; continuation.internal = true;
    continuation.id = "p2"; continuation.parentId = "pa1"; continuation.content = openPlan.guidance;
    ChatMessage secondReply; secondReply.id = "pa2"; secondReply.parentId = "p2";
    secondReply.role = "assistant"; secondReply.content = "The tests are still pending.";
    planned.messages ~= continuation; planned.messages ~= secondReply;
    planned.activeLeafId = "pa2";
    auto repeated = decideTurn(planned, turn);
    assert(repeated.action == TurnAction.request,
        "The first ignored continuation was not repeated");
    ChatMessage finalContinuation; finalContinuation.role = "user"; finalContinuation.internal = true;
    finalContinuation.id = "p3"; finalContinuation.parentId = "pa2";
    finalContinuation.content = repeated.guidance;
    ChatMessage finalReply; finalReply.id = "pa3"; finalReply.parentId = "p3";
    finalReply.role = "assistant"; finalReply.content = "I am stopping here.";
    planned.messages ~= finalContinuation; planned.messages ~= finalReply;
    planned.activeLeafId = "pa3";
    auto capped = decideTurn(planned, turn);
    assert(capped.action == TurnAction.settle,
        "The plan continuation must stay bounded");
    assert(capped.taskStatus == "active",
        "An open plan settled as completed");

    // A completed plan, and a direct question, still settle immediately.
    ChatSession done;
    done.messages = [planRequest, planRecorded, planReply];
    done.activeLeafId = "pa1";
    done.taskSteps = [TaskStep("Update the parser", "completed", "edit", "edit"),
        TaskStep("Run the parser tests", "completed", "verify", "verify")];
    assert(decideTurn(done, turn).action == TurnAction.settle,
        "A completed plan blocked settlement");
    ChatSession asked;
    ChatMessage question; question.id = "q1"; question.role = "user";
    question.content = "What does the parser do?";
    ChatMessage questionPlan; questionPlan.id = "qt1"; questionPlan.parentId = "q1";
    questionPlan.role = "tool"; questionPlan.toolName = "update_plan";
    questionPlan.toolCallId = "call-question-plan"; questionPlan.content = "Plan updated";
    ChatMessage answer; answer.id = "qa1"; answer.parentId = "qt1";
    answer.role = "assistant"; answer.content = "It parses the input.";
    asked.messages = [question, questionPlan, answer]; asked.activeLeafId = "qa1";
    asked.taskSteps = [TaskStep("Update the parser", "completed", "edit", "edit"),
        TaskStep("Run the parser tests", "pending", "verify", "verify")];
    assert(decideTurn(asked, turn).action == TurnAction.settle,
        "A direct question was turned into another work round");
    // A checklist restored from an earlier turn is the same task's plan, so it
    // is enforced too; abandoning it was the reported stale-plan ending.
    ChatSession restored;
    restored.messages = [planRequest, planReply];
    restored.activeLeafId = "pa1";
    restored.taskSteps = [TaskStep("Update the parser", "completed", "edit", "edit"),
        TaskStep("Run the parser tests", "pending", "verify", "verify")];
    const restoredDecision = decideTurn(restored, turn);
    assert(restoredDecision.action == TurnAction.request &&
        restoredDecision.guidance.indexOf("Plan continuation: unfinished steps") == 0,
        "A plan from an earlier turn was abandoned at settle");

    // A scope change must reconcile stale outcomes, not carry them beside the
    // new work (the reported old Pro step).
    ChatSession narrowed;
    ChatMessage narrowedRequest; narrowedRequest.id = "n1"; narrowedRequest.role = "user";
    narrowedRequest.content = "Leave Aurora OpenCode Pro alone; finish the Lite widget alignment.";
    ChatMessage narrowedReply; narrowedReply.id = "na1"; narrowedReply.parentId = "n1";
    narrowedReply.role = "assistant"; narrowedReply.content = "The Lite alignment is done.";
    narrowed.messages = [narrowedRequest, narrowedReply];
    narrowed.activeLeafId = "na1";
    narrowed.taskSteps = [TaskStep("Align the Lite widgets", "pending", "align", "edit")];
    const narrowedDecision = decideTurn(narrowed, turn);
    assert(narrowedDecision.action == TurnAction.request &&
        narrowedDecision.guidance.indexOf("narrows the scope") >= 0,
        "A scope change did not ask to reconcile stale outcomes: " ~ narrowedDecision.guidance);

    // Stop and queued steering remain explicit user boundaries.
    turn.cancelled = true;
    assert(decideTurn(session, turn).action == TurnAction.interrupted, "cancel must interrupt");

    turn.cancelled = false;
    session.queuedGuidance ~= "keep going";
    assert(decideTurn(session, turn).action == TurnAction.applySteering,
        "queued user guidance must apply");

    writeln("PASS natural flow: plain request, model-owned settlement, explicit user boundaries");
}
