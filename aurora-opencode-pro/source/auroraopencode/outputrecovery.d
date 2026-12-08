module auroraopencode.outputrecovery;

import auroraopencode.core : ChatMessage, ChatSession, activeMessagePath;
import auroraopencode.outputguard : outputFailurePrefix, outputRecoveryMarker;
import auroraopencode.goalmode : goalActive;
import auroraopencode.taskcontinuation : taskContinuationMarker, taskAwaitingInput;
import std.string : startsWith, strip;

/// Escalation threshold retained for saved histories and older integrations.
/// It no longer terminates recovery.
enum maxOutputRecoveries = 3;

private bool usefulTool(string name)
{
    return name != "update_plan" && name != "update_subplan" &&
        name != "read_plan" && name != "task_blocker" && name != "request_input" && name != "task";
}

/// Recovery turns spent on a stalled goal since the last real progress. A user
/// message or a useful tool action resets the count. The count only selects a
/// stronger directive for the next goal turn; it never ends or pauses the goal,
/// because active goal work is never parked.
int goalAuditRecoveryCount(const ref ChatSession session)
{
    int count;
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if ((message.role == "user" && !message.internal) ||
            (message.role == "tool" && !message.failed && usefulTool(message.toolName))) break;
        if (message.internal && message.content.startsWith(outputRecoveryMarker)) ++count;
    }
    return count;
}

/// Goal turns spent since the last real user message or useful tool result.
/// This is the continuation budget, not a turn limit on the whole task: the
/// counter resets as soon as the agent observes or changes something. Bookkeeping
/// calls do not count as progress, so a model that only rewrites its plan cannot
/// keep automatic continuation alive forever.
int goalContinuationAttempts(const ref ChatSession session)
{
    int count;
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if ((message.role == "user" && !message.internal) ||
            (message.role == "tool" && !message.failed && usefulTool(message.toolName))) break;
        if (message.internal && (message.content.startsWith("Persistent goal continuation:") ||
            message.content.startsWith(outputRecoveryMarker))) ++count;
    }
    return count;
}

int outputRecoveryCount(const ref ChatSession session)
{
    int count;
    foreach (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if ((message.role == "user" && !message.internal) ||
            (message.role == "tool" && !message.failed && usefulTool(message.toolName))) count = 0;
        else if (message.internal && message.content.startsWith(outputRecoveryMarker)) ++count;
    }
    return count;
}

/// Progress audits are distinct from provider wire-format failures.
bool auditStallIssue(string issue)
{
    return issue == "goal_audit_stalled" || issue == "task_audit_stalled";
}

/// Both execution owners recover unfinished work within one shared budget.
bool outputRecoveryAllowed(string issue, bool exhausted, bool toolsEnabled,
    bool stopped, bool aborting, bool explanationOnly)
{
    // Access restrictions govern effects, not repair of a malformed answer.
    return !stopped && !aborting;
}

enum unfinishedTaskRecoveryInstruction = " The reply claimed completion but recorded work or verification remains. " ~
    "Use the normal tools to close the specific gap in durable task state. Conventional direct test scripts/programs produce receipts; " ~
    "arbitrary custom checks can use run with check and inputs. For a finished persistent goal, call goal_complete with the existing evidence. " ~
    "Do not repeat passing checks, add scope, or ask the user to restart the task.";

/// Recovery starts a fresh audit interval while retaining the shared retry
/// count. Otherwise the same stale continuation immediately rejects a repair.
private bool endsAuditInterval(const ref ChatMessage message)
{
    return (message.role == "assistant" && message.failed &&
        message.error.startsWith(outputFailurePrefix)) ||
        (message.internal && message.content.startsWith(outputRecoveryMarker));
}

bool answerReplayed(const ref ChatSession session)
{
    const path = activeMessagePath(session);
    if (path.length < 2) return false;
    const ref current = session.messages[path[$ - 1]];
    if (current.role != "assistant" || current.toolCalls.length || !current.content.strip.length)
        return false;
    foreach_reverse (index; path[0 .. $ - 1])
    {
        const ref previous = session.messages[index];
        import auroraopencode.taskstate : taskBookkeepingTool;
        if (previous.role == "user" && !previous.internal) return false;
        if (previous.role == "tool")
        {
            if(previous.failed || taskBookkeepingTool(previous.toolName))continue;
            return false;
        }
        if (previous.role != "assistant" || previous.failed) continue;
        if (previous.toolCalls.length)
        {
            foreach(call;previous.toolCalls)if(!taskBookkeepingTool(call.name))return false;
            continue;
        }
        if (goalActive(session) && current.content.strip == previous.content.strip) return true;
        if(previous.content.length<512 || current.content.length<512)return false;
        if(current.content.startsWith(previous.content) && current.content.length-previous.content.length<=previous.content.length/5)return true;
        import std.regex:matchAll;
        import std.string:toLower;
        bool[string] earlier,now;
        foreach(word;matchAll(previous.content.toLower,`[a-z0-9_]{3,}`))earlier[word.hit]=true;
        foreach(word;matchAll(current.content.toLower,`[a-z0-9_]{3,}`))now[word.hit]=true;
        size_t common;
        foreach(word;now.byKey)if(word in earlier)++common;
        return earlier.length>=48 && now.length>=48 && common*100>=85*earlier.length && common*100>=85*now.length;
    }
    return false;
}

/// A goal audit must produce an action or completion call. Changing the prose
/// alone cannot make an endless succession of final answers useful. Goal turns
/// also arrive as execution-recovery prompts when a checklist outcome is still
/// open, and their recovery marker starts a new retry interval without any new
/// goal progress. Both must keep the goal audit open until a useful tool acts.
bool goalAuditStalled(const ref ChatSession session)
{
    if (!goalActive(session) || taskAwaitingInput(session)) return false;
    int audits;
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if ((message.role == "user" && !message.internal) ||
            (message.role == "tool" && usefulTool(message.toolName) &&
                !message.content.startsWith("Tool call skipped:"))) break;
        if (message.internal && (message.content.startsWith("Persistent goal continuation:") ||
            message.content.startsWith("Execution recovery:"))) ++audits;
    }
    return audits >= 1;
}

/// An unfinished task that returned prose instead of useful work.
bool taskAuditStalled(const ref ChatSession session)
{
    if (taskAwaitingInput(session)) return false;
    int continuations;
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (endsAuditInterval(message)) break;
        if ((message.role == "user" && !message.internal) ||
            (message.role == "tool" && usefulTool(message.toolName))) break;
        if (message.internal && message.content.startsWith(taskContinuationMarker)) ++continuations;
    }
    return continuations >= 1;
}
