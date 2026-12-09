module plan_consistency_contracts;

import auroraopencode.core;
import auroraopencode.taskflow;
import std.json : JSONValue, parseJSON;
import std.stdio : writeln;
import std.string : indexOf;

void append(ref ChatSession s, string id, string role, string text, string tool = "")
{
    ChatMessage m;
    m.id = id; m.parentId = s.activeLeafId; m.role = role; m.content = text;
    m.toolName = tool; m.toolCallId = tool.length ? id : "";
    s.messages ~= m; s.activeLeafId = id;
}

int main()
{
    ChatSession s;
    append(s, "request", "user", "Implement two document outcomes.");
    acceptTaskRequest(s, s.messages[0].content, "request");
    append(s, "inspect", "tool", "Existing documents inspected", "read");
    append(s, "first-write", "tool", "First document saved", "write");
    const initial =
        `{"plan":[{"id":"a","step":"First outcome","status":"in_progress","kind":"edit","done":"First document saved"},` ~
        `{"id":"b","step":"Second outcome","status":"pending","kind":"edit","done":"Second document saved"}]}`;
    auto base = parseJSON(initial);
    assert(!planUpdateError(s, initial, null).length);
    s.taskSteps = normalizedPlan(s, base["plan"], null);
    s.contract.work = workContextForPlan(s, s.taskSteps);

    // The submitted array is the order the model declared, so every row keeps
    // the position the submission gives it.
    auto extra = parseJSON(initial);
    extra["plan"].array ~= parseJSON(`{"id":"c","step":"Compatibility outcome","status":"pending"}`);
    auto extended = normalizedPlan(s, extra["plan"], s.taskSteps);
    assert(extended.length == 3 && extended[0].id == "a" &&
        extended[1].id == "b" && extended[2].id == "c",
        "A newly discovered outcome lost its declared position");
    const feedback = planUpdateText(s, extra.toString());
    assert(feedback.indexOf("2. [ ] Second outcome") >= 0 &&
        feedback.indexOf("3. [ ] Compatibility outcome") >= 0,
        "Tool feedback disagreed with the applied order");

    auto inserted = parseJSON(extra.toString());
    auto addition = inserted["plan"][2];
    inserted["plan"] = JSONValue([inserted["plan"][0], addition, inserted["plan"][1]]);
    auto appended = normalizedPlan(s, inserted["plan"], s.taskSteps);
    assert(appended[0].id == "a" && appended[1].id == "c" && appended[2].id == "b",
        "A new outcome submitted between existing outcomes lost its declared position");
    assert(workContextForPlan(s, appended).nextStepId == "c",
        "The applied plan disagreed with the declared next outcome");

    inserted["plan"] = JSONValue([addition, base["plan"][0], base["plan"][1],
        parseJSON(`{"id":"d","step":"Another discovered outcome","status":"pending"}`)]);
    appended = normalizedPlan(s, inserted["plan"], s.taskSteps);
    assert(appended[0].id == "c" && appended[1].id == "a" &&
        appended[2].id == "b" && appended[3].id == "d",
        "A prepended discovery was moved behind the existing rows");

    // Patch updates keep the existing row in place and append the new row.
    s.taskSteps = extended;
    const patch = parseJSON(`{"plan_mode":"patch","plan":[{"id":"b","status":"in_progress"},` ~
        `{"step":"Another discovered outcome","status":"pending"}]}`);
    auto patched = normalizedPlan(s, patch["plan"], s.taskSteps, true, true);
    assert(patched.length == 4 && patched[0].id == "a" && patched[1].id == "b" &&
        patched[2].id == "c" && patched[3].text == "Another discovered outcome",
        "A patch update or new patch outcome changed the plan order");

    // An omitted historical completion is restored above the submitted rows,
    // where finished work belongs.
    s.taskSteps = [TaskStep("First outcome", "completed", "a"),
        TaskStep("Second outcome", "in_progress", "b")];
    const omitted = parseJSON(`{"plan":[{"id":"b","step":"Second outcome","status":"in_progress"},` ~
        `{"id":"c","step":"Compatibility outcome","status":"pending"}]}`);
    auto retained = normalizedPlan(s, omitted["plan"], s.taskSteps);
    assert(retained.length == 3 && retained[0].id == "a" &&
        retained[1].id == "b" && retained[2].id == "c",
        "An omitted historical completion was not kept above the current rows");

    // Reported case: a plan whose first row was reopened and renamed, with new
    // work listed around it. Pinning the old rows and appending the new ones
    // produced pending -> completed -> in_progress -> pending and a card whose
    // first step was behind work that had already finished.
    s.taskSteps = [
        TaskStep("Add a persisted computer-use thinking setting", "pending", "settings"),
        TaskStep("Confirm how the computer tool resolves that model", "completed", "confirm"),
        TaskStep("Report the current computer-use model", "completed", "answer")];
    const regrouped = parseJSON(`{"plan":[
        {"id":"menu","step":"Inspect the Thinking control's context menu","status":"in_progress"},
        {"id":"settings","step":"Add a persisted computer-use thinking setting","status":"pending"},
        {"id":"apply","step":"Make the selected level drive computer-use rounds","status":"pending"},
        {"id":"verify","step":"Rebuild and verify the menu","status":"pending"}]}`);
    // Drive the default tool path exactly: a bare plan array is the ordered
    // merge form, not an incremental patch.
    auto regroupedSteps = normalizedPlan(s, regrouped["plan"], s.taskSteps,
        true, incrementalPlan(regrouped));
    string[] order;
    foreach (step; regroupedSteps) order ~= step.status;
    assert(order == ["completed", "completed", "in_progress", "pending",
        "pending", "pending"],
        "Completed history split the active plan's rows");
    assert(regroupedSteps[2].id == "menu" && regroupedSteps[3].id == "settings" &&
        regroupedSteps[4].id == "apply" && regroupedSteps[5].id == "verify",
        "The merge rewrote the declared order");
    // A submission that only updates known rows applies them in place, so a
    // progress-only bare array neither reorders nor truncates the checklist.
    auto withoutSettings = parseJSON(`{"plan":[
        {"id":"menu","step":"Inspect the Thinking control's context menu","status":"in_progress"},
        {"id":"apply","step":"Make the selected level drive computer-use rounds","status":"pending"}]}`);
    auto kept = normalizedPlan(s, withoutSettings["plan"], regroupedSteps,
        true, incrementalPlan(withoutSettings));
    assert(kept.length == 6 && kept[0].id == "confirm" && kept[0].status == "completed" &&
        kept[2].id == "menu" && kept[3].id == "settings" && kept[4].id == "apply" &&
        kept[5].id == "verify",
        "A progress-only update reordered or truncated the checklist");

    // Switching plans: the submission's own active step is the one position.
    // A retained row it does not mention is paused, not a second active row.
    s.taskSteps = [TaskStep("Open the channel's Videos tab", "in_progress", "videos-tab"),
        TaskStep("Read the listed videos", "pending", "list-videos")];
    const switchedPlans = parseJSON(`{"plan":[
        {"id":"repro","step":"Reproduce the routing defect","status":"in_progress"},
        {"id":"fix","step":"Fix route classification","status":"pending"}]}`);
    auto switched = normalizedPlan(s, switchedPlans["plan"], s.taskSteps,
        true, incrementalPlan(switchedPlans));
    assert(switched.length == 4 && switched[0].id == "repro" && switched[1].id == "fix" &&
        switched[2].id == "videos-tab" && switched[2].status == "pending" &&
        switched[3].id == "list-videos" && switched[3].status == "pending",
        "A retained active row kept a second plan position");

    // Reopening an existing plan: every submitted row keeps its recorded id, so
    // the update applies in place. The finished delivery row must not stay below
    // the reopened open rows (the card read active -> pending -> done).
    s.taskSteps = [
        TaskStep("Trace the turn-settle path", "in_progress", "repro"),
        TaskStep("Wire the plan continuation", "pending", "fix"),
        TaskStep("Add a behavioral fixture", "pending", "verify"),
        TaskStep("Rebuild and relaunch", "pending", "rebuild"),
        TaskStep("Assess delivery coverage", "completed", "deliver")];
    const reopenedPlan = parseJSON(`{"plan":[
        {"id":"repro","step":"Trace the turn-settle path","status":"in_progress"},
        {"id":"fix","step":"Wire the plan continuation","status":"pending"},
        {"id":"verify","step":"Add a behavioral fixture","status":"pending"},
        {"id":"rebuild","step":"Rebuild and relaunch","status":"pending"}]}`);
    auto reopened = normalizedPlan(s, reopenedPlan["plan"], s.taskSteps,
        true, incrementalPlan(reopenedPlan));
    string[] reopenedOrder;
    foreach (step; reopened) reopenedOrder ~= step.id;
    assert(reopenedOrder == ["deliver", "repro", "fix", "verify", "rebuild"],
        "A completed outcome stayed below the reopened open rows");

    // A row that names only an id and status updates that outcome and keeps
    // its recorded text, so a terse progress update needs no repetition.
    auto terse = parseJSON(`{"plan":[{"id":"settings","status":"completed"}]}`);
    assert(!planUpdateError(s, terse.toString(), regroupedSteps).length);
    auto terseSteps = normalizedPlan(s, terse["plan"], regroupedSteps,
        true, incrementalPlan(terse));
    bool terseRow;
    foreach (step; terseSteps)
        if (step.id == "settings")
        {
            terseRow = true;
            assert(step.status == "completed" &&
                step.text == "Add a persisted computer-use thinking setting",
                "An id-only progress row lost its recorded outcome");
        }
    assert(terseSteps.length == 6 && terseRow,
        "An id-only progress update dropped a row");

    // An explicit replacement may use the requested order.
    auto replacementOrder = normalizedPlan(s, inserted["plan"], s.taskSteps, false);
    assert(replacementOrder[0].id == "c",
        "Explicit user-directed replacement lost its requested order");

    // Duplicate and unknown stable IDs are still rejected.
    auto duplicate = parseJSON(initial);
    duplicate["plan"].array ~= parseJSON(`{"id":"a","step":"Duplicated identity","status":"pending"}`);
    assert(planUpdateError(s, duplicate.toString(), s.taskSteps).indexOf("update each outcome ID once per call") >= 0);
    const unknown = parseJSON(`{"plan_mode":"patch","plan":[{"id":"missing","status":"pending"}]}`);
    assert(planUpdateError(s, unknown.toString(), s.taskSteps).indexOf("unknown stable step ID") >= 0);

    // A detour updates the recorded position without reordering the plan.
    s.taskSteps = normalizedPlan(s, base["plan"], null);
    auto jump = parseJSON(initial);
    jump["plan"][0]["status"] = "pending";
    jump["plan"][1]["status"] = "in_progress";
    jump["explanation"] = "The second document establishes compatibility needed to finish the first.";
    assert(!planUpdateError(s, jump.toString(), s.taskSteps).length);
    auto paused = normalizedPlan(s, jump["plan"], s.taskSteps);
    const position = workContextForPlan(s, paused, jump);
    assert(position.stepId == "b" && position.returnTo == "First outcome",
        "A detour lost its return position");

    // "full" is an explicit ordered snapshot: it replaces the list instead of
    // re-appending earlier completed rows, which is what left holes and stale
    // rows in the plan card after a cleanup.
    import auroraopencode.taskmutation : applyTaskPlan;
    s.taskSteps = normalizedPlan(s, base["plan"], null);
    applyTaskPlan(s, `{"plan_mode":"full","plan":[{"step":"Single current outcome","status":"in_progress"}]}`);
    assert(s.taskSteps.length == 1 && s.taskSteps[0].text == "Single current outcome",
        "A full snapshot kept replaced rows");
    applyTaskPlan(s, `{"replace_entire_plan":true,"explanation":"Rebuild the checklist.","plan":[{"step":"Another outcome","status":"pending"}]}`);
    assert(s.taskSteps.length == 1 && s.taskSteps[0].text == "Another outcome",
        "A whole-plan replacement kept replaced rows");

    writeln("PASS plan updates keep the declared order, retain omitted completions above current work and reject duplicate IDs");
    return 0;
}
