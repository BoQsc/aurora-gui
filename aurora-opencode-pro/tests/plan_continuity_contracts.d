module plan_continuity_contracts;

// A follow-up that points at the work in flight must not start a new task:
// archiving the task cleared `taskSteps`, which hid the detached plan card
// until the agent recorded a replacement plan, so the plan appeared to vanish
// and randomly reappear. These are the request shapes that used to do it.

import auroraopencode.core;
import auroraopencode.taskflow : acceptTaskRequest, planUpdateError;
import auroraopencode.taskmutation : applyTaskPlan;
import std.stdio : writeln;
import std.string : indexOf;

private void append(ref ChatSession session, string id, string role, string content)
{
    ChatMessage message;
    message.id = id;
    message.parentId = session.activeLeafId;
    message.role = role;
    message.content = content;
    session.messages ~= message;
    session.activeLeafId = id;
}

private void request(ref ChatSession session, string id, string text)
{
    append(session, id, "user", text);
    acceptTaskRequest(session, text, id);
}

int main()
{
    ChatSession session;
    request(session, "u1", "Fill the form and report the result.");
    const task = session.contract.id;
    const objective = session.objective;
    session.taskStatus = "active";
    session.taskSteps = [
        TaskStep("Locate the page", "completed", "locate"),
        TaskStep("Fill the fields", "in_progress", "fill"),
        TaskStep("Report the result", "pending", "report")];

    // Sending the same request twice (a duplicate submit) is the same task.
    request(session, "u2", "Fill the form and report the result.");
    assert(session.contract.id == task && session.objective == objective &&
        session.taskSteps.length == 3 && !session.taskArchive.length,
        "A repeated request archived the live task and cleared its plan");

    // A complaint that the agent is not acting continues the work.
    request(session, "u3",
        "just identify root cause and start working on fix why you are wasting time");
    assert(session.contract.id == task && session.objective == objective &&
        session.taskSteps.length == 3 && !session.taskArchive.length,
        "A progress complaint archived the live task and cleared its plan");

    // An additive follow-up extends the current checklist.
    request(session, "u4", "add also a preview of the attached image");
    assert(session.contract.id == task && session.objective == objective &&
        session.taskSteps.length == 3 && !session.taskArchive.length,
        "An additive follow-up archived the live task and cleared its plan");

    // A retry of the same work keeps the recorded outcomes.
    request(session, "u5", "try to find the window again");
    assert(session.contract.id == task && session.objective == objective &&
        session.taskSteps.length == 3 && !session.taskArchive.length,
        "A retry archived the live task and cleared its plan");

    // The stable outcome IDs survive those follow-ups, so the model's next
    // plan update still applies instead of failing "unknown stable step ID".
    applyTaskPlan(session,
        `{"plan_mode":"patch","plan":[` ~
        `{"id":"fill","status":"completed"},{"id":"report","status":"in_progress"}]}`);
    assert(session.taskSteps.length == 3, "The follow-up lost the recorded outcomes");
    bool filled, reporting;
    foreach (step; session.taskSteps)
    {
        if (step.id == "fill") filled = step.status == "completed";
        if (step.id == "report") reporting = step.status == "in_progress";
    }
    assert(filled && reporting, "A plan patch after a follow-up no longer matches the live outcomes");

    // An empty full snapshot or replacement is not a plan update: it would
    // erase the checklist the user is watching. An ordinary empty merge is
    // still a no-op and remains allowed.
    assert(planUpdateError(session, `{"plan_mode":"full","plan":[]}`,
        session.taskSteps).indexOf("empty snapshot") >= 0,
        "An empty full snapshot was allowed to wipe the live plan");
    assert(planUpdateError(session, `{"replace_entire_plan":true,"plan":[]}`,
        session.taskSteps).indexOf("empty snapshot") >= 0,
        "An empty replacement was allowed to wipe the live plan");
    assert(!planUpdateError(session, `{"plan":[]}`, session.taskSteps).length,
        "An ordinary empty plan update became an error");

    // An explicitly new task still starts fresh, and the plan it replaced stays
    // in the conversation's history so the card's history strip can show it.
    request(session, "u6", "new task: build the notepad");
    assert(session.objective == "new task: build the notepad" &&
        session.taskSteps.length == 0 && session.taskArchive.length == 1,
        "An explicit new task did not start a new task");
    bool keptPlan;
    foreach (entry; session.planHistory)
        if (entry.steps.length == 3) keptPlan = true;
    assert(keptPlan, "The replaced plan was not kept in the conversation's plan history");

    // A plan restored with the session (no revision recorded by this run) is
    // still kept when a new task replaces it.
    ChatSession restored;
    request(restored, "u1", "Fill the form and report the result.");
    restored.taskSteps = [TaskStep("Fill the fields", "in_progress", "fill")];
    restored.planHistory = null;
    request(restored, "u2", "new task: build the notepad");
    assert(restored.planHistory.length == 1 &&
        restored.planHistory[0].steps.length == 1 &&
        restored.planHistory[0].steps[0].id == "fill",
        "The restored plan was not kept in the conversation's plan history");

    // A status note after completed work may start a new task; the completed
    // plan must still be recoverable from history rather than only the archive.
    ChatSession done;
    request(done, "u1", "add image previews");
    done.taskSteps = [TaskStep("Show the preview", "completed", "preview")];
    done.taskStatus = "completed";
    request(done, "u2", "computer use yra aktyvyotas");
    assert(done.taskSteps.length == 0 && done.taskArchive.length == 1,
        "The note after completion did not start a new task");
    assert(done.planHistory.length == 1 && done.planHistory[0].steps.length == 1,
        "The completed plan was not retained in the conversation's history");

    writeln("PASS continuing follow-ups keep the live plan; a new task keeps the replaced plan in history");
    return 0;
}
