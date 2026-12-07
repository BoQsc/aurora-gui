import auroraopencode.core : ChatSession, ChatMessage;
import auroraopencode.requestpolicy : RequestPolicy, prepareAgentRequest;
import auroraopencode.turnpolicy : TurnAction, TurnPolicy, decideTurn;
import std.string : indexOf;

void main()
{
    // 1. Request preparation is plain: the supplied system prompt plus history,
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

    // 2. A normal assistant reply ends the turn by itself.
    ChatMessage user; user.role = "user"; user.content = "hello"; user.id = "u1";
    ChatMessage reply; reply.role = "assistant"; reply.content = "hi";
    reply.id = "a1"; reply.parentId = "u1";
    session.messages ~= user;
    session.messages ~= reply;
    session.activeLeafId = "a1";
    TurnPolicy tp; tp.toolsEnabled = true;
    auto d = decideTurn(session, tp);
    assert(d.action == TurnAction.settle, "a plain reply must settle");
    assert(d.turnStatus == "completed", d.turnStatus);
    assert(d.taskStatus == "completed", d.taskStatus);
    assert(d.guidance.length == 0, "no invented guidance");

    // 3. Stop and queued user steering remain explicit boundaries.
    tp.cancelled = true;
    auto c = decideTurn(session, tp);
    assert(c.action == TurnAction.interrupted, "cancel must interrupt");

    tp.cancelled = false;
    session.queuedGuidance ~= "keep going";
    auto g = decideTurn(session, tp);
    assert(g.action == TurnAction.applySteering, "queued user guidance must apply");
}
