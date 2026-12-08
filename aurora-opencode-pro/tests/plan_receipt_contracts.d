module plan_receipt_contracts;

import auroraopencode.core;
import auroraopencode.taskflow;
import auroraopencode.worktracking;
import auroraopencode.toolsettlement;
import auroraopencode.opencode_client : OpenCodeEvent;
import std.json : JSONValue, parseJSON;
import std.stdio : writeln;
import std.string : indexOf;

void append(ref ChatSession s, string id, string tool, bool failed = false, string check = "", string receiptScope = "")
{
    ChatMessage m;
    m.id = id; m.parentId = s.activeLeafId;
    m.role = "tool"; m.toolName = tool; m.toolCallId = id;
    m.failed = failed; m.verificationCheck = check; m.verificationScope = receiptScope;
    if (tool == "run") m.toolArgs = check.length ? `{"program":"python","args":["-m","unittest"]}`
        : `{"program":"git","args":["status","--short"]}`;
    s.messages ~= m; s.activeLeafId = id;
}

int main()
{
    {
        ChatSession p;
        p.taskSteps = [TaskStep("Inspect inputs", "in_progress", "inspect", "research", "Inputs understood"),
            TaskStep("Write implementation", "pending", "edit", "edit", "Requested change exists"),
            TaskStep("Run tests", "pending", "test", "verify", "Tests pass")];
        append(p, "read-input", "read");
        const args = `{"plan_mode":"patch","plan":[{"id":"inspect","status":"completed"},{"id":"edit","status":"in_progress","blocker":"Investigating compatibility"}]}`;
        auto root = parseJSON(args);
        {
            const firstError = planUpdateError(p, args, p.taskSteps);
            assert(!firstError.length, firstError);
        }
        auto updated = normalizedPlan(p, root["plan"], p.taskSteps, true, true);
        assert(updated.length == 3 && updated[0].status == "completed" && updated[1].status == "in_progress");
        assert(updated[2] == p.taskSteps[2] && updated[1].done == p.taskSteps[1].done);
        assert(updated[1].blocker == "Investigating compatibility" && updated[0].evidence == ["read-input"]);
        assert(p.taskSteps[0].status == "in_progress", "Normalization mutated the live plan before validation");
        assert(planUpdateText(p, args).indexOf("[id: test]") >= 0);
        assert(planUpdateError(p, `{"plan_mode":"patch","plan":[{"id":"typo","status":"completed"}]}`, p.taskSteps).indexOf("unknown stable step ID") >= 0);
        assert(!planUpdateError(p, `{"plan_mode":"patch","plan":[{"id":"edit","status":"in_progress"}]}`, p.taskSteps).length,
            "An ordinary progress patch was rejected");
        // A behavioral outcome completed without a compatible receipt claims
        // nothing: the step carries no evidence.
        const claimedTest = normalizedPlan(p,
            parseJSON(`{"plan":[{"id":"test","status":"completed"}]}`)["plan"],
            p.taskSteps, true, true);
        assert(claimedTest[2].status == "completed" && !claimedTest[2].evidence.length,
            "A behavioral outcome completed without a compatible receipt");
        foreach (bad; [
            `{"plan_mode":"patch","plan":[{"id":"edit"},{"id":"edit"}]}`,
            `{"plan_mode":"patch","replace_entire_plan":true,"plan":[{"id":"edit"}]}`,
            `{"plan_mode":"patch","plan":[{"id":"edit","status":"done"}]}`,
            `{"plan_mode":"patch","plan":[{"id":"edit","evidence":[5]}]}`,
            `{"plan":[{"step":"Silently discarded","status":"wrong"}]}`,
            `{"plan_mode":"patch"}`])
            assert(planUpdateError(p, bad, p.taskSteps).length, bad);
        p.taskSteps = updated;
        const reopened = normalizedPlan(p,
            parseJSON(`{"plan":[{"id":"inspect","status":"pending"}]}`)["plan"],
            p.taskSteps, true, true);
        assert(reopened[0].status == "pending" && !reopened[0].evidence.length,
            "Reopening a completed outcome kept its completion receipt");
        assert(!planUpdateError(p, `{"plan_mode":"patch","plan":[{"id":"edit","blocker":""}]}`, p.taskSteps).length);
        auto roundtrip = taskStepsFromJson(taskStepsToJson(updated));
        assert(roundtrip == updated, "Patched plan failed persistence roundtrip");
        writeln("PASS atomic incremental progress, retained outcomes/acceptance, stable ID feedback, invalid patches and persistence");
    }
    assert(inferredPlanKind("Run manifest, API-surface, consumer, and Unicode conformance checks") == "verify");
    assert(inferredPlanKind("Execute the regression suite") == "verify");
    assert(inferredPlanKind("Test whether the vendored tree is pristine or actively forked") == "research");
    assert(inferredPlanKind("Move modules and adapt generator/tests") == "edit");
    ChatSession s;
    ChatMessage user; user.id = "request"; user.role = "user"; user.content = "Implement and verify the package.";
    s.messages = [user]; s.activeLeafId = user.id;
    acceptTaskRequest(s, user.content, user.id);
    s.verificationScope = "checkout|generation|5";
    append(s, "edit", "write");
    const initial = `{"plan":[{"id":"verify","step":"Run the package conformance checks","status":"in_progress"}]}`;
    s.taskSteps = normalizedPlan(s, parseJSON(initial)["plan"], null);
    assert(s.taskSteps[0].kind == "verify");
    auto done = parseJSON(initial); done["plan"][0]["status"] = "completed";
    assert(planUpdateError(s, done.toString(), s.taskSteps).indexOf("a check the app accepted") >= 0,
        "A write receipt ticked a checking outcome");
    append(s, "check", "run", false, "unittest", s.verificationScope);
    done["plan"][0]["evidence"] = JSONValue(["edit", "check"]);
    {
        const contextError = planUpdateError(s, done.toString(), s.taskSteps);
        assert(!contextError.length,
            "A valid check was rejected because its context included an edit receipt: " ~ contextError);
    }
    auto mixedEdit = parseJSON(`{"plan":[{"id":"change","step":"Write the package","kind":"edit","status":"completed","evidence":["edit","check"]}]}`);
    assert(!planUpdateError(s, mixedEdit.toString(), null).length,
        "An edit with supporting check evidence was rejected");
    done["plan"][0]["evidence"] = JSONValue(["edit"]);
    const currentMismatch = planUpdateError(s, done.toString(), s.taskSteps);
    assert(currentMismatch.indexOf("Compatible recorded toolCallId receipts: check") >= 0,
        "A current mismatch did not identify a usable recorded receipt: " ~ currentMismatch);
    done["plan"][0]["evidence"] = JSONValue(["made-up"]);
    auto error = planUpdateError(s, done.toString(), s.taskSteps);
    assert(error.indexOf("verify") >= 0 && error.indexOf("unknown tool-call ID") >= 0);
    append(s, "failed", "run", true, "unittest", s.verificationScope);
    done["plan"][0]["evidence"] = JSONValue(["failed", "check"]);
    assert(planUpdateError(s, done.toString(), s.taskSteps).indexOf("the tool failed") >= 0);
    done["plan"][0]["evidence"] = JSONValue(["edit"]);
    const mismatchError = planUpdateError(s, done.toString(), s.taskSteps);
    assert(mismatchError.indexOf("no longer current") >= 0,
        "A failed check left its earlier receipt usable: " ~ mismatchError);
    s.verificationScope = "checkout|generation|6";
    done["plan"][0]["evidence"] = JSONValue(["check"]);
    assert(planUpdateError(s, done.toString(), s.taskSteps).indexOf("no longer current") >= 0,
        "A historical check certified current completion");
    append(s, "fresh", "run", false, "unittest", s.verificationScope);
    done["plan"][0]["evidence"] = JSONValue(["edit", "check", "fresh"]);
    assert(!planUpdateError(s, done.toString(), s.taskSteps).length);
    const retainedLeaf = s.activeLeafId;
    append(s, "other-branch", "run", false, "unittest", s.verificationScope);
    s.activeLeafId = retainedLeaf;
    done["plan"][0]["evidence"] = JSONValue(["other-branch"]);
    assert(planUpdateError(s, done.toString(), s.taskSteps).indexOf("outside the active task") >= 0);
    writeln("PASS verification classification, mixed receipts, failed/unknown/branch rejection, current source and repair guidance");

    // A check the app accepted at settlement stays plan evidence when the
    // inputs change afterwards without this task touching them (another
    // conversation, a restart). This is the queued-follow-up thread failure:
    // an accepted verify receipt became historical before update_plan ran, so
    // the verify outcome could never be completed. A later edit by this task
    // or a later failed check still withdraws the acceptance.
    {
        ChatSession plan;
        ChatMessage request;
        request.id = "settled-request"; request.role = "user";
        request.content = "Run the fixtures and close the verify outcome.";
        plan.messages = [request]; plan.activeLeafId = request.id;
        plan.contract.id = "settled-task"; plan.contract.startMessageId = request.id;
        plan.verificationScope = "checkout|generation|1";
        append(plan, "settled-check", "run", false, "unittest", "checkout|generation|1");
        plan.verificationScope = "checkout|generation|2";
        plan.taskSteps = [TaskStep("Run the named fixtures", "pending", "verify", "verify", "Tests pass")];
        const close = `{"plan_mode":"patch","plan":[{"id":"verify","status":"completed","evidence":["settled-check"]}]}`;
        const accepted = planUpdateError(plan, close, plan.taskSteps);
        assert(!accepted.length,
            "A check accepted at settlement was rejected after an external input change: " ~ accepted);
        ChatMessage syncNoop;
        syncNoop.id = "settled-sync-noop"; syncNoop.parentId = plan.activeLeafId;
        syncNoop.role = "tool"; syncNoop.toolName = "sync";
        syncNoop.content = "Aurora source is up to date with the maintainer.";
        syncNoop.workspaceChanged = true;
        plan.messages ~= syncNoop; plan.activeLeafId = syncNoop.id;
        assert(!planUpdateError(plan, close, plan.taskSteps).length,
            "A no-op sync withdrew the settled acceptance");
        append(plan, "settled-edit", "write");
        const edited = planUpdateError(plan, close, plan.taskSteps);
        assert(edited.indexOf("no longer current") >= 0,
            "A later edit by this task did not withdraw the settled acceptance: " ~ edited);
    }
    {
        ChatSession plan;
        ChatMessage request;
        request.id = "synced-request"; request.role = "user";
        request.content = "Run the fixtures, sync, and close the verify outcome.";
        plan.messages = [request]; plan.activeLeafId = request.id;
        plan.contract.id = "synced-task"; plan.contract.startMessageId = request.id;
        plan.verificationScope = "checkout|generation|1";
        append(plan, "synced-check", "run", false, "unittest", "checkout|generation|1");
        plan.verificationScope = "checkout|generation|2";
        ChatMessage syncChanged;
        syncChanged.id = "synced-update"; syncChanged.parentId = plan.activeLeafId;
        syncChanged.role = "tool"; syncChanged.toolName = "sync";
        syncChanged.content = "Maintainer source changed (abc123). Call `sync` between edits before rebuilding.";
        syncChanged.workspaceChanged = true;
        plan.messages ~= syncChanged; plan.activeLeafId = syncChanged.id;
        plan.taskSteps = [TaskStep("Run the named fixtures", "pending", "verify", "verify", "Tests pass")];
        const syncedError = planUpdateError(plan,
            `{"plan_mode":"patch","plan":[{"id":"verify","status":"completed","evidence":["synced-check"]}]}`,
            plan.taskSteps);
        assert(syncedError.indexOf("no longer current") >= 0,
            "A sync that pulled source did not withdraw the settled acceptance: " ~ syncedError);
    }
    {
        ChatSession plan;
        ChatMessage request;
        request.id = "settled-verify-request"; request.role = "user";
        request.content = "Run the test suite and close the verify outcome.";
        plan.messages = [request]; plan.activeLeafId = request.id;
        plan.contract.id = "settled-verify-task"; plan.contract.startMessageId = request.id;
        ChatMessage check;
        check.id = "settled-verify"; check.parentId = request.id; check.role = "tool";
        check.toolName = "verify"; check.toolCallId = "call-settled-verify";
        check.verificationCheck = "verify:tests";
        check.verificationScope = "checkout|generation|1";
        check.toolArgs = `{"steps":[]}`;
        check.content = `{"passed":true,"receipt":{"acceptedForCurrentSource":true,"check":"verify:tests"}}`;
        plan.messages ~= check; plan.activeLeafId = check.id;
        plan.verificationScope = "checkout|generation|2";
        plan.taskSteps = [TaskStep("Run the test suite", "pending", "verify", "verify", "Tests pass")];
        const completed = planUpdateError(plan,
            `{"plan_mode":"patch","plan":[{"id":"verify","status":"completed"}]}`, plan.taskSteps);
        assert(!completed.length,
            "An accepted verify receipt did not complete its outcome by auto-selection: " ~ completed);
    }
    {
        ChatSession plan;
        ChatMessage request;
        request.id = "stale-verify-request"; request.role = "user";
        request.content = "Run the test suite and close the verify outcome.";
        plan.messages = [request]; plan.activeLeafId = request.id;
        plan.contract.id = "stale-verify-task"; plan.contract.startMessageId = request.id;
        plan.verificationScope = "checkout|generation|1";
        ChatMessage check;
        check.id = "stale-verify"; check.parentId = request.id; check.role = "tool";
        check.toolName = "verify"; check.toolCallId = "call-stale-verify";
        check.verificationCheck = "verify:tests";
        check.verificationScope = "checkout|generation|1";
        check.toolArgs = `{"steps":[]}`;
        check.content = `{"passed":true,"receipt":{"acceptedForCurrentSource":false,"check":"verify:tests"}}`;
        plan.messages ~= check; plan.activeLeafId = check.id;
        plan.verificationScope = "checkout|generation|2";
        plan.taskSteps = [TaskStep("Run the test suite", "pending", "verify", "verify", "Tests pass")];
        const staleError = planUpdateError(plan,
            `{"plan_mode":"patch","plan":[{"id":"verify","status":"completed"}]}`, plan.taskSteps);
        assert(staleError.indexOf("no longer current") >= 0 && staleError.indexOf("call-stale-verify") >= 0,
            "A rejected verify receipt was not named in the stale-check diagnostic: " ~ staleError);
    }
    writeln("PASS settled acceptance survives external input changes, while later edits and rejected checks still block completion");

    // Existing plans written by the previous classifier must recover too.
    s.taskSteps[0].kind = "edit";
    done["plan"][0]["evidence"] = JSONValue(["fresh"]);
    const fixed = normalizedPlan(s, done["plan"], s.taskSteps);
    assert(fixed[0].kind == "verify" && !planUpdateError(s, done.toString(), s.taskSteps).length,
        "Legacy pending check remained misclassified or required a ceremonial explanation");
    auto completed = s.taskSteps.dup; completed[0].status = "completed";
    assert(normalizedPlan(s, done["plan"], completed)[0].kind == "edit",
        "A recorded historical completion was rewritten");
    auto explicitKind = parseJSON(initial); explicitKind["plan"][0]["kind"] = "research";
    assert(normalizedPlan(s, explicitKind["plan"], null)[0].kind == "research");

    auto work = parseJSON(`{"work_items":[{"id":"check-work","parent_id":"verify","step":"Run the package conformance checks","status":"completed","evidence":["edit","fresh"]}]}`);
    const parents = normalizedPlan(s, parseJSON(initial)["plan"], null);
    assert(!workItemsError(s, work, parents).length);
    s.contract.workItems = normalizedWorkItems(s, work, parents);
    assert(s.contract.workItems[0].step.kind == "verify");
    s.contract.workItems[0].step.status = "in_progress"; s.contract.workItems[0].step.kind = "edit";
    auto patch = parseJSON(`{"work_items":[{"id":"check-work","status":"completed","evidence":["fresh"]}]}`);
    assert(!workItemsError(s, patch, parents).length &&
        normalizedWorkItems(s, patch, parents)[0].step.kind == "verify");
    append(s, "observed", "run");
    s.contract.workItems = null;
    auto research = parseJSON(`{"plan":[{"id":"inspect","step":"Test whether the tree is pristine","status":"completed","evidence":["observed"]}]}`);
    assert(normalizedPlan(s, research["plan"], null)[0].kind == "research");
    assert(!planUpdateError(s, research.toString(), null).length,
        "A successful observational command was rejected as research");
    writeln("PASS existing pending plans, explicit categories, historical completions, incremental work records and observational commands");
    OpenCodeEvent assertion;
    assertion.toolName="run"; assertion.toolCallId="bad-generated-test";
    assertion.toolFailed=true; assertion.verificationCheck="unittest";
    assertion.text="FAIL: test_generated_expectation\nAssertionError: '17.00' != '7.00'";
    ChatSession mismatchSession; ToolResultPolicy mismatchPolicy;
    const mismatch=settleToolResult(mismatchSession,assertion,`{"program":"python","args":["-m","unittest"]}`,mismatchPolicy);
    assert(mismatch.message.failed && !mismatch.acceptedVerification);
    assert(mismatch.message.content.indexOf(assertion.text)==0);
    assert(mismatch.message.content.indexOf("not program output")>=0 && mismatch.message.content.indexOf("compute the expected result independently")>=0);
    assertion.toolFailed=false;
    assert(settleToolResult(mismatchSession,assertion,"{}",mismatchPolicy).message.content.indexOf("check-recovery guidance")<0);
    assertion.toolFailed=true; assertion.text="Permission denied";
    assert(settleToolResult(mismatchSession,assertion,"{}",mismatchPolicy).message.content.indexOf("check-recovery guidance")<0);
    writeln("PASS failed assertions retain their failure receipt and observed output; recovery distinguishes generated expectations from original rules");
    return 0;
}
