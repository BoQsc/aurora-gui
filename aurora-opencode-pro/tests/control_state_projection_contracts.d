module control_state_projection_contracts;

import auroraopencode.core;
import auroraopencode.controlhistory;
import auroraopencode.requestbuilder : projectRequestMessages;
import auroraopencode.taskcontinuation : taskContinuationMarker;
import std.conv : to;
import std.stdio : writeln;
import std.string : indexOf, startsWith;

private ChatMessage add(ref ChatSession session, string role, string content,
    bool internal = false)
{
    ChatMessage message;
    message.id = "m" ~ to!string(session.messages.length);
    message.parentId = session.activeLeafId;
    message.role = role;
    message.content = content;
    message.internal = internal;
    session.messages ~= message;
    session.activeLeafId = message.id;
    return message;
}

private bool hasContent(const ChatRequestMessage[] messages, string fragment)
{
    foreach (message; messages)
        if (message.content.indexOf(fragment) >= 0) return true;
    return false;
}

int main()
{
    ChatSession session;
    add(session, "user", "Implement the feature.");
    add(session, "user", durableTaskCheckpointPrefix ~ " state-0", true);
    add(session, "user", taskContinuationMarker ~ " continuation-0", true);
    add(session, "user", progressGuidancePrefix ~ " guidance-0", true);

    // A real tool envelope must survive the control-state dedupe intact.
    ChatMessage call;
    call.id = "m" ~ to!string(session.messages.length);
    call.parentId = session.activeLeafId;
    call.role = "assistant";
    call.toolCalls = [OpenCodeToolCall("call-1", "read", `{"filePath":"a.txt"}`)];
    session.messages ~= call;
    session.activeLeafId = call.id;
    auto result = add(session, "tool", "file contents");
    session.messages[$ - 1].toolCallId = "call-1";
    session.messages[$ - 1].toolName = "read";

    // Control records written before the assistant's reply are history. The
    // current task state is a fresh request-time projection, so replaying an
    // earlier checkpoint would duplicate it and rewrite the cacheable prefix.
    // The saved transcript keeps them; the wire does not.
    const livePrefix = projectRequestMessages(session);
    assert(livePrefix.length == 3,
        "unexpected live wire length " ~ to!string(livePrefix.length));
    assert(livePrefix[0].role == "user" &&
        livePrefix[0].content == "Implement the feature.");
    assert(livePrefix[1].role == "assistant" && livePrefix[1].toolCalls.length == 1 &&
        livePrefix[1].toolCalls[0].id == "call-1");
    assert(livePrefix[2].role == "tool" && livePrefix[2].toolCallId == "call-1" &&
        livePrefix[2].content == "file contents");
    assert(!hasContent(livePrefix, "state-0") &&
        !hasContent(livePrefix, "continuation-0") &&
        !hasContent(livePrefix, "guidance-0"),
        "superseded control state reached the provider");

    add(session, "user", durableTaskCheckpointPrefix ~ " state-1", true);
    add(session, "user", taskContinuationMarker ~ " continuation-1", true);
    add(session, "user", progressGuidancePrefix ~ " guidance-1", true);

    const before = session.messages.length;
    const wire = projectRequestMessages(session);

    // The newest trailing control opens this automatic turn. It must be a user
    // message so the request never ends on the assistant's own answer, and the
    // superseded copies must not stack behind it.
    assert(wire.length == 4, "unexpected wire length " ~ to!string(wire.length));
    assert(wire[0].role == "user" && wire[0].content == "Implement the feature.");
    assert(wire[1].role == "assistant" && wire[1].toolCalls.length == 1 &&
        wire[1].toolCalls[0].id == "call-1");
    assert(wire[2].role == "tool" && wire[2].toolCallId == "call-1" &&
        wire[2].content == "file contents");
    assert(wire[$ - 1].role == "user" &&
        wire[$ - 1].content.startsWith("Internal agent-control instruction:") &&
        wire[$ - 1].content.indexOf("guidance-1") >= 0,
        "the automatic turn had no user instruction on the wire");
    foreach (i, message; livePrefix)
        assert(wire[i].role == message.role && wire[i].content == message.content,
            "the live request prefix was rewritten by the next tool round");
    assert(!hasContent(wire, "state-1") && !hasContent(wire, "continuation-1"),
        "superseded controls stacked behind the live instruction");
    assert(session.messages.length == before,
        "projection must not delete stored control history");

    // A fresh human request owns the turn even when checkpoint controls follow
    // it: the human's words are the instruction, not the application's notes.
    add(session, "user", "Now verify it.");
    add(session, "user", durableTaskCheckpointPrefix ~ " state-2", true);
    add(session, "user", taskContinuationMarker ~ " continuation-2", true);
    add(session, "user", progressGuidancePrefix ~ " guidance-2", true);
    const next = projectRequestMessages(session);
    assert(next.length == 4, "unexpected next wire length " ~ to!string(next.length));
    assert(!hasContent(next, "state-1") && !hasContent(next, "continuation-1") &&
        !hasContent(next, "guidance-1") && !hasContent(next, "state-2") &&
        !hasContent(next, "continuation-2") && !hasContent(next, "guidance-2"),
        "prior-turn controls leaked into the new turn");
    assert(next[0].content == "Implement the feature." &&
        next[1].content == "" && next[2].content == "file contents" &&
        next[3].content == "Now verify it." && next[3].role == "user",
        "ordinary history changed");

    // A goal resume after the assistant's answer is the exact reported dead
    // end: the checkpoint appended after it must not hide the instruction, and
    // the turn must reach the provider as a user message.
    ChatSession resumed;
    add(resumed, "user", "Fix the flicker.");
    add(resumed, "assistant", "Nothing further changed. I'm waiting.");
    add(resumed, "user", "The user resumed the saved persistent goal.\n" ~
        "Persistent goal continuation: Fix the flicker.\n" ~
        "Take the next concrete action.", true);
    add(resumed, "user", durableTaskCheckpointPrefix ~ " state-resume", true);
    const resume = projectRequestMessages(resumed);
    assert(resume.length == 3, "unexpected resume wire length " ~ to!string(resume.length));
    assert(resume[$ - 1].role == "user" &&
        resume[$ - 1].content.startsWith("Internal agent-control instruction:") &&
        resume[$ - 1].content.indexOf("resumed the saved persistent goal") >= 0 &&
        !hasContent(resume, "state-resume"),
        "the resumed goal turn had no user instruction on the wire");

    // Historical controls stay bounded: they are saved, never stacked into the
    // live request or mistaken for a new turn.
    ChatSession streak;
    add(streak, "user", "Implement the feature.");
    foreach (i; 0 .. controlHistoryLimit)
        add(streak, "user", durableTaskCheckpointPrefix ~ " old-" ~ to!string(i), true);
    const atLimit = projectRequestMessages(streak);
    assert(atLimit.length == 1 && atLimit[0].content == "Implement the feature.",
        "historical checkpoints stacked into the live request");
    add(streak, "assistant", "Working.");
    add(streak, "user", durableTaskCheckpointPrefix ~ " newest", true);
    const bounded = projectRequestMessages(streak);
    assert(bounded.length == 2 && bounded[1].content == "Working." &&
        !hasContent(bounded, "newest"),
        "a trailing task checkpoint was mistaken for a live instruction");

    writeln("PASS superseded control state stays saved but off the wire; the live automatic turn keeps a user instruction");
    return 0;
}
