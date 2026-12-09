module intent_scope_contracts;

import auroraopencode.core;
import auroraopencode.conversationcodec : decodeSessionMetadata, decodeMessages;
import auroraopencode.conversationencode : sessionToJson;
import auroraopencode.taskflow;
import auroraopencode.requestintent;
import auroraopencode.contextpolicy : durableTaskPrompt, compactionBudgetBytes, requestToolDefinitionBytes;
import auroraopencode.contextcheckpoint : requestMessageBytes;
import auroraopencode.requestpolicy;
import auroraopencode.executioncontrol : executionReadyToAnswer;
import auroraopencode.turnpolicy : TurnAction, TurnPolicy, decideTurn;
import std.algorithm : canFind;
import std.array : replicate;
import std.conv : to;
import std.file : readText;
import std.json : parseJSON;
import std.stdio : writeln;

enum findings = "The Lite app has these gaps: no workspace tools or agent loop; " ~
    "no settings/key entry on a fresh install; an unwrapped plain-text transcript; " ~
    "static controls and fixed session slots; and a stale verification gate. " ~
    "Decide the product direction, and resolve the diagnosed gaps.";
enum complaint = "I do not see how any substantial completeness of program was achieved, " ~
    "was it horrible expectations or you didn't complete all expectations";

void add(ref ChatSession s, string role, string text, bool internal = false)
{
    ChatMessage m; m.id = "m" ~ to!string(s.messages.length); m.parentId = s.activeLeafId;
    m.role = role; m.content = text; m.internal = internal;
    s.messages ~= m; s.activeLeafId = m.id;
    if (role == "user" && !internal) acceptTaskRequest(s, text, m.id);
}

ChatSession completed()
{
    ChatSession s; s.id = "intent-scope";
    add(s, "user", "Find why the Lite app is not usable.");
    add(s, "assistant", findings);
    add(s, "user", "Let's resolve all these problems.");
    add(s, "assistant", "I wrote expectations with workspace tools listed as non-goals.");
    s.taskStatus = "completed"; s.verificationStatus = "passed";
    s.taskSteps = [TaskStep("Chat basics", "completed", "basics", "edit")];
    return s;
}

RequestPolicy requestPolicy(const ref ChatSession s)
{
    RequestPolicy p; p.toolsEnabled = true;
    p.baseSystemPrompt = durableTaskPrompt(s, true);
    p.availableTools = [OpenCodeToolDef("read", "Read", "{}"), OpenCodeToolDef("edit", "Edit", "{}"),
        OpenCodeToolDef("run", "Run", "{}"), OpenCodeToolDef("verify", "Verify", "{}")];
    return p;
}

size_t occurrences(const ref PreparedRequest p, string text)
{
    size_t count;
    foreach (m; p.messages) if (m.content.canFind(text)) ++count;
    return count;
}

void verifyCorrection(ref ChatSession s, string text)
{
    const original = s.objective, anchor = s.contract.startMessageId;
    add(s, "user", text);
    assert(s.contract.currentIntent == "continuation" && s.taskStatus == "active" &&
        s.verificationStatus == "required", "Completion dispute did not reopen work: " ~ text);
    assert(s.objective == original && s.contract.startMessageId == anchor &&
        s.taskSteps[0].status == "completed", "Correction lost the original scope or successful work");
    add(s, "assistant", "The expectations were too narrow and some work remains.");
    TurnPolicy tp; tp.toolsEnabled = true;
    const next = decideTurn(s, tp);
    // Operation dispatch was removed from request preparation (a normal reply
    // now settles the turn). Keep the original intent of this check: an
    // admission of incomplete work must not be reported as delivered on the
    // old passing checks, and the reopened work keeps its tool path.
    assert(!executionReadyToAnswer(s),
        "An admission of incomplete work settled on the old passing checks");
    assert(next.action != TurnAction.settle || next.taskStatus != "completed",
        "An admission of incomplete work was reported as a delivered task");
    const rp = requestPolicy(s);
    const prepared = prepareAgentRequest(s, rp);
    assert(prepared.tools.length == rp.availableTools.length,
        "Reopened work lost its tool path");
}

int main(string[] args)
{
    auto s = completed();
    const reference = referencedTaskScope(s);
    assert(reference.userId == "m2" && reference.sourceId == "m1" && reference.content == findings,
        "Referential authorization lost its preceding diagnosis");
    foreach (text; [complaint, "This program is incomplete.", "You omitted the original requirements.",
        "Not all expectations were implemented.", "Your implementation has unfinished deliverables."])
    {
        auto corrected = completed(); verifyCorrection(corrected, text);
    }
    foreach (text; ["Did you resolve all expectations?", "Which requirements are complete?",
        "Explain which expectations you have not fulfilled; do not edit files.",
        "Hold the work for now.", "Hypothetically, this program is incomplete.",
        "Translate this: you have not completed all expectations."])
    {
        auto bounded = completed(); const original = bounded.objective;
        add(bounded, "user", text); add(bounded, "assistant", "The requested answer.");
        TurnPolicy tp; tp.toolsEnabled = true;
        assert(!completionDisputeRequest(text) && bounded.contract.currentIntent != "continuation" &&
            !decideTurn(bounded, tp).continues(),
            "A bounded reply resurrected completed implementation: " ~ text);
        if (bounded.objective == original)
            assert(bounded.taskStatus == "completed" && bounded.verificationStatus == "passed");
        else assert(bounded.taskArchive.length, "Answer-only task discarded the preceding work");
    }
    auto fullPolicy = requestPolicy(s);
    const full = prepareAgentRequest(s, fullPolicy);
    assert(occurrences(full, findings) == 1 && occurrences(full, "Referenced task scope:") == 0,
        "Visible reference was redundantly copied into every request");
    // Completion is measured against the user's own request. The durable task
    // block names that scope and says the current request owns the work; an
    // agent-written plan or expectations document cannot replace it.
    assert(occurrences(full, "User scope " ~ s.contract.id ~ ": " ~ s.objective) == 1 &&
        occurrences(full, "The current request owns the work.") == 1,
        "Completion is not tied to authoritative user outcomes");

    const encoded = sessionToJson(s);
    ChatSession restored; decodeSessionMetadata(encoded, restored); decodeMessages(encoded["messages"], restored);
    assert(referencedTaskScope(restored).content == findings && restored.contract == s.contract,
        "Reload lost referential scope or changed the task contract");

    foreach (projection; ["anchor", "checkpoint", "force"])
    {
        auto limited = restored;
        limited.messages = restored.messages.dup;
        foreach (i; 0 .. 18)
            add(limited, "assistant", "Historical implementation detail ".replicate(600));
        add(limited, "user", complaint);
        auto p = requestPolicy(limited); p.contextLimit = 32000;
        if (projection == "anchor") p.contextAnchor = limited.contract.startMessageId;
        else if (projection == "checkpoint")
        {
            p.compactionEnabled = true;
            limited.compactedThroughMessageId = "m3";
            limited.compactionSummary = "Chat basics passed; original scope remains authoritative.";
        }
        else p.forceCompact = true;
        const savedMessages = limited.messages.dup;
        const prepared = prepareAgentRequest(limited, p);
        // The adopted finding survives every projection exactly once: either
        // the projected history still carries it, or request preparation
        // re-injects it as reference context. It is never duplicated.
        assert(occurrences(prepared, findings) == 1,
            "Projection lost or duplicated adopted scope: " ~ projection);
        const injected = occurrences(prepared, "Referenced task scope:");
        assert(injected <= 1 && (injected == 0 ||
            occurrences(prepared, "m2 refers to the preceding assistant finding m1") == 1),
            "Restored scope lost or duplicated its source identity: " ~ projection);
        assert(prepared.tools.length == p.availableTools.length && limited.messages == savedMessages,
            "Scope restoration removed tools or rewrote saved history");
        if (projection != "anchor")
            assert(requestMessageBytes(prepared.messages) + requestToolDefinitionBytes(prepared.tools) + 64 <=
                compactionBudgetBytes(p.contextLimit), "Pinned scope was not included in the context budget");
    }
    auto failed = completed(); failed.messages[1].failed = true;
    assert(!referencedTaskScope(failed).content.length, "Failed output became authoritative scope");
    auto unrelated = completed(); unrelated.messages[1].role = "user";
    assert(!referencedTaskScope(unrelated).content.length, "Reference crossed another user request");
    auto branch = completed(); branch.messages[2].parentId = "m0";
    assert(!referencedTaskScope(branch).content.length, "Reference came from a sibling branch");
    auto explicitTask = completed(); explicitTask.contract.requestedOutcome = "Fix settings.d.";
    assert(!referencedTaskScope(explicitTask).content.length, "Unreferenced task inherited arbitrary assistant scope");
    assert(!completionDisputeRequest("New topic: this project has unmet requirements."),
        "A new topic was interpreted as a dispute of the previous task");

    // Optional read-only replay of an actual saved reply. No providers, tools,
    // chat writes or dispatch are involved; only native task/request policy.
    if (args.length == 3)
    {
        const saved = parseJSON(readText(args[1]));
        ChatSession actual; decodeSessionMetadata(saved, actual); decodeMessages(saved["messages"], actual);
        size_t reply = actual.messages.length;
        foreach (i, m; actual.messages) if (m.id == args[2]) { reply = i; break; }
        assert(reply < actual.messages.length, "Saved reply was not found");
        // Thread files can contain only messages; the durable checkpoint is
        // then the authoritative task snapshot, just as on normal restoration.
        for (auto before = reply; before > 0;)
        {
            const ref m = actual.messages[--before];
            if (!m.taskStateJson.length) continue;
            restoreActiveTaskState(actual, m.taskStateJson);
            break;
        }
        size_t user = reply;
        while (user > 0)
        {
            --user;
            if (actual.messages[user].role == "user" && !actual.messages[user].internal) break;
        }
        const request = actual.messages[user];
        actual.messages = actual.messages[0 .. user + 1]; actual.activeLeafId = request.id;
        const source = referencedTaskScope(actual);
        assert(source.content.length && source.content.canFind("Lite"), "Saved task's original findings were not recovered");
        acceptTaskRequest(actual, request.content, request.id);
        assert(actual.contract.currentIntent == "continuation" && actual.taskStatus == "active" &&
            actual.verificationStatus == "required", "Real completion dispute still settles as conversation");
        auto p = requestPolicy(actual); p.contextAnchor = actual.contract.startMessageId;
        const prepared = prepareAgentRequest(actual, p);
        assert(occurrences(prepared, "Referenced task scope:") == 1 && prepared.tools.length == p.availableTools.length,
            "Real compacted request lost its scope or tools");
        writeln("PASS saved-chat replay request=", request.id, " source=", source.sourceId,
            " intent=", actual.contract.currentIntent, " status=", actual.taskStatus,
            " verification=", actual.verificationStatus);
    }
    writeln("PASS referential scope, completion disputes, bounded replies, projections and reload");
    return 0;
}
