module debug_latency;
import auroraopencode.core;
import auroraopencode.controlhistory;
import auroraopencode.requestbuilder : projectRequestMessages;
import std.conv : to;
import std.stdio : writeln;

void append(ref ChatSession session, string role, string text, bool internal = false)
{
    ChatMessage message;
    message.id = "m" ~ to!string(session.messages.length);
    message.parentId = session.activeLeafId;
    message.role = role; message.content = text; message.internal = internal;
    session.messages ~= message; session.activeLeafId = message.id;
}

int main()
{
    ChatSession session;
    append(session, "user", "Original user instruction");
    append(session, "user", durableTaskCheckpointPrefix ~ " user quotation", false);
    foreach (i; 0 .. controlHistoryLimit)
    {
        append(session, "user", durableTaskCheckpointPrefix ~ " old state " ~ to!string(i), true);
        append(session, "assistant", "Historical answer " ~ to!string(i));
    }
    writeln("needed before user: ", controlHistoryCompactionNeeded(session));
    append(session, "user", "A new human request");
    writeln("needed after user: ", controlHistoryCompactionNeeded(session));
    append(session, "user", controlHistoryBoundary, true);
    append(session, "user", durableTaskCheckpointPrefix ~ " current authoritative state", true);
    const wire = projectRequestMessages(session);
    writeln("wire length: ", wire.length, " expected: ", controlHistoryLimit + 4);
    foreach (i, m; wire)
        writeln(i, " ", m.role, " ", m.content.length > 60 ? m.content[0 .. 60] : m.content);
    return 0;
}
