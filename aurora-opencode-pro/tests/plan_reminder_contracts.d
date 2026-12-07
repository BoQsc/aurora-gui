module plan_reminder_contracts;

import auroraopencode.core;
import auroraopencode.planreminder;
import auroraopencode.taskflow : planUpdateError;
import std.conv : to;
import std.stdio : writeln;
import std.string : indexOf;

void add(ref ChatSession session, string role, string content,
    string tool = "", string args = "", bool internal = false)
{
    ChatMessage message;
    message.id = "m" ~ to!string(session.messages.length);
    message.parentId = session.activeLeafId;
    message.role = role;
    message.content = content;
    message.toolName = tool;
    message.toolArgs = args;
    message.internal = internal;
    session.messages ~= message;
    session.activeLeafId = message.id;
}

int main()
{
    ChatSession session;
    add(session, "user", "Implement the requested change.");
    add(session, "tool", "one", "read", `{"filePath":"a.d"}`);
    add(session, "tool", "two", "read", `{"filePath":"b.d"}`);
    assert(!planReminderDue(session), "two investigation results are too early");

    add(session, "tool", "three", "grep", `{"pattern":"x"}`);
    assert(planReminderDue(session), "the plan reminder must fire after initial investigation");

    add(session, "user", planReminderText(), "", "", true);
    assert(!planReminderDue(session), "the reminder must not repeat in the same turn");
    assert(planReminderText().indexOf("update_plan") >= 0);
    assert(planReminderText().indexOf("not a gate") >= 0);

    ChatSession planned;
    add(planned, "user", "Implement the requested change.");
    add(planned, "tool", "one", "read", `{"filePath":"a.d"}`);
    add(planned, "tool", "two", "read", `{"filePath":"b.d"}`);
    add(planned, "tool", "three", "grep", `{"pattern":"x"}`);
    add(planned, "tool", "Plan updated", "update_plan",
        `{"plan":[{"step":"Inspect","status":"completed"},{"step":"Implement","status":"in_progress"}]}`);
    assert(!planReminderDue(planned), "a recorded plan silences the reminder");

    ChatSession next;
    add(next, "user", "A new request.");
    add(next, "tool", "one", "read", `{"filePath":"a.d"}`);
    add(next, "tool", "two", "read", `{"filePath":"b.d"}`);
    add(next, "tool", "three", "read", `{"filePath":"c.d"}`);
    assert(planReminderDue(next), "a new user request resets the reminder");

    ChatSession existing;
    existing.taskSteps = [TaskStep("Existing outcome", "in_progress")];
    assert(!planReminderDue(existing), "an existing plan needs no reminder");

    ChatSession flat;
    add(flat, "user", "Do the work.");
    const error = planUpdateError(flat,
        `{"plan":[{"step":"Inspect","status":"completed"},{"step":"Implement","status":"pending"}]}`,
        null);
    assert(error.length == 0, error);

    writeln("PASS natural planning: investigation reminder, no repetition, flat plan accepted");
    return 0;
}
