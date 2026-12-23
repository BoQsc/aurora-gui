module auroraopencode.goalmode;

import auroraopencode.core : ChatSession, GoalHistoryEntry, activeMessagePath;
import auroraopencode.requestintent : answerOnlyRequest, requestIntent,
    RequestIntent, controlInstructionText;
import std.algorithm : canFind;
import std.array : appender, join, split;
import std.conv : to;
import std.json : JSONType, JSONValue, parseJSON;
import std.regex : matchAll, matchFirst, regex;
import std.string : indexOf, replace, splitLines, startsWith, endsWith, strip, toLower;
import std.utf : toUTF32, toUTF8;

/// Claude Code caps a goal condition at 4,000 characters. Keep the same bound
/// so a goal stays a one-line completion condition instead of becoming a
/// second transcript.
public enum size_t maxGoalLength = 4000;

/// Goal continuation shares the task's validated input boundary. Prose can
/// quote instructions, describe future setup, or ask an unnecessary question;
/// none of those is evidence that authorized work requires user input.
public bool goalNeedsHumanInput(const ref ChatSession session)
{
    import auroraopencode.taskcontinuation : taskAwaitingInput;
    return session.goal.length > 0 && session.goalStatus == "active" &&
        taskAwaitingInput(session);
}

/// Automatic first-message goals are an opt-in convenience. Ordinary tasks
/// retain their own plan and continuation; /goal creates an explicit persistent objective.
public bool automaticGoalRequest(string text)
{
    return text.strip().length > 0;
}

/// A goal is proved by its reply only when it asks for an answer or records a
/// note. A goal is a completion condition, so a why-question goal ("Why did it
/// stop?") completes with the explanation; an ordinary why-question request
/// inside a task still authorizes diagnosis and repair. A goal phrased as an
/// outcome ("Let's ensure 60 fps", "Perfectly placed elements") is
/// conversation-shaped prose, not an answer: treating it as answer-only let
/// goal_complete accept a bare summary with no evidence and close the goal
/// before any work, while the turn policy still treated the same goal as action
/// work.
public bool goalIsAnswerOnly(string goal)
{
    const intent = requestIntent(goal);
    if (answerOnlyRequest(goal) || intent == RequestIntent.analysis ||
        intent == RequestIntent.diagnosis) return true;
    // A conversational prefix cannot waive a later action in the same goal.
    if (intent == RequestIntent.implementation || intent == RequestIntent.continuation) return false;
    const text = goal.strip.toLower;
    foreach (prefix; ["remember ", "note ", "keep in mind ", "bear in mind ",
            "keep this ", "acknowledge ", "reply with ", "just say ", "just reply ",
            "say exactly "])
        if (text.startsWith(prefix)) return true;
    return false;
}

/// Open-ended goals name a quality, experience or unbounded condition rather
/// than a concrete deliverable. They need real exploration and an independent
/// satisfaction assessment before completion is credible.
public bool goalIsOpenEnded(string goal)
{
    import std.string : split;
    const words = goal.strip.toLower.split().join(" ");
    if (!words.length) return false;
    foreach (phrase; [
            "complete what's needed", "what's needed", "work until",
            "whatever it takes", "as good as possible", "best possible",
            "good enough", "fix whatever", "find and fix", "explore",
            "exploration", "care about", "works well", "work well",
            "feels right", "feel right", "user experience", "ease of use"])
        if (words.canFind(phrase)) return true;
    if (matchFirst(words, regex(
            `\b(?:naturalness|usable|usability|polish(?:ed)?|delight(?:ful)?|intuitive|seamless|robust|reliable|reliability|quality|thoughtful|caring|satisfying|beautiful|friendly|pleasant|nicer?|great|excellent|improv\w*|better|cleanup|clean\s+up)\b`)).length)
        return true;
    return matchFirst(words, regex(`\bnatural\b`)).length > 0 &&
        !matchFirst(words, regex(`\bnatural\s+(?:language|language\s+processing)\b`)).length;
}

/// The reply the user asked for is already delivered on the active branch, so an
/// answer-shaped goal is finished rather than interrupted. A tool-call turn or a
/// failed reply is not a delivered answer.
public bool goalAnswerDelivered(const ref ChatSession session)
{
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.role == "assistant")
            return !message.failed && !message.toolCalls.length &&
                message.content.strip.length > 0;
        if (message.role == "tool") return false;
        if (message.role == "user" && !message.internal) return false;
    }
    return false;
}

/// Goals whose completion is the reply itself must not acquire automatic work
/// turns. The continuation and completion rules must use the same set: a goal
/// that is not answer-only keeps working until goal_complete proves the result.
public bool goalIsAnswerTurn(string goal)
{
    return goalIsAnswerOnly(goal);
}

/// A later implementation amendment owns work even when the original goal
/// asked for research or a reply. The standing goal keeps the same identity.
public bool goalIsAnswerTurn(const ref ChatSession session)
{
    // A newer action request owns the work even when the original goal asked
    // for an answer, whether or not the contract's intent was already promoted.
    // The goal's own wording (or a fixture that records it as implementation)
    // must not turn an answered reply into a forced work turn.
    if (session.goal.length && session.contract.goal == session.goal)
    {
        import auroraopencode.contextpolicy : latestActualUserRequest;
        import auroraopencode.requestintent : workRestrictionRequest;
        const latest = latestActualUserRequest(session);
        if (latest.length && latest != session.goal && !workRestrictionRequest(latest) &&
            !goalIsAnswerOnly(latest))
            return false;
    }
    return goalIsAnswerTurn(session.goal);
}

public string goalContinuationHeader(const ref ChatSession session)
{
    return "Persistent goal continuation: " ~ session.goal ~ "\n";
}

/// This durable control boundary, rather than the last assistant/tool message,
/// distinguishes an answered side request from resumed goal work. New human
/// instructions (including queued steering) end that phase immediately.
public bool goalContinuationRecorded(const ref ChatSession session)
{
    if (!session.goal.length) return false;
    foreach (guidance; session.queuedGuidance)
        if (!controlInstructionText(guidance)) return false;
    import auroraopencode.taskflow : taskInstruction;
    import auroraopencode.outputguard : outputRecoveryMarker;
    const header = goalContinuationHeader(session);
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (taskInstruction(session, message)) return false;
        if (message.role != "user" || !message.internal) continue;
        if (message.content.startsWith(header) ||
            (message.content.startsWith(outputRecoveryMarker) && message.content.indexOf("cause=goal_without_action") >= 0) ||
            message.content.startsWith(goalResumeLead) || message.content.startsWith(goalStartLead) ||
            message.content.startsWith(goalReplaceLead) ||
            (message.content.startsWith("The user updated the persistent goal:\n") &&
             message.content.endsWith(session.goal)) ||
            message.content.startsWith("The user resumed the persistent goal.")) return true;
    }
    return false;
}

public bool goalContinuationActive(const ref ChatSession session)
{
    return goalActive(session) && goalContinuationRecorded(session);
}

/// Checker obligations belong to the standing task while its work is active,
/// including a newly authorized action before its first continuation boundary.
public bool goalWorkActive(const ref ChatSession session)
{
    if (!goalActive(session) ||
        (session.contract.goal.length && session.contract.goal != session.goal)) return false;
    if (goalContinuationActive(session)) return true;
    import auroraopencode.contextpolicy : latestActualUserRequest;
    import auroraopencode.requestintent : workRestrictionRequest;
    const intent = session.contract.currentIntent;
    return (intent == "implementation" || intent == "continuation" || intent == "diagnosis") &&
        !workRestrictionRequest(latestActualUserRequest(session));
}

/// Bound the goal by characters without splitting a UTF-8 sequence.
public string clampGoalText(string text)
{
    const units = toUTF32(text);
    return units.length <= maxGoalLength ? text : toUTF8(units[0 .. maxGoalLength]);
}

/// Record the current goal text whenever it is created or changed. Re-setting
/// the same live goal only refreshes its outcome; a previously completed or
/// cleared goal with the same text is a new history entry.
public void recordGoalSet(ref ChatSession session, long at)
{
    if (!session.goal.length) return;
    auto history = session.goalHistory;
    if (history.length)
    {
        auto last = history[$ - 1];
        if (last.text == session.goal &&
            (last.outcome == "active" || last.outcome == "paused" ||
             last.outcome.length == 0))
        {
            last.outcome = session.goalStatus.length
                ? session.goalStatus : "active";
            last.closedAt = 0;
            history[$ - 1] = last;
            session.goalHistory = history;
            return;
        }
        if (last.outcome == "active" || last.outcome == "paused" ||
            last.outcome.length == 0)
        {
            last.outcome = "replaced";
            last.closedAt = at;
            history[$ - 1] = last;
        }
    }
    history ~= GoalHistoryEntry(session.goal, session.goalStatus.length
        ? session.goalStatus : "active", at, 0);
    session.goalHistory = history;
}

/// Update the outcome of the latest goal record, seeding it when restoring a
/// conversation saved before goal history existed.
public void recordGoalOutcome(ref ChatSession session, string outcome, long at)
{
    if (!session.goal.length) return;
    auto history = session.goalHistory;
    if (!history.length || history[$ - 1].text != session.goal)
    {
        recordGoalSet(session, session.goalStartedAt > 0
            ? session.goalStartedAt : at);
        history = session.goalHistory;
    }
    if (!history.length) return;
    auto last = history[$ - 1];
    last.outcome = outcome;
    const terminal = outcome == "completed" || outcome == "cleared" ||
        outcome == "replaced";
    if (terminal)
    {
        if (last.closedAt == 0) last.closedAt = at;
    }
    else
        last.closedAt = 0;
    history[$ - 1] = last;
    session.goalHistory = history;
}

/// Backfill history for a goal restored from an older build.
public void syncGoalHistory(ref ChatSession session, long at)
{
    if (!session.goal.length) return;
    if (!session.goalHistory.length ||
        session.goalHistory[$ - 1].text != session.goal)
    {
        recordGoalSet(session, session.goalStartedAt > 0
            ? session.goalStartedAt : at);
        return;
    }
    recordGoalOutcome(session, session.goalStatus.length
        ? session.goalStatus : "active", at);
}

public enum GoalCommandKind
{
    none,
    show,
    set,
    pause,
    resume,
    clear,
}

public struct GoalCommand
{
    GoalCommandKind kind;
    string text;
}

/// Parse `/goal` and its Codex-compatible control variants. A command must be
/// the whole composer text; ordinary prose that merely mentions a goal remains
/// a normal message.
public GoalCommand parseGoalCommand(string input)
{
    const text = input.strip();
    if (!(text == "/goal" || text.startsWith("/goal "))) return GoalCommand.init;
    const argument = text.length > 5 ? text[5 .. $].strip() : "";
    if (argument.length == 0) return GoalCommand(GoalCommandKind.show);
    switch (argument.toLower())
    {
        case "status":
            return GoalCommand(GoalCommandKind.show);
        case "pause":
        case "stop":
        case "off":
            return GoalCommand(GoalCommandKind.pause);
        case "resume":
        case "start":
        case "unpause":
            return GoalCommand(GoalCommandKind.resume);
        case "clear":
        case "cancel":
        case "none":
        case "reset":
            return GoalCommand(GoalCommandKind.clear);
        default:
            return GoalCommand(GoalCommandKind.set, argument);
    }
}

public bool goalActive(const ref ChatSession session)
{
    return session.goal.length > 0 && session.goalStatus == "active";
}

/// Actual checks and dependencies stay binding; plan status is advisory unless
/// the user explicitly enabled strict planning.
public bool goalOutstandingWork(const ref ChatSession session)
{
    import auroraopencode.executioncontrol : executionState;
    if (session.verificationStatus == "required" ||
        session.verificationStatus == "failed" || session.contract.dependency.length > 0 ||
        executionState(session).pendingChecks.length > 0)
        return true;
    foreach (step; session.taskSteps)
        if (step.status != "completed") return true;
    foreach (plan; session.nestedPlans)
        foreach (step; plan.steps)
            if (step.status != "completed") return true;
    foreach (item; session.contract.workItems)
        if (item.step.status != "completed") return true;
    return false;
}

/// The goal block is dynamic request context, deliberately outside the cached
/// system prompt. Paused and completed goals stay visible to the model for
/// continuity but never drive an automatic turn.
public string goalPromptBlock(const ref ChatSession session)
{
    if (!session.goal.length) return "";
    auto block = "\n# Persistent goal\nStatus: " ~ session.goalStatus ~ "\nGoal: " ~ session.goal ~ "\n";
    if (goalIsOpenEnded(session.goal)) block ~= openEndedGoalInstruction ~ "\n";
    return block;
}

/// Text appended as a hidden user turn when an active goal needs another turn.
public string goalContinuationInstruction(const ref ChatSession session)
{
    auto instruction = goalContinuationHeader(session) ~
        "The user outcome remains open. Continue from the recorded scope, evidence and dependencies; assess delivery when it is achieved. " ~
        "If a symptom or local defect appears, widen it to the general cause and generalize the fix and its checks.";
    if (goalIsOpenEnded(session.goal)) instruction ~= openEndedGoalInstruction;
    return instruction;
}

/// A resumed or started goal must take the next concrete action, not replay
/// the last answer. Repeating the summary was the reported "pressed Start and
/// it just repeated itself" behaviour.
public string goalResumeInstruction(const ref ChatSession session)
{
    string next;
    foreach (step; session.taskSteps)
        if (step.status != "completed") { next = step.text; break; }
    if (!next.length)
        foreach (plan; session.nestedPlans)
            foreach (step; plan.steps)
                if (step.status != "completed") { next = step.text; break; }
    auto text = goalContinuationHeader(session);
    text ~= next.length
        ? "Take the next concrete action on this open outcome: " ~ next ~ ". "
        : "Assess what actually remains and take the next concrete action. ";
    text ~= "Do not restate, summarize or repeat any earlier answer; work from new evidence or make the smallest verifiable step. " ~
        "If the goal is genuinely finished, call goal_complete with the current evidence instead of answering again.";
    if (goalIsOpenEnded(session.goal)) text ~= openEndedGoalInstruction;
    return text;
}

public enum openEndedGoalInstruction = " This is an open-ended goal: explore multiple real scenarios and alternatives, record at least two distinct exploration probes with concrete tool evidence, and before calling goal_complete include exploration[] and satisfaction{goal, met, assessment, evidence}. Probes must cite distinct observation, action or check receipts; repeating one receipt or citing only edits is not independent exploration. A goal phrased as an ongoing process (\"keep improving ... until ...\") stays active while its stated stopping condition has not been reached: one incremental change, or the fact that no blocker was encountered, is not completion. Do not exclude known limitations or scope boundaries as outside scope; resolve them or record an evidenced user-approved dependency.";

/// How many prose-only turns the goal may spend without a useful tool action.
/// Codex suppresses the next automatic continuation when a continuation turn
/// makes no tool call; Claude Code stops the loop after several no-progress
/// turns and returns control with the goal still set. The same bound applies
/// here: the goal is never paused or completed by the app, and it stays active.
public enum maxGoalContinuationRecoveryTurns = 6;

/// Text appended after a goal continuation that replied with prose only. The
/// app never pauses the goal on the agent's behalf; it spends the next turn on a
/// concrete action or an explicit completion instead. After the bounded
/// recovery budget, automatic continuation stops and the user decides.
public enum goalAuditRecoveryInstruction = " The prior goal reply supplied no new outcome evidence. Reassess the open outcome and recorded dependency.";

/// Directive for a goal that keeps replying without a useful action. The app
/// never pauses or completes the user's goal on the model's behalf, so the
/// strategy changes while the bounded recovery budget lasts. `round` is the
/// number of recovery turns already spent on this stall; the caller settles the
/// turn but leaves the goal active once the budget is exhausted.
public string goalStallInstruction(const ref ChatSession session, int round)
{
    if (round < 2) return goalAuditRecoveryInstruction;
    if (round < 4)
        return " Progress audit: this goal turn again produced no useful action. " ~
            "Restating or summarizing the work is not progress, and the app will not " ~
            "pause or complete the goal for you. Either call `goal_complete` with " ~
            "validated evidence for the whole goal, or make one concrete tool call that " ~
            "advances the smallest open outcome. If the current route is blocked, change " ~
            "route: a different tool, file, command or smaller verifiable step. Reduce the " ~
            "next step until it can be finished and verified now.";
    return " Progress audit after repeated turns without an action: act now on the " ~
        "smallest unfinished outcome. Use the tools this request offers, including " ~
        "`goal_complete` when the whole goal is genuinely finished; its validator names " ~
        "the exact remaining item when it is not. If a tool is failing, read its error and " ~
        "use a different one. Nothing may be deferred or left for a later turn, and the " ~
        "goal stays active until it validates complete or the user pauses it.";
}

/// Added when the agent asked for input inside an active goal. The request
/// stays in the transcript as recorded context, but a goal chat never settles
/// into "waiting for information": the next turn acts on the best evidence.
public enum goalInputContinuesInstruction = " An input request is recorded. This goal does not stop for a question: " ~
    "keep the request in context, do feasible independent work, and never guess an essential user-owned fact " ~
    "or erase its dependency.";

/// Retained for reading and retiring control history from older builds.
public enum goalCompletionAuditMarker = "Persistent goal completion audit:\n";

/// Labels a completion answer uses to declare work it has not finished. Only an
/// explicit label counts: discussing a limitation of the code is not a claim
/// that the goal still has an unaddressed outcome.
private enum unfinishedWorkLabels = [
    "remaining work", "remaining limitations", "remaining issues",
    "remaining task", "remaining tasks", "remaining step", "remaining steps",
    "remaining item", "remaining items", "remaining check", "remaining checks",
    "remaining action", "remaining actions",
    "known limitations", "known issues", "outstanding work", "unfinished work",
    "deferred", "deferred work", "deferred items", "deferred tasks",
    "postponed", "postponed work", "future work", "pending work",
    "open items", "known gaps", "unresolved work", "unfinished items",
    "next steps", "next step", "next action", "next task", "next move",
    "still to do", "still todo", "left to do", "left todo",
    "action items", "open issues", "open issue", "open problem", "open problems",
    "follow-ups", "follow ups", "followup", "followups",
    "follow-up", "follow up", "limitations", "limitation",
    "remaining", "outstanding", "unfinished", "not done", "todo", "to-do",
];

private bool statesNoOutstandingWork(string body)
{
    auto text = body.strip.toLower;
    if (!text.length) return true;
    // Only the first clause answers "what remains?". A later note must not turn
    // "Remaining: none." into remaining work.
    size_t firstEnd = size_t.max;
    foreach (i, ch; text)
        if (",.;:!-\n".indexOf(ch) >= 0) { firstEnd = i; break; }
    auto first = (firstEnd == size_t.max ? text : text[0 .. firstEnd]).strip;
    while (first.length && ",.;:!-".indexOf(first[$ - 1]) >= 0)
        first = first[0 .. $ - 1].strip;
    if (!first.length) return true;
    bool none;
    foreach (negative; ["none", "nothing", "n/a", "na", "not applicable",
            "no further work", "no remaining work", "no known issues",
            "no known limitations", "no outstanding work", "no limitations",
            "no follow-up", "no follow-ups", "no open work",
            "none deferred", "nothing deferred", "no deferred work",
            "no pending work", "no open items", "no known gaps",
            "all done", "all complete", "all addressed",
            "complete", "completed", "done", "resolved", "none recorded",
            "none remaining"])
        if (first == negative) { none = true; break; }
    if (!none)
        foreach (positive; ["all tests pass", "tests pass", "checks pass",
                "all checks pass", "verified", "all verified"])
            if (first == positive || first.startsWith(positive ~ " "))
            { none = true; break; }
    if (!none)
        foreach (negative; ["none ", "none;", "none,", "nothing ",
                "no further ", "no remaining ", "no known ", "not applicable"])
            if (first.startsWith(negative)) { none = true; break; }
    if (!none) return false;
    // "None." is not a waiver of a later explicit unresolved item in the same
    // body ("none; the GUI is still unverified").
    foreach (marker; [" still ", " not yet", " unverified", " untested",
            " missing", " pending", " deferred", " incomplete", " blocked",
            " needs ", " requires ", " todo", " to-do", " open item"])
        if (text.indexOf(marker) >= 0) return false;
    return true;
}

private bool limitationLabel(string label)
{
    return ["limitations", "limitation", "known limitations", "known issues",
        "remaining limitations", "remaining issues", "known gaps"].canFind(label);
}

/// Text before a match inside its current clause, bounded so a distant
/// sentence cannot suppress or satisfy the check.
private string clauseBefore(string plain, size_t start, size_t limit = 90)
{
    auto before = plain[0 .. start];
    ptrdiff_t cut = -1;
    foreach (i, ch; before)
        if (".;!?:,\n".indexOf(ch) >= 0) cut = cast(ptrdiff_t) i;
    auto clause = cut >= 0 ? before[cast(size_t)(cut + 1) .. $] : before;
    if (clause.length > limit) clause = clause[$ - limit .. $];
    return clause;
}

private bool clauseNegatedBefore(string plain, size_t start)
{
    const clause = clauseBefore(plain, start);
    return matchFirst(clause,
        regex(`\b(?:not|never|no|nothing|without|none|zero|neither|nor)\b|n't\b`)).length > 0;
}

/// A past failure or deferred item that the same result reports as repaired
/// is history, not an open outcome.
private bool resolvedOrHistorical(string plain, size_t start, size_t end)
{
    const before = clauseBefore(plain, start, 100);
    if (matchFirst(before,
            regex(`\b(?:before|previously|earlier|initially|originally|first attempt|used to|fixed)\b`)).length)
        return true;
    auto after = end + 160 < plain.length ? plain[end .. end + 160] : plain[end .. $];
    if (matchFirst(after,
        regex(`\b(?:now|after|since|fixed|passes|passed|resolved|corrected|achieved|met|verified)\b`)).length)
        return true;
    // A result that states the successful current outcome before mentioning
    // the earlier failure is still complete.
    const current = plain[start .. end];
    const success = regex(`\b(?:pass(?:es|ed)?|fixed|verified|complete|completed|done|resolved|green|works?)\b`);
    return (matchFirst(before, success).length > 0 || matchFirst(current, success).length > 0) &&
        matchFirst(after, regex(`\b(?:earlier|before|previously)\b`)).length > 0;
}

private bool declaredNoneAfter(string plain, size_t end)
{
    auto after = plain[end .. $];
    ptrdiff_t stop = -1;
    foreach (i, ch; after)
        if (".;!?\n".indexOf(ch) >= 0) { stop = cast(ptrdiff_t) i; break; }
    auto clause = stop >= 0 ? after[0 .. cast(size_t) stop] : after;
    if (clause.length > 64) clause = clause[0 .. 64];
    return matchFirst(clause,
        regex(`\b(?:none|nothing|no|zero|never|n/a|na|not\s+applicable)\b`)).length > 0;
}

/// A limitation is a constraint unless its own body says something is still
/// missing, unverified or pending. Treating every "Limitations:" section as
/// unfinished work blocked legitimate completions (for example "Windows-only")
/// and made the goal unreachable.
private bool limitationStillOpen(string body)
{
    const text = body.strip.toLower;
    if (!text.length || statesNoOutstandingWork(text)) return false;
    foreach (marker; ["still ", "not yet", "unverified", "untested", "missing",
            "pending", "deferred", "incomplete", "blocked", "needs ", "requires ",
            "todo", "to-do", "not done", "open item", "open issue"])
        if (text.indexOf(marker) >= 0) return true;
    return false;
}

/// The completion summary or final answer can describe work as still
/// outstanding. Completing then records a goal the agent itself says is not
/// finished, so this returns that declaration for a refusal.
private string declaredUnfinishedWork(string text)
{
    string label, body, fence;
    bool found;
    string declared;
    foreach (raw; text.splitLines())
    {
        auto line = raw.strip;
        if (line.startsWith("```") || line.startsWith("~~~"))
        {
            if (!fence.length) fence = line[0 .. 3];
            else if (line.startsWith(fence)) fence = "";
            continue;
        }
        if (fence.length || line.startsWith(">")) continue;
        line = line.replace("**", "");
        while (line.length && "#*-_+ ".indexOf(line[0]) >= 0)
            line = line[1 .. $].strip;
        size_t digits;
        while (digits < line.length && line[digits] >= '0' && line[digits] <= '9') ++digits;
        if (digits && digits + 1 < line.length &&
            (line[digits] == '.' || line[digits] == ')') && line[digits + 1] == ' ')
            line = line[digits + 2 .. $].strip;
        const lower = line.toLower;
        string matched;
        foreach (name; unfinishedWorkLabels)
            if (lower == name || lower.startsWith(name ~ ":"))
            {
                matched = name;
                break;
            }
        if (matched.length)
        {
            const open = limitationLabel(label)
                ? limitationStillOpen(body) : !statesNoOutstandingWork(body);
            if (label.length && open)
            {
                declared = label ~ ": " ~ body.strip;
                found = true;
                break;
            }
            label = matched;
            body = lower.length > matched.length ? line[matched.length + 1 .. $] : "";
            continue;
        }
        if (label.length && line.length)
            body ~= (body.length ? " " : "") ~ line;
    }
    const open = limitationLabel(label)
        ? limitationStillOpen(body) : !statesNoOutstandingWork(body);
    if (!found && label.length && open)
        declared = label ~ ": " ~ body.strip;
    if (!declared.length) return "";
    import auroraopencode.taskcontext : taskExcerpt;
    return taskExcerpt(declared.replace("\n", " ").replace("\r", " "), 180);
}

/// Completion prose that still reports work as deferred, postponed or not yet
/// implemented. A goal may not close while its own final answer says part of it
/// waits for later.
private bool declaresDeferredWork(string text)
{
    const plain = text.toLower.replace("*", "").replace("_", " ").splitLines.join(" ");
    enum negativePattern =
        `\bnot\s+(?:yet\s+)?(?:implemented|done|addressed|verified|passed|complete|completed|finished|ready|updated|fixed|run|tested|checked)\b|` ~
        `\bnot\s+(?:all|every|everything|anything|something)\b[^.;\n]{0,60}\b(?:verified|complete|completed|done|finished|tested|passing|passed|working)\b|` ~
        `\b(?:isn't|aren't|wasn't|weren't|hasn't|haven't|hadn't)\s+(?:yet\s+|been\s+)?(?:complete|completed|finished|done|ready|updated|fixed|run|tested|checked|verified)\b|` ~
        `\b(?:has|have|had)\s+not\s+(?:yet\s+)?been\s+(?:run|tested|verified|checked|done|completed|implemented|fixed)\b|` ~
        `\b(?:can't|cannot|couldn't|could not|wasn't able to|weren't able to|was not able to|were not able to|am not able to|isn't able to|aren't able to|not able to|unable to)\s+(?:yet\s+)?(?:verify|test|check|confirm|run|complete|finish|validate|get\s+(?:it\s+|this\s+)?working|make\s+(?:it\s+|this\s+)?work)\b|` ~
        `\b(?:didn't|did not|doesn't|does not|won't|will not|hasn't|haven't|has not|have not|hadn't|had not)\s+(?:yet\s+)?(?:pass(?:ed)?|work|run|finish|finished|complete|completed|test|tested|check|checked|verify|verified|fix|fixed|implement|implemented|resolve|resolved|solve|solved|address|addressed)\b|` ~
        `\b(?:isn't|aren't|is not|are not)\s+(?:yet\s+)?(?:working|passing|green|fixed|ready|functional)\b|` ~
        `\bnothing\s+(?:is|are|was|were)\s+(?:complete|completed|done|finished|verified|working|green)\b|` ~
        `\bnone\s+of\s+[^.;\n]{0,40}\b(?:passed|pass|completed|finished|verified)\b|` ~
        `\bno\s+(?:verification|tests?|checks?|testing|review|validation)\s+yet\b|` ~
        `\b(?:hasn't|haven't|has not|have not|hadn't|had not)\s+(?:yet\s+)?(?:happened|occurred|started|begun)\b|` ~
        `\bnot\s+yet\b|` ~
        `\bnot\s+passing\b|` ~
        `\bnot\s+(?:yet\s+)?in\s+place\b|` ~
        `\b(?:still|yet)\s+to\s+(?:be\s+)?(?:done|complete|completed|implemented|verified|tested|run|checked|fixed|updated|addressed)\b`;
    enum positivePattern =
        `\b(?:is|are|was|were|remains?|stays?|left|kept|still) (?:currently |still )?(?:deferred|postponed|shelved|on hold)\b|` ~
        `\b(?:deferred|postponed|shelved) (?:to|until|for) (?:a |the )?(?:later|next|future|follow-up|follow up)\b|` ~
        `\b(?:left|kept|put|held)\s+(?:for|to|until)\s+(?:later|(?:the\s+)?next\s+(?:pass|turn|round|iteration|step|time)|(?:a\s+)?future\s+(?:pass|turn|round))\b|` ~
        `\bhalf-?finished\b|` ~
        `\b(?:future work|pending work|deferred work|unresolved work)\b|` ~
        `\bunresolved\s+(?:items?|issues?|work|tasks?|steps?|outcomes?|checks?)\b|` ~
        `\bonly\s+(?:part|a\s+part|some|a\s+portion)\b[^.;\n]{0,60}\b(?:done|complete|completed|finished|implemented|verified|working)\b|` ~
        `\bonly\s+(?:the\s+)?[\w-]+\s+(?:is|are|was|were)\s+(?:done|complete|completed|finished|implemented|verified|working)\b|` ~
        `\bonly\s+partial(?:ly)?\b|` ~
        `\bran\s+out\s+of\s+time\b|` ~
        `\b(?:bug|issue|problem|failure|error|defect|regression|crash)s?\s+(?:still\s+)?persists?\b|` ~
        `\b(?:is|are|remains?|stays?)\s+(?:still\s+)?red\b|` ~
        `\b(?:work|changes?|tests?|checks?|verification|review|attention|fix(?:es)?)\b\s+(?:is|are|was|were)\s+(?:still\s+)?(?:needed|required|necessary|pending|outstanding)\b|` ~
        `\bremains?\s+to\s+(?:be\s+)?(?:verify|verified|test|tested|check|checked|fix|fixed|complete|completed|implement|implemented|run|update|updated)\b|` ~
        `\b(?:blocked|waiting)\s+(?:on|for|until)\b|` ~
        `\b(?:still|remains?)\s+blocked\b|\b(?:is|are)\s+(?:still\s+)?blocked\b|` ~
        `\b(?:still\s+)?(?:needs?|requires?)(?:\s+(?:further|more))?(?:\s+to(?:\s+be)?)?\s+(?:testing|tested|tests?|verification|verify|verified|checking|checked|checks?|running|run|fixing|fixed|implementation|implementing|updating|updated|work|attention|review)\b|` ~
        `\b(?:pending|awaiting)\b|` ~
        `\b(?:is|are|remains?|stays?|there(?:'s|\s+is|\s+are))\s+still\b[^.;\n]{0,70}\b(?:issue|problem|bug|defect|gap|work|task|step|item|check|test|verification|migration|outcome|open|unresolved|pending)\b|` ~
        `\b(?:is|are|remains?|stays?)\s+(?:still\s+)?(?:in\s+progress|unfinished|incomplete|unresolved|unverified|untested|partial(?:ly)?)\b|` ~
        `\b(?:goal|outcome|work|task|issue|problem|item|step|migration|fix|implementation)\b[^.;\n]{0,35}\b(?:is|are|remains?|stays?|still)\s+(?:still\s+)?open\b|` ~
        `\bwork\s+in\s+progress\b|` ~
        `\b(?:still|currently)\s+(?:working|in\s+progress|underway|ongoing)\b|` ~
        `\bpartially\s+(?:implemented|done|complete|completed|finished|working)\b|` ~
        `\bpartial(?:ly)?\s+(?:implementation|completion|fix|work)\b|` ~
        `\b(?:is|are|was|were|remains?|still)\s+missing\b|\bmissing\s+(?:work|feature|implementation|tests?|checks?|steps?|outcomes?|items?|coverage|functionality)\b|` ~
        `\b(?:still|yet)\s+(?:has|have|had)\s+(?:an?\s+)?(?:issue|problem|bug|defect|failure|error)s?\b|` ~
        `\b(?:bug|issue|problem|defect|failure|error|gap|item|step|task|work|check|test|verification|migration|outcome)s?\s+(?:still\s+)?remains?\b|` ~
        `\b(?:will|i'll|we'll)\s+(?:finish|complete|do|address|fix|verify|test|run|check|update|handle|revisit)\b[^.;\n]{0,90}\blater\b|` ~
        `\b(?:finish|complete|address|verify|test|update|handle|revisit)\b[^.;\n]{0,90}\blater\b|` ~
        `\bnext\s+(?:pass|turn|round|iteration)\b`;
    bool open(string pattern, bool positive)
    {
        foreach (found; matchAll(plain, regex(pattern)))
        {
            const start = found.pre.length;
            const end = start + found.hit.length;
            if (clauseNegatedBefore(plain, start)) continue;
            if (positive &&
                matchFirst(found.hit, regex(`\b(?:not|never|no|nothing|without|none)\b|n't\b`)).length)
                continue;
            if (declaredNoneAfter(plain, end)) continue;
            if (resolvedOrHistorical(plain, start, end)) continue;
            return true;
        }
        return false;
    }
    return open(negativePattern, false) || open(positivePattern, true);
}

private string goalStringField(const ref JSONValue value, string key)
{
    if (value.type != JSONType.object) return "";
    if (auto found = key in value.object)
        if (found.type == JSONType.string) return found.str.strip();
    return "";
}

private bool exploratoryProof(string proof)
{
    return proof == "research" || proof == "action" ||
        proof.startsWith("verify|") || proof.startsWith("verify-current|") ||
        proof.startsWith("verify-settled|");
}

private string normalizedGoalText(string text)
{
    import std.string : split;
    return text.strip.toLower.split().join(" ");
}

/// An open-ended goal cannot be narrowed by its own completion assessment.
/// Known limits and scope exclusions must be resolved or recorded as an
/// explicit user decision/dependency instead of self-waived.
private bool declaresScopeExclusion(string text)
{
    const plain = text.toLower.replace("*", "").replace("_", " ").splitLines.join(" ");
    enum pattern =
        `\b(?:outside|out\s+of|beyond)\s+(?:the\s+|this\s+|our\s+)?(?:goal\s+|task\s+)?scope\b|` ~
        `\bnot\s+(?:in|within|part\s+of)\s+(?:the\s+|this\s+|our\s+)?(?:goal\s+|task\s+)?scope\b|` ~
        `\b(?:not\s+part\s+of|excluded\s+from)\s+(?:the\s+|this\s+)?(?:goal|scope|task)\b|` ~
        `\b(?:documented|remaining)\s+boundar(?:y|ies)\b|` ~
        `\b(?:known|remaining|documented)\s+limitations?\b|` ~
        `\b(?:in|within|for|on|across)\s+(?:the\s+|this\s+|our\s+)?(?:already\s+)?(?:verified|tested|exercised|checked|covered|reviewed|probed|observed|inspected|targeted|sampled|attempted)\s+(?:[\w-]+\s+){0,2}(?:scope|path|flow|scenario|scenarios|case|cases|area|areas|workspace|workflow|surface|range|portion|subset|slice|window|route|app|program|project|implementation|change|changes)\b|` ~
        `\b(?:for|within|in)\s+(?:the\s+|this\s+)?(?:verified|exercised|tested)\s+(?:scope|path|flow|case|scenario)\b`;
    foreach (found; matchAll(plain, regex(pattern)))
    {
        const position = found.pre.length;
        const end = position + found.hit.length;
        if (clauseNegatedBefore(plain, position)) continue;
        if (declaredNoneAfter(plain, end)) continue;
        return true;
    }
    return false;
}

/// A continuous "start/keep <verb>ing ... until <condition>" goal names an
/// ongoing process whose stopping condition advances it to the next phase. A
/// completion assessment that admits the condition was never encountered or
/// needed reports the process is still running, so the goal remains active.
private bool declaresUnmetProcessCondition(string goal, string text)
{
    const g = goal.toLower.replace("*", "").replace("_", " ").splitLines.join(" ");
    const loop = matchFirst(g, regex(
        `\b(?:start|begin|keep|continue|always|never\s+stop)\s+\w+ing\b[^.;\n]{0,160}\buntil\b|` ~
        `\b(?:keep|continue)\s+(?:to\s+)?(?:working|going|running)\b[^.;\n]{0,120}\buntil\b`)).length > 0;
    if (!loop) return false;
    const plain = text.toLower.replace("*", "").replace("_", " ").splitLines.join(" ");
    enum pattern =
        `\b(?:no|nothing)\b[^.;\n]{0,70}\b(?:roadblock|blocker|blocking\s+issue|violation|failure|defect|trigger|obstacle)\b[^.;\n]{0,50}\b(?:was|were|is|are|has\s+been|have\s+been|got|been)?\s*(?:encountered|hit|found|observed|needed|required|occurred|reached|reported)\b|` ~
        `\b(?:did\s+not|didn't|never|not)\s+(?:hit|hits|encounter|encountered|find|found|observe|observed|reach|reached|run\s+into)\b[^.;\n]{0,50}\b(?:roadblock|blocker|violation|failure|defect|trigger|obstacle)\b|` ~
        `\bwithout\s+(?:hitting|encountering|finding|reaching|a|any)\b[^.;\n]{0,50}\b(?:roadblock|blocker|violation|failure|defect|trigger|obstacle)\b`;
    return matchFirst(plain, regex(pattern)).length > 0;
}

private string openEndedGoalError(const ref ChatSession session,
    const ref JSONValue value, string summary)
{
    import auroraopencode.taskflow : taskEvidenceIndex;
    const minProbes = 2;
    const recorded = taskEvidenceIndex(session, false);
    auto exploration = "exploration" in value.object;
    if (exploration is null || exploration.type != JSONType.array ||
        exploration.array.length < minProbes)
        return "Open-ended goals require exploration evidence: include an exploration array " ~
            "with at least 2 distinct probes. Each probe must name the question, what was tried, " ~
            "what was observed, and successful tool-call IDs.";
    bool[string] probeKeys;
    bool[string] explorationEvidence;
    bool[string] exploratoryEvidence;
    foreach (entry; exploration.array)
    {
        if (entry.type != JSONType.object)
            return "Each exploration probe must be an object with question, probe, observation and evidence.";
        const question = goalStringField(entry, "question");
        const probe = goalStringField(entry, "probe");
        const observation = goalStringField(entry, "observation");
        if (!question.length || !probe.length || !observation.length)
            return "Each exploration probe requires non-empty question, probe and observation text.";
        auto evidence = "evidence" in entry.object;
        if (evidence is null || evidence.type != JSONType.array || !evidence.array.length)
            return "Exploration probe evidence must name at least one successful observation or check tool-call ID.";
        bool useful;
        foreach (item; evidence.array)
        {
            if (item.type != JSONType.string || !item.str.strip.length)
                return "Exploration probe evidence must contain successful recorded tool-call IDs.";
            const id = item.str.strip;
            auto recordedProof = id in recorded;
            if (recordedProof is null)
                return "Exploration probe evidence '" ~ id ~ "' is not a successful recorded result on the active task.";
            if (exploratoryProof(*recordedProof))
            {
                useful = true;
                exploratoryEvidence[id] = true;
            }
            explorationEvidence[id] = true;
        }
        if (!useful)
            return "Each exploration probe must cite an observation, action or check result, not only edits or bookkeeping.";
        probeKeys[(question ~ "\n" ~ probe).toLower] = true;
    }
    if (probeKeys.length < minProbes)
        return "Open-ended goals require at least 2 distinct exploration probes, each recording a different question and probe.";
    if (exploratoryEvidence.length < minProbes)
        return "Exploration probes must cite at least 2 distinct successful evidence IDs from observation, action or check results rather than repeating one receipt; edits do not establish independent exploration.";

    auto satisfaction = "satisfaction" in value.object;
    if (satisfaction is null || satisfaction.type != JSONType.object)
        return "Open-ended goals require an independent satisfaction assessment: include " ~
            "satisfaction{goal, met, assessment, evidence} grounded in the exploration probes.";
    const claimedGoal = goalStringField(*satisfaction, "goal");
    if (normalizedGoalText(claimedGoal) != normalizedGoalText(session.goal))
        return "satisfaction.goal must quote the original goal wording; an open-ended goal cannot be redefined by the completion assessment.";
    auto met = "met" in (*satisfaction).object;
    if (met is null || met.type != JSONType.true_)
        return "satisfaction.met must be true; an open-ended goal cannot complete while satisfaction is unmet or unassessed.";
    const assessment = goalStringField(*satisfaction, "assessment");
    if (!assessment.length)
        return "satisfaction requires a concrete assessment against the original goal wording.";
    auto satisfactionEvidence = "evidence" in (*satisfaction).object;
    if (satisfactionEvidence is null || satisfactionEvidence.type != JSONType.array ||
        !satisfactionEvidence.array.length)
        return "satisfaction.evidence must cite exploration or check evidence supporting the goal assessment.";
    bool linked;
    foreach (entry; satisfactionEvidence.array)
    {
        if (entry.type != JSONType.string || !entry.str.strip.length)
            return "satisfaction.evidence must contain successful recorded tool-call IDs.";
        const id = entry.str.strip;
        if ((id in recorded) is null)
            return "satisfaction evidence '" ~ id ~ "' is not a successful recorded result on the active task.";
        if (id in explorationEvidence) linked = true;
    }
    if (!linked)
        return "satisfaction.evidence must include at least one recorded exploration probe ID so the assessment is grounded in actual exploration.";

    string assessmentContext = summary ~ "\n" ~ assessment ~ "\n" ~ currentAnswerProse(session);
    auto review = "review" in value.object;
    if (review !is null && review.type == JSONType.object)
        assessmentContext ~= "\n" ~ goalStringField(*review, "assessment");
    auto coverage = "coverage" in value.object;
    if (coverage !is null && coverage.type == JSONType.array)
        foreach (row; coverage.array)
            if (row.type == JSONType.object)
                assessmentContext ~= "\n" ~ goalStringField(row, "outcome");
    if (declaresUnmetGoal(assessmentContext) || declaredUnfinishedWork(assessmentContext).length ||
        declaresDeferredWork(assessmentContext))
        return "satisfaction.assessment still reports unresolved, deferred or unmet work; the open-ended goal remains active.";
    if (declaresScopeExclusion(assessmentContext))
        return "Open-ended goals cannot close by excluding a known limitation or part of the goal as outside scope. " ~
            "Resolve that boundary, or record an explicit user-approved scope decision or evidenced dependency first.";
    if (declaresUnmetProcessCondition(session.goal, assessmentContext))
        return "This process goal stays active while its stated stopping condition has not been reached. " ~
            "An incremental change or an admission that no roadblock/violation was encountered is not completion; " ~
            "continue improving the program toward the goal's condition, or record an evidenced user-approved dependency.";
    return "";
}

private enum goalResumeLead = "The user resumed the saved persistent goal.";
private enum goalStartLead = "The user started the saved persistent goal again.";
private enum goalReplaceLead = "The user replaced the persistent goal.";

/// The latest human request or goal start is a work boundary. Starting,
/// resuming, or answering a new request is not completion: the recorded plan and
/// verification predate it, so completion is refused until that interval records
/// a substantive action or a plan change.
public bool goalRequestWithoutNewEvidence(const ref ChatSession session)
{
    import auroraopencode.taskflow : evidenceKind;
    const path = activeMessagePath(session);
    size_t start = size_t.max;
    foreach_reverse (i, index; path)
    {
        const ref message = session.messages[index];
        if (message.role != "user") continue;
        if (!message.internal ||
            message.content.startsWith(goalResumeLead) ||
            message.content.startsWith(goalStartLead) ||
            message.content.startsWith(goalReplaceLead))
        {
            start = i;
            break;
        }
    }
    if (start == size_t.max) return false;
    foreach (i; start + 1 .. path.length)
    {
        const ref message = session.messages[path[i]];
        if (message.role != "tool" || message.failed) continue;
        const kind = evidenceKind(message);
        if (kind == "edit" || kind == "action" || kind == "verify" ||
            message.toolName == "update_plan" ||
            message.toolName == "update_subplan")
            return false;
    }
    return true;
}

/// A completion summary that reports the requested outcome as unmet is not a
/// completion. `goal_complete` is the only way to stop automatic continuation,
/// so accepting "closed as a critical failure" let an unfinished goal end
/// without the user's cooperation. Match only wording that asserts the current
/// result, not a description of a defect that was fixed.
private bool declaresUnmetGoal(string summary)
{
    const text = summary.toLower.replace("*", "").replace("_", " ").splitLines.join(" ");
    enum pattern =
        `\bgoal (?:is|was|remains|remained|has been|is still) (?:unmet|incomplete|not (?:met|achieved|complete|completed|satisfied|fulfilled))\b|` ~
        `\b(?:is|was|remains|remained|found|recorded as|closed as) (?:still )?(?:unmet|incomplete)\b|` ~
        `\b(?:is|are|was|were|has|have) (?:still )?not (?:been )?(?:achieved|met|satisfied|fulfilled|completed?)\b|` ~
        `\b(?:does not|did not|doesn't|didn't) meet\b|` ~
        `\b(?:fails?|failed) (?:the )?acceptance\b|\bacceptance (?:still )?(?:fails?|failed)\b|` ~
        `\b(?:recorded as|closed as|remains|remained|result is|result remains) (?:a |the )?(?:total |critical )?failure\b|` ~
        `\bnot an? (?:[\w.-]+ ){0,3}success\b|` ~
        `\bnot\s+all\b[^.;\n]{0,70}\b(?:complete|completed|done|finished|verified|met|addressed)\b|` ~
        `\bnot\s+(?:yet\s+)?(?:complete|completed|finished|done|implemented|verified|met|achieved|satisfied|fulfilled)\b|` ~
        `\b(?:isn't|aren't|wasn't|weren't|hasn't|haven't|hadn't)\s+(?:yet\s+|been\s+)?(?:complete|completed|finished|done|ready|verified)\b|` ~
        `\b(?:goal|outcome|result|task|work|implementation|feature)\b[^.;\n]{0,40}\b(?:is|are|remains?|stays?|was|were)\s+(?:still\s+)?(?:open|incomplete|unfinished|partial(?:ly)?)\b|` ~
        `\bpartially\s+(?:implemented|done|complete|completed|finished)\b|` ~
        `\b(?:goal|task|work|outcome|result)\b[^.;\n]{0,35}\b(?:cannot|can't|can not|will not|won't|could not|couldn't|was not able to|were not able to)\s+(?:be\s+)?(?:complete|completed|finish|finished|achieve|achieved|meet|met|verify|verified|deliver|delivered|fix|fixed|pass|passed)\b`;
    foreach (found; matchAll(text, regex(pattern)))
    {
        const start = found.pre.length;
        const end = start + found.hit.length;
        // A past failure that was repaired, or a clause that continues with
        // the successful current result, is not a claim that the goal is still
        // unmet. Without this, "the goal was not achieved before this fix; it
        // now passes" could never close the goal.
        if (resolvedOrHistorical(text, start, end)) continue;
        return true;
    }
    enum failurePattern =
        `\b(?:build|tests?|suite|checks?|verification|renderer|app|application|program|implementation|feature|parser|gui|installer|goal|task|outcome|work)\b[^.;\n]{0,45}\b(?:still\s+)?(?:fails?|failed|failing|broken|crash(?:es|ed|ing)?)\b|` ~
        `\bstill\s+(?:fails?|failing|broken)\b|` ~
        `\bthere\s+(?:is|are)\s+(?:still\s+)?(?:a\s+|an\s+)?(?:failing|broken|failed)\b`;
    foreach (found; matchAll(text, regex(failurePattern)))
    {
        const start = found.pre.length;
        const end = start + found.hit.length;
        if (clauseNegatedBefore(text, start) ||
            matchFirst(found.hit, regex(`\b(?:not|never|no|nothing|without|none)\b|n't\b`)).length ||
            resolvedOrHistorical(text, start, end))
            continue;
        return true;
    }
    return false;
}

/// The final prose answer at the end of the current no-action interval. Once a
/// tool has produced a result, the plan and its receipts decide completion;
/// stale prose from before that work must not veto it.
private string currentAnswerProse(const ref ChatSession session)
{
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.role == "tool") break;
        if (message.role == "assistant" && message.failed) break;
        if (message.role == "user" && !message.internal) break;
        if (message.role == "assistant" && !message.internal &&
            !message.toolCalls.length && message.content.strip.length)
            return message.content;
    }
    return "";
}

/// Validate a model's `goal_complete` request. Completion is refused while the
/// user's goal is paused/completed, while verification is outstanding, or while
/// the durable checklist still has unfinished outcomes.
/// Evidence that only records inspection or planning does not prove an outcome
/// goal. A goal phrased as a result ("ensure", "bring", "perfectly placed")
/// needs a change, an action or a passing check; otherwise the model can close
/// it after reading a file and the goal bar reports completion before any work.
private bool goalWorkProven(const ref ChatSession session, const string[] ids)
{
    import auroraopencode.taskflow : taskEvidenceIndex, taskHasActionEvidence;
    if (!taskHasActionEvidence(session)) return false;
    const index = taskEvidenceIndex(session);
    foreach (id; ids)
    {
        auto proof = id in index;
        if (proof is null) continue;
        const kind = *proof;
        if (kind == "edit" || kind == "action" ||
            kind.startsWith("verify|") || kind.startsWith("verify-current|") ||
            kind.startsWith("verify-settled|"))
            return true;
    }
    return false;
}

public string goalCompletionError(const ref ChatSession session, string arguments)
{
    import auroraopencode.taskstate : taskCompletionNeeded, taskCompletionValid, taskControlError;
    if (session.goal.length == 0) return "There is no persistent goal to complete.";
    if (session.goalStatus != "active")
        return "The persistent goal is " ~
            (session.goalStatus.length ? session.goalStatus : "not active") ~
            "; it cannot be completed from this turn.";
    JSONValue value;
    try value = parseJSON(arguments);
    catch (Exception) return "goal_complete requires valid JSON. Continue the goal with tools.";
    if (value.type != JSONType.object) return "goal_complete requires a JSON object.";
    string field(string key)
    {
        if (auto found = key in value.object)
            if (found.type == JSONType.string) return found.str.strip();
        return "";
    }
    if (!field("summary").length)
        return "goal_complete requires a concise summary of the verified result.";
    const answerGoal = goalIsAnswerTurn(session);
    // A resume or a new instruction starts a new work interval for outcome
    // goals. Plan and verification from before that boundary cannot certify
    // it; the latest request must record new work first. An answer goal is
    // proved by its reply itself, not by a mutation receipt.
    if (!answerGoal && goalRequestWithoutNewEvidence(session))
        return "The latest request has no new work yet. The recorded plan and verification predate it; " ~
            "take a substantive action or update the plan before calling goal_complete.";
    // A summary that reports the requested outcome as unmet cannot complete
    // the goal, whatever receipts or checklist state the turn has. Automatic
    // continuation stops only through goal_complete, so accepting this wording
    // ended an unfinished goal without the user's cooperation.
    if (!answerGoal && declaresUnmetGoal(field("summary")))
        return "goal_complete cannot close a goal whose summary reports the requested outcome as unmet or failed. " ~
            "The persistent goal remains active. Do work on the unfinished outcome with the available tools; " ~
            "an audit that finds the goal unmet is a result to act on, not completion. " ~
            "Call goal_complete only once the requested outcome is achieved and its checks pass. " ~
            "If an essential user-owned fact prevents completion, call request_input with that fact and blocked_steps.";
    // Resume and status questions do not invalidate current deliverable proof.
    // Actual mutations invalidate verification through the workspace revision.
    // Report remaining work before asking the model to repair receipt IDs.
    // Otherwise an already-finished archive sent the agent through thirteen
    // history lookups only to discover it still needed an accepted check.
    if (session.verificationStatus == "required" || session.verificationStatus == "failed")
        return "Verification is still outstanding. Call verify with inline inputs naming the actual deliverables " ~
            "and steps running the relevant check. A custom run may succeed without an accepted receipt. " ~
            "Use the accepted toolCallId in goal_complete. No saved recipe, extra framework or history search is required.";
    // An answer-only goal is proved by the answer itself. Action goals still
    // need real receipts so prose cannot stand in for completed work.
    if (!answerGoal)
    {
        auto evidence = "evidence" in value.object;
        if (evidence is null || evidence.type != JSONType.array || !evidence.array.length)
            return "goal_complete requires concrete evidence: successful tool-call IDs or check receipts.";
        import auroraopencode.taskflow : taskEvidenceIndex;
        const recorded = taskEvidenceIndex(session, false);
        size_t usable;
        string[] cited;
        foreach (entry; evidence.array)
        {
            if (entry.type != JSONType.string || !entry.str.strip().length)
                return "goal_complete evidence must contain successful recorded tool-call IDs.";
            const id = entry.str.strip();
            if ((id in recorded) is null)
                return "goal_complete evidence '" ~ id ~ "' is not a successful recorded result on the active task. " ~
                    "Use the toolCallId from the actual result; do not invent a receipt.";
            ++usable;
            cited ~= id;
        }
        if (!usable) return "goal_complete evidence must contain non-empty tool-call IDs or check receipts.";
        if (!goalWorkProven(session, cited))
            return "goal_complete evidence only records inspection or planning, not the goal's deliverable. " ~
                "This goal asks for an outcome, so make the change, take the action or run the check it requires " ~
                "and cite that result. A summary of intended work does not complete it.";
    }
    else if (auto evidence = "evidence" in value.object)
        if (evidence.type != JSONType.array)
            return "goal_complete evidence must be an array of tool-call IDs.";

    // Deferred means unfinished. A goal never completes with work parked for a
    // later turn, even when the item is an optional follow-up.
    import auroraopencode.taskcontext : taskExcerpt;
    foreach (item; session.contract.workItems)
        if (item.step.status == "deferred")
            return "A work item is deferred (" ~ taskExcerpt(item.step.text, 120) ~ "). " ~
                "A deferred item is unfinished work: complete it and record its evidence " ~
                "before calling goal_complete. The persistent goal never completes with deferred work.";

    if (answerGoal && goalOutstandingWork(session))
        return "The persistent goal still has open recorded work. Finish the remaining outcomes " ~
            "before calling goal_complete; the goal remains active.";

    if (!answerGoal)
    {
        string declared = declaredUnfinishedWork(field("summary"));
        if (!declared.length)
            declared = declaredUnfinishedWork(currentAnswerProse(session));
        if (declared.length)
            return "goal_complete still names unresolved work (" ~ declared ~ "). " ~
                "Finish it with tools or record it as an outcome with update_plan and " ~
                "complete it with evidence, then call goal_complete again.";
        if (declaresDeferredWork(field("summary") ~ "\n" ~ currentAnswerProse(session)))
            return "goal_complete cannot complete a goal whose summary or answer leaves work " ~
                "deferred, postponed or not yet implemented. Finish that work with tools and " ~
                "verify it, then call goal_complete again. The persistent goal never completes " ~
                "with deferred work.";
    }
    if (goalIsOpenEnded(session.goal))
    {
        const openEndedError = openEndedGoalError(session, value, field("summary"));
        if (openEndedError.length) return openEndedError;
    }
    if (taskCompletionNeeded(session) && !taskCompletionValid(session))
    {
        try
        {
            auto assessment = parseJSON(arguments); assessment["action"] = "complete";
            const error = taskControlError(session, assessment.toString());
            if (error.length) return error;
        }
        catch (Exception) { return "Goal delivery requires a structured outcome assessment."; }
    }

    return "";
}
