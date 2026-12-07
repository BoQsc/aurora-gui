module natural_flow_contracts;

import auroraopencode.core : ChatSession, ChatMessage;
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

    // Stop and queued steering remain explicit user boundaries.
    turn.cancelled = true;
    assert(decideTurn(session, turn).action == TurnAction.interrupted, "cancel must interrupt");

    turn.cancelled = false;
    session.queuedGuidance ~= "keep going";
    assert(decideTurn(session, turn).action == TurnAction.applySteering,
        "queued user guidance must apply");

    writeln("PASS natural flow: plain request, model-owned settlement, explicit user boundaries");
}
