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

void addTool(ref ChatSession session, string name, string args = `{}`)
{
    add(session, "tool", name ~ " result", name, args);
}

int main()
{
    ChatSession session;
    add(session, "user", "Implement the requested change.");
    addTool(session, "read", `{"filePath":"a.d"}`);
    assert(!planReminderDue(session), "one investigation result is too early");

    addTool(session, "grep", `{"pattern":"x"}`);
    assert(planReminderDue(session), "the plan reminder must fire after the initial investigation");
    assert(planReminderText().indexOf("update_plan") >= 0);
    assert(planReminderText().indexOf("not a gate") >= 0);
    assert(planReminderText(session).indexOf("initial investigation") >= 0);

    add(session, "user", planReminderText(), "", "", true);
    assert(!planReminderDue(session), "the reminder must not repeat immediately");
    addTool(session, "read", `{"filePath":"b.d"}`);
    addTool(session, "read", `{"filePath":"c.d"}`);
    addTool(session, "read", `{"filePath":"d.d"}`);
    assert(!planReminderDue(session), "a repeat reminder waits for more tool results");
    addTool(session, "read", `{"filePath":"e.d"}`);
    assert(planReminderDue(session), "an ignored reminder must repeat with a stronger request");
    assert(planReminderText(session).indexOf("still have not recorded a plan") >= 0);
    add(session, "user", planReminderText(session), "", "", true);

    session.taskSteps = [TaskStep("Inspect", "completed"), TaskStep("Implement", "in_progress")];
    addTool(session, "update_plan",
        `{"plan":[{"step":"Inspect","status":"completed"},{"step":"Implement","status":"in_progress"}]}`);
    assert(!planReminderDue(session), "a recorded plan silences the initial reminder");
    foreach (i; 0 .. 7)
        addTool(session, "read", `{"filePath":"f` ~ to!string(i) ~ `.d"}`);
    assert(!planReminderDue(session), "plan upkeep waits for a meaningful run of work");
    addTool(session, "read", `{"filePath":"g.d"}`);
    assert(planReminderDue(session), "a stale unfinished plan is reconciled");
    assert(planReminderText(session).indexOf("unfinished steps") >= 0);
    add(session, "user", planReminderText(), "", "", true);
    foreach (i; 0 .. 7)
        addTool(session, "read", `{"filePath":"h` ~ to!string(i) ~ `.d"}`);
    assert(!planReminderDue(session), "an upkeep repeat waits for a meaningful run of work");
    addTool(session, "read", `{"filePath":"h7.d"}`);
    assert(planReminderDue(session), "an ignored upkeep reminder repeats after another run of work");
    add(session, "user", planReminderText(), "", "", true);
    foreach (i; 0 .. 8)
        addTool(session, "read", `{"filePath":"j` ~ to!string(i) ~ `.d"}`);
    assert(planReminderDue(session), "the last bounded upkeep reminder fires after the next run");
    add(session, "user", planReminderText(), "", "", true);
    foreach (i; 0 .. 16)
        addTool(session, "read", `{"filePath":"k` ~ to!string(i) ~ `.d"}`);
    assert(!planReminderDue(session), "reminders stay bounded for one recorded plan revision");

    // A successful plan update starts a fresh bounded budget. Earlier reminders
    // in the same long user turn must not silence upkeep for the new revision.
    session.taskSteps = [TaskStep("Inspect", "completed"), TaskStep("Implement", "in_progress")];
    addTool(session, "update_plan",
        `{"plan":[{"step":"Inspect","status":"completed"},{"step":"Implement","status":"in_progress"}]}`);
    assert(!planReminderDue(session), "an updated plan starts a fresh upkeep window");
    foreach (i; 0 .. 7)
        addTool(session, "read", `{"filePath":"r` ~ to!string(i) ~ `.d"}`);
    assert(!planReminderDue(session), "plan upkeep still waits after an update");
    addTool(session, "read", `{"filePath":"r7.d"}`);
    assert(planReminderDue(session),
        "updating the plan restores upkeep reminders during a long turn");
    assert(planReminderText(session).indexOf("unfinished steps") >= 0);

    // A fully completed plan belongs to the previous request. It cannot silence
    // the reminder for new work, or the next plan is only recorded once that
    // work is already finished.
    ChatSession completedPlan;
    add(completedPlan, "user", "Explain where the next improvements belong.");
    completedPlan.taskSteps = [TaskStep("Inspect", "completed"), TaskStep("Report", "completed")];
    addTool(completedPlan, "read", `{"filePath":"a.d"}`);
    addTool(completedPlan, "grep", `{"pattern":"x"}`);
    assert(planReminderDue(completedPlan), "a completed plan from an earlier request is not a current plan");
    assert(planReminderText(completedPlan).indexOf("existing plan is complete") >= 0);

    ChatSession completedCurrent;
    add(completedCurrent, "user", "Implement and verify.");
    completedCurrent.taskSteps = [TaskStep("Implement", "in_progress")];
    addTool(completedCurrent, "update_plan", `{"plan":[{"id":"step-1","status":"completed"}]}`);
    completedCurrent.taskSteps = [TaskStep("Implement", "completed")];
    assert(!planReminderDue(completedCurrent), "a freshly completed plan stays silent until work continues");
    foreach (i; 0 .. 8)
        addTool(completedCurrent, "read", `{"filePath":"v` ~ to!string(i) ~ `.d"}`);
    assert(planReminderDue(completedCurrent), "work continuing after a completed plan needs a new plan");
    assert(planReminderText(completedCurrent).indexOf("existing plan is complete") >= 0);

    ChatSession shell;
    add(shell, "user", "Investigate the build.");
    addTool(shell, "run", `{"program":"git","args":["status"]}`);
    addTool(shell, "run", `{"program":"dir"}`);
    assert(planReminderDue(shell), "shell investigation counts toward the reminder");

    ChatSession listing;
    add(listing, "user", "Locate the project.");
    addTool(listing, "dshell", `{"command":"dir"}`);
    addTool(listing, "dshell", `{"command":"list","path":"."}`);
    assert(planReminderDue(listing), "dshell inspection counts toward the reminder");

    ChatSession mutate;
    add(mutate, "user", "Change the setting.");
    addTool(mutate, "write", `{"filePath":"a.d"}`);
    assert(planReminderDue(mutate), "changing work without a plan triggers a reminder");
    assert(planReminderText(mutate).indexOf("without a recorded plan") >= 0);

    ChatSession next;
    add(next, "user", "A new request.");
    addTool(next, "read", `{"filePath":"a.d"}`);
    addTool(next, "read", `{"filePath":"b.d"}`);
    assert(planReminderDue(next), "a new user request resets the reminder");

    ChatSession existing;
    existing.taskSteps = [TaskStep("Existing outcome", "in_progress")];
    assert(!planReminderDue(existing), "an existing plan is maintained, not recreated");

    ChatSession flat;
    add(flat, "user", "Do the work.");
    const error = planUpdateError(flat,
        `{"plan":[{"step":"Inspect","status":"completed"},{"step":"Implement","status":"pending"}]}`,
        null);
    assert(error.length == 0, error);

    writeln("PASS natural planning: early reminder, bounded repeats reset per plan revision, mutation and upkeep triggers, flat plan accepted");
    return 0;
}
