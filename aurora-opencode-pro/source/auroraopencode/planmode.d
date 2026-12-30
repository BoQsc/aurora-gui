module auroraopencode.planmode;

// experimental: plan mode - user-triggered propose-before-editing.
//
// The user arms Plan mode per conversation with the composer's Plan toggle.
// While armed, the tool gate refuses anything that can change the workspace or
// run a program; read-only investigation and plan upkeep stay available. The
// agent records the intended steps with update_plan and stops. Approve lifts
// the gate and resumes the same branch; Adjust and Reject keep the user in
// control.
//
// Removable drop-in: delete this file, the Plan controls and gate imports in
// appui.d, tools.d, conversationactor.d, requestpolicy.d, executioncontrol.d,
// turnpolicy.d and taskcontinuation.d, and the feature is gone. The durable
// per-conversation flag and the Settings switch live in core.

import std.algorithm.searching : canFind;
import std.json : JSONType, parseJSON;
import std.string : startsWith, toLower;

import auroraopencode.core : ChatMessage, ChatSession, activeMessagePath;
import auroraopencode.nativetooldefs : nativeOperationReadOnly;

/// Set by the host app from the persisted Settings checkbox. Defaults to on.
public __gshared bool planModeEnabledBySetting = true;

/// Whether the user-triggered Plan control exists. Read on every call so the
/// composer, prompt builder and gate always agree with the current Settings
/// value.
public bool experimentalPlanModeEnabled()
{
    return planModeEnabledBySetting;
}

/// Apply the Settings choice.
public void setPlanModeSetting(bool value)
{
    planModeEnabledBySetting = value;
}

/// Tools that cannot change the workspace or run a program. Everything else is
/// refused while the conversation is in Plan mode, so a prompt-ignoring model
/// cannot bypass the gate.
private enum planModeTools = ["read", "view_image", "grep", "glob", "read_plan",
    "read_history", "webfetch", "websearch", "youtube_transcript", "calculate", "environment", "screen",
    "tool_status", "request_input", "task_blocker", "update_plan",
    "retire_images", "dshell"];

/// `process` also reads live command state, but unlike `list`/`status`/`wait`/
/// `output`, its write/close/kill/remove actions change a running program.
private bool processReadOnly(string arguments)
{
    try
    {
        const args = parseJSON(arguments);
        if (args.type != JSONType.object) return false;
        auto action = "action" in args.object;
        if (action is null || action.type != JSONType.string) return false;
        return ["list", "status", "wait", "output"].canFind(action.str);
    }
    catch (Exception) return false;
}

/// True when a call must be refused because the conversation is in Plan mode.
public bool planBlocksTool(string name, string arguments)
{
    if (name.length == 0) return false;
    if (name == "process") return !processReadOnly(arguments);
    if (planModeTools.canFind(name)) return false;
    // data/archive mutate only for their write actions; their read-only actions
    // stay available so the model can inspect JSON or list an archive.
    return !nativeOperationReadOnly(name, arguments);
}

/// Guidance appended only while the user has armed Plan mode. It states the
/// gate and the expected shape of the proposal; it never invents a step
/// template.
public string planModePromptBlock()
{
    return "\n# Plan mode\n" ~
        "The user turned Plan mode on. Investigate read-only and propose; do " ~
        "not change anything yet. Editing, writing, patching, removing, " ~
        "moving, renaming, creating folders, running commands, killing or " ~
        "writing to processes, verifying, syncing and rebuilding are refused " ~
        "until the user approves the plan.\n" ~
        "Record the intended work with update_plan: each step names the files " ~
        "or symbols it touches and a done criterion the user can check, plus " ~
        "the acceptance rule taken from the request. Treat the steps as a " ~
        "provisional hypothesis the user can adjust. Then stop and summarize " ~
        "the proposal in one or two sentences. Nothing has been changed yet, " ~
        "so never claim work is done.\n" ~
        "If the request is only a question, answer it directly and skip the " ~
        "plan. If a fact only the user can supply is missing, use " ~
        "request_input instead of guessing.\n";
}

/// The refusal text a blocked call returns. Explicit so the model stops
/// instead of retrying the same mutation.
public string planModeRefusal(string name)
{
    return "Plan mode is on: nothing is changed yet, so `" ~ name ~
        "` was not run. Record the intended steps with update_plan and stop; " ~
        "the user will approve or adjust the plan.";
}

/// The refusal is a proposal checkpoint, not a failed attempt to retry. Kept as
/// a prefix so callers can classify a blocked call without knowing the tool.
private enum planModeRefusalPrefix =
    "Plan mode is on: nothing is changed yet, so `";

/// True when this tool result is the Plan-mode gate refusing a mutation.
public bool planModeBlockedTool(const ref ChatMessage message)
{
    return message.role == "tool" && message.failed &&
        message.content.startsWith(planModeRefusalPrefix);
}

/// True when the armed conversation has an unfinished recorded plan, so the
/// composer can offer Approve/Adjust/Reject.
public bool planModeProposalReady(const ref ChatSession session)
{
    if (!session.planMode || !experimentalPlanModeEnabled()) return false;
    foreach (step; session.taskSteps)
        if (step.status != "completed") return true;
    foreach (plan; session.nestedPlans)
        foreach (step; plan.steps)
            if (step.status != "completed") return true;
    return false;
}

/// True when the agent has proposed a plan under Plan mode and stopped to
/// summarize. A mutation refusal is one trigger; a plan recorded in this turn
/// is the other, because the Plan-mode prompt tells the agent to record steps
/// and stop for approval. Treating either as retryable execution failure made
/// the agent repeat the blocked call, edit before approval, or flood the
/// conversation with recovery rounds.
public bool planModeProposalPending(const ref ChatSession session)
{
    if (!planModeProposalReady(session)) return false;
    bool blocked, recordedPlan, sawAssistant, assistantUsedTools;
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.role == "user" && !message.internal) break;
        if (planModeBlockedTool(message)) blocked = true;
        if (message.role == "tool" && !message.failed && message.toolName == "update_plan")
            recordedPlan = true;
        if (!sawAssistant && message.role == "assistant" && !message.internal)
        {
            sawAssistant = true;
            assistantUsedTools = message.toolCalls.length > 0;
        }
    }
    return (blocked || recordedPlan) && sawAssistant && !assistantUsedTools;
}
