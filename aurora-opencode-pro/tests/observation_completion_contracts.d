module observation_completion_contracts;

import auroraopencode.core;
import auroraopencode.conversationcodec : decodeSessionMetadata, decodeMessages;
import auroraopencode.requestintent;
import auroraopencode.taskflow;
import auroraopencode.taskpolicy : requiredEvidence;
import auroraopencode.executioncontrol : executionState;
import auroraopencode.turnpolicy : decideTurn, TurnAction, TurnPolicy;
import auroraopencode.systemprompt : renderSystemPrompt, SystemPromptContext;
import auroraopencode.computeruse : setComputerUseSetting, experimentalComputerUseTools;
import std.conv : to;
import std.file : readText;
import std.json : parseJSON;
import std.process : environment;
import std.stdio : writeln;
import std.string : indexOf;

void append(ref ChatSession s, string role, string text, string tool = "",
    string args = "{}", bool internal = false)
{
    ChatMessage m;
    m.id = "m" ~ to!string(s.messages.length); m.parentId = s.activeLeafId;
    m.role = role; m.content = text; m.toolName = tool; m.toolArgs = args;
    m.internal = internal;
    if (tool.length) m.toolCallId = "call-" ~ m.id;
    s.messages ~= m; s.activeLeafId = m.id;
    if (role == "user" && !internal) acceptTaskRequest(s, text, m.id);
}

TurnPolicy policy()
{
    TurnPolicy result; result.toolsEnabled = true;
    return result;
}

void assertSettles(const ref ChatSession s)
{
    const state = executionState(s);
    assert(!state.actionMissing && !state.verificationRequired && !state.remaining.length,
        "An observation manufactured implementation or verification work");
    assert(!requiredEvidence(s).length, "An observation manufactured required tests");
    const decision = decideTurn(s, policy());
    assert(decision.action == TurnAction.settle && decision.turnStatus == "completed" &&
        decision.taskStatus == "completed" && !decision.guidance.length && !decision.advanceGoal,
        "A delivered observation requested another turn or human intervention");
}

ChatSession legacyLoop()
{
    ChatSession s;
    append(s, "user", "list what you see on desktop");
    // The shipped classifier recorded this read-only request as implementation.
    s.contract.intent = s.contract.currentIntent = "implementation";
    append(s, "tool", "notes.txt\nProjects", "dshell", `{"op":"list","path":"C:/Users/example/Desktop"}`);
    append(s, "tool", "Browser.lnk", "dshell", `{"op":"list","path":"C:/Users/Public/Desktop"}`);
    append(s, "assistant", "I can list Desktop files, but computer use is disabled so I cannot see the visible screen.");
    foreach (attempt; 1 .. 9)
    {
        append(s, "user", "Execution recovery: attempt " ~ to!string(attempt) ~
            "\nPerform the requested action; source inspection or compilation alone does not establish the requested behavior.",
            "", "{}", true);
        append(s, "assistant", "Computer use is disabled; the visible screen cannot be observed.");
    }
    s.turnStatus = "interrupted"; s.taskStatus = "active";
    return s;
}

int main(string[] args)
{
    environment["AURORA_STRICT_PLAN"] = "0";
    foreach (text; ["list what you see on desktop", "Please list the Desktop files.",
            "Can you list the files in this folder?", "Read README.md.",
            "Enumerate the running processes.", "Search the logs for the failure.",
            "Show the current configuration.", "List the files; do not change anything."])
    {
        assert(requestIntent(text) == RequestIntent.analysis, text);
        ChatSession s; append(s, "user", text);
        assert(s.contract.intent == "analysis" && s.contract.currentIntent == "analysis", text);
        append(s, "tool", "Observed requested data", "read");
        append(s, "assistant", "Here are the observed results.");
        assertSettles(s);
    }
    // Mutation and execution requests keep their real acceptance obligations.
    foreach (text; ["List the files and fix the parser.", "Read README.md and implement the feature.",
            "Show the configuration, then update it.", "Search the logs and run the regression tests."])
    {
        assert(requestIntent(text) == RequestIntent.implementation, text);
        ChatSession s; append(s, "user", text);
        append(s, "tool", "File list", "dshell", `{"op":"list","path":"."}`);
        append(s, "assistant", "Here is the list.");
        // The reply is delivered and the turn settles, but the requested action
        // stays an open obligation: the task is not reported completed and
        // Continue remains available instead of treating inspection as the work.
        const decision = decideTurn(s, policy());
        assert(decision.action == TurnAction.settle && decision.taskStatus != "completed" &&
            executionState(s).actionMissing,
            "A read-only result completed a mixed implementation request");
        assert(requiredEvidence(s) == ["tests"]);
    }
    auto old = legacyLoop();
    assert(executionState(old).actionMissing && requiredEvidence(old) == ["tests"],
        "The fixture no longer reproduces the shipped failure");
    // The shipped app forced another operation round here. The current policy
    // delivers the reply with the action still open; the intent repair below
    // then settles it cleanly instead of re-opening the lookups as work.
    const legacyDecision = decideTurn(old, policy());
    assert(legacyDecision.action == TurnAction.settle && legacyDecision.taskStatus != "completed",
        "The obsolete contract no longer reproduces the unfinished action");
    const messages = old.messages.dup;
    const anchor = old.contract.startMessageId;
    assert(initializeLegacyTask(old), "A persisted observation retained its obsolete implementation intent");
    assert(old.messages == messages && old.contract.startMessageId == anchor,
        "Intent repair rewrote chat history or changed its scope");
    assert(!initializeLegacyTask(old), "Intent restoration was not idempotent");
    assertSettles(old);
    ChatSession restored = old;
    restoreActiveTaskState(restored, activeTaskStateJson(old));
    assertSettles(restored);
    writeln("PASS fresh observations and the eight-recovery saved-chat reproduction settle without more work");

    auto amended = legacyLoop();
    append(amended, "user", "Now fix the missing desktop shortcut.");
    initializeLegacyTask(amended);
    assert(!initializeLegacyTask(amended) && amended.contract.intent == "implementation");
    assert(decideTurn(amended, policy()).action == TurnAction.request);
    auto approved = legacyLoop();
    append(approved, "user", "Go ahead");
    initializeLegacyTask(approved);
    assert(!initializeLegacyTask(approved) && approved.contract.intent == "implementation", "Intent repair erased an action approval");
    auto failed = legacyLoop();
    failed.verificationStatus = "failed";
    initializeLegacyTask(failed);
    assert(!initializeLegacyTask(failed) && failed.verificationStatus == "failed",
        "Intent repair waived a real failed verification");
    auto planned = legacyLoop();
    planned.taskSteps = [TaskStep("Implement the requested change", "pending", "change", "edit")];
    initializeLegacyTask(planned);
    assert(!initializeLegacyTask(planned), "Intent repair discarded recorded implementation work");
    ChatSession investigation;
    append(investigation, "user", "List the parser files.");
    investigation.goal = "Implement and verify the parser"; investigation.goalStatus = "active";
    const investigationId = investigation.contract.id;
    append(investigation, "user", "Fix the parser and verify it.");
    assert(investigation.contract.id == investigationId && investigation.contract.intent == "implementation");
    assert(!initializeLegacyTask(investigation) && decideTurn(investigation, policy()).action == TurnAction.request,
        "Restoration downgraded a later implementation amendment to the original lookup");
    ChatSession project;
    append(project, "user", "Implement the parser and verify its behavior.");
    project.goal = project.objective; project.goalStatus = "active";
    project.verificationStatus = "failed";
    const projectId = project.contract.id;
    append(project, "user", "List the parser files.");
    append(project, "tool", "parser.d", "dshell", `{"op":"list","path":"source"}`);
    append(project, "assistant", "The parser is parser.d.");
    const next = decideTurn(project, policy());
    assert(project.contract.id == projectId && project.contract.intent == "implementation" &&
        project.verificationStatus == "failed" && next.action == TurnAction.request && next.advanceGoal,
        "An observation side question abandoned the active implementation goal");
    writeln("PASS mixed actions, approvals, failed checks and active-goal ownership remain enforced");

    environment["AURORA_COMPUTER_USE"] = "0";
    setComputerUseSetting(false);
    assert(!experimentalComputerUseTools().length);
    const prompt = renderSystemPrompt(SystemPromptContext.init);
    assert(prompt.indexOf("A directory listing does not show the visible desktop") >= 0 &&
        prompt.indexOf("finish the answer with that limitation") >= 0,
        "The prompt still encourages ungrounded desktop claims or a disabled-tool loop");
    writeln("PASS disabled computer use remains disabled; desktop observations require visual evidence");

    // Optional offline replay: decode a private snapshot through the real codec,
    // repair the header, and make the same settlement decision as the application.
    // This reads a supplied copy only; it never changes the user's conversation.
    if (args.length == 3 && args[1] == "--replay")
    {
        auto root = parseJSON(readText(args[2]));
        ChatSession s; decodeSessionMetadata(root["session"], s);
        decodeMessages(root["messages"], s); ensureMessageGraph(s);
        assert(s.contract.intent == "implementation" && executionState(s).actionMissing,
            "The supplied snapshot does not reproduce the reported bug");
        assert(decideTurn(s, policy()).action == TurnAction.request,
            "The supplied snapshot does not reproduce the reported forced continuation");
        const count = s.messages.length;
        assert(initializeLegacyTask(s));
        assertSettles(s);
        assert(s.messages.length == count);
        writeln("PASS actual saved-chat offline replay: ", count,
            " messages preserved; final decision completed with no continuation");
    }
    return 0;
}
