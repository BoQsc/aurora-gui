module failed_check_guidance_contracts;
import auroraopencode.core;
import auroraopencode.executioncontrol;
import auroraopencode.requestpolicy;
import std.string : indexOf, split;
import std.array : replicate;
import std.json : JSONValue;
import std.stdio : writeln;

int main()
{
    ChatSession s; s.verificationStatus = "passed";
    ChatMessage user; user.id = "human"; user.role = "user"; user.content = "Fix the routing project and verify it.";
    ChatMessage failed; failed.id = failed.toolCallId = "named-failure"; failed.parentId = user.id;
    failed.role = "tool"; failed.toolName = "run"; failed.failed = true;
    failed.verificationScope = "workspace|1"; failed.verificationCheck = "verify:tests";
    failed.toolArgs = `{"program":"python","args":["-B","-m","unittest","tests.test_routes.CliTests.test_atomic","-v"],"check":"tests","inputs":["routes.py","tests"]}`;
    failed.content = "A real named test failed.";
    s.messages = [user, failed]; s.activeLeafId = failed.id;
    const pending = executionState(s).remaining;
    assert(pending.indexOf("tests.test_routes.CliTests.test_atomic") >= 0,
        "Recovery supplied a call ID without the concrete pending checker invocation");
    assert(pending.indexOf("check_revisions") < 0, "Named-test recovery suggested an unsupported inline-check correction");
    RequestPolicy policy; policy.toolsEnabled=true;
    policy.availableTools=[OpenCodeToolDef("read","read","{}"),OpenCodeToolDef("run","run","{}")];
    bool live;
    foreach(message;prepareAgentRequest(s,policy).messages)
        if(message.content.indexOf("# Pending failed checks")>=0 && message.content.indexOf("tests.test_routes.CliTests.test_atomic")>=0)live=true;
    assert(live,"Pending exact check invocations were hidden until an attempted final reply");
    auto verbose = failed;
    verbose.content = "test_success ... ok\n".replicate(180) ~
        "ERROR: test_atomic\nTraceback (most recent call last):\n  File tests/test_routes.py, line 125, in tearDown\n" ~
        "PermissionError: [WinError 32] database remains open\nFAILED (errors=1)\n";
    auto diagnosticSession = s; diagnosticSession.messages = [user, verbose];
    auto diagnosticVisible = false;
    foreach(message;prepareAgentRequest(diagnosticSession,policy).messages)
        if(message.content.indexOf("# Pending failed checks")>=0 &&
            message.content.indexOf("PermissionError: [WinError 32]")>=0 &&
            message.content.indexOf("tests.test_routes.CliTests.test_atomic")>=0) diagnosticVisible = true;
    assert(diagnosticVisible,"Normal requests lost the decisive error behind verbose passing output");
    auto diagnosticRetry = verbose; diagnosticRetry.id = diagnosticRetry.toolCallId = "latest-failure";
    diagnosticRetry.parentId = verbose.id;
    JSONValue report, step;
    step["passed"] = false; step["output"] = "AssertionError: latest failure evidence";
    report["steps"] = [step];
    diagnosticRetry.content = report.toString() ~ "\nAssistant check-recovery guidance (not program output): Retry.";
    diagnosticSession.messages ~= diagnosticRetry; diagnosticSession.activeLeafId = diagnosticRetry.id;
    const diagnosticState = executionState(diagnosticSession);
    const diagnostics = pendingCheckPrompt(diagnosticState,8000);
    assert(diagnostics.indexOf("latest failure evidence")>=0 && diagnostics.indexOf("database remains open")<0,
        "Coalesced failures retained stale diagnostics instead of the latest actual output");
    assert(diagnostics.indexOf("named-failure")>=0 && diagnostics.indexOf("latest-failure")>=0,
        "Diagnostic reduction removed original failure IDs");
    auto largeInvocation = verbose;
    JSONValue largeArgs;
    largeArgs["program"] = "python";
    largeArgs["args"] = ["-c", "# large original script\n".replicate(300)];
    largeInvocation.toolArgs = largeArgs.toString();
    diagnosticSession.messages = [user,largeInvocation]; diagnosticSession.activeLeafId = largeInvocation.id;
    const largeState = executionState(diagnosticSession);
    const constrained = pendingCheckPrompt(largeState,1400);
    assert(constrained.indexOf("named-failure")>=0 && constrained.indexOf("PermissionError: [WinError 32]")>=0 &&
        constrained.indexOf("never execute a shortened script")>=0 && constrained.indexOf("# large original script")<0,
        "Constrained recovery hid actual failure evidence or presented a shortened command as executable");
    ChatMessage passing = failed; passing.id = "unrelated"; passing.parentId = failed.id;
    passing.toolCallId = passing.id; passing.failed = false; passing.content = "Passed";
    passing.toolArgs = `{"program":"python","args":["-B","-m","unittest","discover","-v"]}`;
    s.messages ~= passing; s.activeLeafId = passing.id;
    assert(executionState(s).remaining.indexOf("named-failure") >= 0,
        "An unrelated successful suite waived the named invocation");
    passing.id = "rerun"; passing.parentId = s.activeLeafId; passing.toolCallId = passing.id;
    passing.toolArgs = failed.toolArgs; s.messages ~= passing; s.activeLeafId = passing.id;
    assert(!executionState(s).remaining.length, "The actual successful named rerun remained unresolved");
    ChatMessage recipe = failed; recipe.toolName = "verify";
    recipe.toolArgs = `{"inputs":["routes.py"],"steps":[{"kind":"tests","command":{"program":"python","args":["already_passed.py"]}},{"kind":"tests","command":{"program":"python","args":["actually_failed.py"]}}]}`;
    recipe.content = `{"passed":false,"failedStep":{"kind":"tests","command":{"program":"python","args":["actually_failed.py"]}},"steps":[{"command":{"program":"python","args":["already_passed.py"]},"passed":true},{"command":{"program":"python","args":["actually_failed.py"]},"passed":false}]}` ~
        "\nAssistant check-recovery guidance (not program output): Diagnose the mismatch.";
    const pendingCommands = checkCommands(recipe);
    assert(pendingCommands.length == 1 && pendingCommands[0].indexOf("actually_failed.py") >= 0,
        "A failed recipe demanded repetition of its already successful steps or lost its native report behind guidance");
    ChatSession repeats; repeats.verificationStatus = "passed";
    auto retry = failed; retry.id = retry.toolCallId = "named-retry"; retry.parentId = failed.id;
    repeats.messages = [user, failed, retry]; repeats.activeLeafId = retry.id;
    const repeated = executionState(repeats).remaining;
    assert(repeated.split("Pending invocation(s)").length == 2,
        "Repeated attempts of one named check duplicated the entire recovery instruction");
    assert(repeated.indexOf("named-failure") >= 0 && repeated.indexOf("named-retry") >= 0 && repeats.messages.length == 3,
        "Coalescing recovery text removed recorded failures");
    passing.id = "both-passed"; passing.parentId = retry.id; passing.toolCallId = passing.id;
    passing.toolArgs = failed.toolArgs; repeats.messages ~= passing; repeats.activeLeafId = passing.id;
    assert(!executionState(repeats).remaining.length, "A successful actual rerun did not resolve repeated attempts");
    writeln("PASS named failures expose exact retry commands; unrelated successes cannot waive checks; actual reruns settle them");
    return 0;
}
