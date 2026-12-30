module announced_action_contracts;

import auroraopencode.core : ChatMessage, ChatSession, OpenCodeToolCall;
import auroraopencode.turnpolicy : TurnAction, TurnPolicy, announcesPendingAction, decideTurn;
import std.conv : to;
import std.stdio : writeln;
import std.string : indexOf;

private void appendMessage(ref ChatSession session, string role, string content,
    bool internal = false)
{
    ChatMessage message;
    message.id = "message-" ~ to!string(session.messages.length);
    message.parentId = session.activeLeafId;
    message.role = role;
    message.content = content;
    message.internal = internal;
    session.messages ~= message;
    session.activeLeafId = message.id;
}

int main()
{
    TurnPolicy turn;
    turn.toolsEnabled = true;

    // Regression: the model narrated the immediate click ("Clicking ... now.")
    // and stopped with no tool call. The turn must continue into the actual
    // tool round instead of settling on the narration.
    ChatSession narrated;
    appendMessage(narrated, "user", "Let's see if you could type boqsc in search");
    appendMessage(narrated, "assistant", "Clicking the Reddit search box in ghost mode now.");
    auto decision = decideTurn(narrated, turn);
    assert(decision.action == TurnAction.request,
        "a narrated action without a tool call settled the turn");
    assert(decision.turnStatus == "running" && decision.taskStatus == "active",
        "an announced action was marked settled");
    assert(decision.guidance.indexOf("called no tool") >= 0, decision.guidance);

    // The guidance is recorded internally and the model narrates again. It
    // spends the bounded second recovery round, then settles instead of looping.
    appendMessage(narrated, "user", decision.guidance, true);
    appendMessage(narrated, "assistant",
        "The search box is visible. I'll click it with a virtual click, then type `boqsc`.");
    auto second = decideTurn(narrated, turn);
    assert(second.action == TurnAction.request, "the second announced action did not continue");
    appendMessage(narrated, "user", second.guidance, true);
    appendMessage(narrated, "assistant", "Typing boqsc in the search box now.");
    auto exhausted = decideTurn(narrated, turn);
    assert(exhausted.action == TurnAction.settle,
        "announcement recovery looped past its bounded budget");

    // When the announced tool call actually arrives, it is the normal tool
    // round; recovery neither runs nor adds guidance.
    ChatSession resumed;
    appendMessage(resumed, "user", "Let's see if you could type boqsc in search");
    appendMessage(resumed, "assistant", "I'll check the current screen.");
    auto recovering = decideTurn(resumed, turn);
    assert(recovering.action == TurnAction.request);
    appendMessage(resumed, "user", recovering.guidance, true);
    ChatMessage call;
    call.id = "message-call";
    call.parentId = resumed.activeLeafId;
    call.role = "assistant";
    call.content = "Clicking the Reddit search box in ghost mode now.";
    call.toolCalls = [OpenCodeToolCall("call-click", "computer", `{"action":"click"}`)];
    resumed.messages ~= call;
    resumed.activeLeafId = call.id;
    auto toolRound = decideTurn(resumed, turn);
    assert(toolRound.action == TurnAction.request && toolRound.guidance.length == 0 &&
        toolRound.status == "Running tools…",
        "a real tool call was treated as announcement recovery");

    // Ordinary answers and closing courtesies stay final answers.
    foreach (text; ["Hello.", "The parser is fixed and all tests pass.",
            "Let me know if you need anything else.",
            "I'll be happy to help with anything else.",
            "Done for now."])
    {
        ChatSession ordinary;
        appendMessage(ordinary, "user", "Say hello.");
        appendMessage(ordinary, "assistant", text);
        assert(decideTurn(ordinary, turn).action == TurnAction.settle,
            "an ordinary answer was mistaken for an announced action: " ~ text);
    }

    // With tools disabled there is no tool round to continue into.
    ChatSession noTools;
    appendMessage(noTools, "user", "Click the button.");
    appendMessage(noTools, "assistant", "Clicking the button now.");
    TurnPolicy disabled;
    disabled.toolsEnabled = false;
    assert(decideTurn(noTools, disabled).action == TurnAction.settle,
        "a tool-free session continued into an unavailable tool round");

    // An active goal owns its continuation boundary; the ordinary announcement
    // recovery must not override goal recovery.
    ChatSession goal;
    appendMessage(goal, "user", "Click the button.");
    appendMessage(goal, "assistant", "Clicking the button now.");
    goal.goal = "Click the button.";
    goal.goalStatus = "active";
    auto goalDecision = decideTurn(goal, turn);
    assert(goalDecision.guidance.indexOf("called no tool") < 0,
        "ordinary announcement recovery overrode goal recovery");

    // Detector boundaries.
    assert(announcesPendingAction("Clicking the Reddit search box in ghost mode now."));
    assert(announcesPendingAction("The box is visible. I'll click it now."));
    assert(announcesPendingAction("Let me check the window first."));
    assert(!announcesPendingAction("The tests pass now."));
    assert(!announcesPendingAction("Let me know if you need anything else."));
    assert(!announcesPendingAction("```\nI'll click it now.\n```"));
    assert(!announcesPendingAction("| Action | Status |\n| Click | Done |"));

    writeln("PASS announced actions without a tool call continue into the tool round");
    return 0;
}