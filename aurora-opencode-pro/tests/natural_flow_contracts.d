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

    // A delivered reply settles. An open checklist stays recorded as active
    // unfinished work for the user's Continue action, never an automatic new
    // round after the final answer.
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
    assert(openPlan.action == TurnAction.settle,
        "A final reply auto-started another round for its open plan");
    assert(openPlan.taskStatus == "active",
        "An open plan settled as completed");
    assert(openPlan.guidance.length == 0,
        "A settled reply carried an automatic continuation: " ~ openPlan.guidance);
    assert(planned.messages.length == 3,
        "A hidden continuation was appended after the final reply");
    assert(decideTurn(planned, turn).action == TurnAction.settle,
        "An open plan restarted without new user input");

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
    // An open checklist restored from an earlier turn still marks the task as
    // unfinished, but does not restart the settled turn on its own.
    ChatSession restored;
    restored.messages = [planRequest, planReply];
    restored.activeLeafId = "pa1";
    restored.taskSteps = [TaskStep("Update the parser", "completed", "edit", "edit"),
        TaskStep("Run the parser tests", "pending", "verify", "verify")];
    const restoredDecision = decideTurn(restored, turn);
    assert(restoredDecision.action == TurnAction.settle &&
        restoredDecision.taskStatus == "active" &&
        restoredDecision.guidance.length == 0,
        "A plan from an earlier turn settled completed or auto-restarted");

    // A scope change also settles the reply while keeping the open checklist
    // active for an explicit Continue.
    ChatSession narrowed;
    ChatMessage narrowedRequest; narrowedRequest.id = "n1"; narrowedRequest.role = "user";
    narrowedRequest.content = "Leave Aurora OpenCode Pro alone; finish the Lite widget alignment.";
    ChatMessage narrowedReply; narrowedReply.id = "na1"; narrowedReply.parentId = "n1";
    narrowedReply.role = "assistant"; narrowedReply.content = "The Lite alignment is done.";
    narrowed.messages = [narrowedRequest, narrowedReply];
    narrowed.activeLeafId = "na1";
    narrowed.taskSteps = [TaskStep("Align the Lite widgets", "pending", "align", "edit")];
    const narrowedDecision = decideTurn(narrowed, turn);
    assert(narrowedDecision.action == TurnAction.settle &&
        narrowedDecision.taskStatus == "active" &&
        narrowedDecision.guidance.length == 0,
        "A scope change auto-started another round or settled completed");

    // Stop and queued steering remain explicit user boundaries.
    turn.cancelled = true;
    assert(decideTurn(session, turn).action == TurnAction.interrupted, "cancel must interrupt");

    turn.cancelled = false;
    session.queuedGuidance ~= "keep going";
    assert(decideTurn(session, turn).action == TurnAction.applySteering,
        "queued user guidance must apply");

    writeln("PASS natural flow: plain request, model-owned settlement, explicit user boundaries");
}
