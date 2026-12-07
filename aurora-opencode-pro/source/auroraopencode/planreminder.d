module auroraopencode.planreminder;

import auroraopencode.core : ChatSession, ChatMessage, activeMessagePath;
import std.string : indexOf, startsWith;

enum planReminderMarker = "Planning reminder: ";
enum planReminderAfterInvestigations = 3;

private bool investigationTool(string name, string arguments)
{
    switch (name)
    {
        case "read", "grep", "glob", "list", "read_plan", "read_history",
            "process", "tool_status", "environment", "webfetch", "websearch":
            return true;
        case "dshell":
            return arguments.indexOf("\"list\"") >= 0 || arguments.indexOf(" list") >= 0;
        default:
            return false;
    }
}

struct PlanTurnState
{
    int investigations;
    bool planRecorded, reminderSent;
}

/// Count the current user turn only. A new real request resets the reminder.
PlanTurnState planTurnState(const ref ChatSession session)
{
    PlanTurnState result;
    foreach (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.role == "user" && !message.internal)
        {
            result = PlanTurnState.init;
            continue;
        }
        if (message.internal && message.role == "user" &&
            message.content.startsWith(planReminderMarker))
        {
            result.reminderSent = true;
            continue;
        }
        if (message.role != "tool") continue;
        if (!message.failed && message.toolName == "update_plan")
        {
            result.planRecorded = true;
            continue;
        }
        if (!message.failed && investigationTool(message.toolName, message.toolArgs))
            ++result.investigations;
    }
    return result;
}

/// One reminder after the initial investigation when no plan exists yet.
/// It never gates a tool, forces a plan update or repeats within the turn.
bool planReminderDue(const ref ChatSession session)
{
    if (session.taskSteps.length) return false;
    const state = planTurnState(session);
    return !state.planRecorded && !state.reminderSent &&
        state.investigations >= planReminderAfterInvestigations;
}

string planReminderText()
{
    return planReminderMarker ~
        "You have completed the initial investigation. Record a short plan with update_plan " ~
        "for the remaining work, then follow it and revise it when unexpected work appears. " ~
        "The plan is a tool, not a gate; do not add bookkeeping steps.";
}
