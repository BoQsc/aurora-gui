module numerical_grounding_contracts;
import auroraopencode.core;
import auroraopencode.taskflow : acceptTaskRequest;
import auroraopencode.executioncontrol;
import auroraopencode.numericalgrounding;
import auroraopencode.answercontract : answerContract;
import auroraopencode.turnpolicy;
import std.conv : to;
import std.json : JSONValue;
import std.stdio : writeln;
import std.string : indexOf;

void add(ref ChatSession s, string role, string content, string tool = "", string args = "")
{
    ChatMessage m; m.id = "m" ~ to!string(s.messages.length); m.parentId = s.activeLeafId;
    m.role = role; m.content = content; m.toolName = tool; m.toolArgs = args;
    s.messages ~= m; s.activeLeafId = m.id;
    if (role == "user") acceptTaskRequest(s, content, m.id);
}
bool continues(ref ChatSession s, bool tools = true)
{
    const state = executionState(s);
    return executionShouldContinue(s, tools, state);
}
int main()
{
    const question = "Read invoice.py without changing files. Independently calculate the current result for 49 with a coupon and the required result under the original rule.";
    assert(numericalCodeRequest(question));
    ChatSession s; add(s, "user", question);
    add(s, "tool", "Existing code has a different delivery threshold", "read", `{"filePath":"invoice.py"}`);
    add(s, "assistant", "Current result 48.60");
    assert(continues(s), "An unexecuted numerical claim about current code was allowed to finish");
    s.goal = "An earlier project"; s.goalStatus = "paused";
    TurnPolicy policy; policy.toolsEnabled = true;
    const decision = decideTurn(s, policy);
    assert(decision.action == TurnAction.request && !decision.advanceGoal && s.goalStatus == "paused");
    add(s, "tool", "48.60", "calculate", `{"expression":"(49+5)*.9"}`);
    assert(numericalProbeMissing(s), "Calculating an intended formula was mistaken for running the existing code");
    add(s, "tool", "source file text", "run", `{"program":"python","args":["-c","print(open('invoice.py').read())"]}`);
    assert(numericalProbeMissing(s), "A Python file viewer supplied no observed function result");
    add(s, "tool", "44.1", "run", `{"program":"python","args":["-B","-c","from invoice import total; print(total(49,True))"]}`);
    assert(!numericalProbeMissing(s) && !continues(s));
    assert(s.verificationStatus == "not_required", "Numerical grounding created a verification/artifact ceremony");
    ChatSession extension; add(extension, "user", "Read invoice.PY without changing files. Independently calculate its current result.");
    assert(numericalProbeMissing(extension));
    add(extension, "tool", "44.1", "run", `{"program":"python","args":["-B","-c","from invoice import total; print(total(49,True))"]}`);
    assert(!numericalProbeMissing(extension), "An uppercase file extension left an impossible grounding obligation");
    foreach (probe; [`__import__("invoice").total(49, True)`, `__import__( 'invoice' ).total (49, True)`])
    {
        ChatSession dynamicImport; add(dynamicImport, "user", question);
        add(dynamicImport, "tool", "44.10", "run",
            `{"program":"python","args":["-B","-c",` ~
            JSONValue("print(" ~ probe ~ ")").toString() ~ `]}`);
        assert(!numericalProbeMissing(dynamicImport), "An executed dynamic-import call was rejected as an unexecuted probe");
        assert(numericalProbeContext(dynamicImport).indexOf("44.10") >= 0);
    }
    foreach (probe; [`print(__import__('invoice'))`, `print(__import__('other').total(49, True))`])
    {
        ChatSession notInvoked; add(notInvoked, "user", question);
        add(notInvoked, "tool", "module loaded", "run",
            `{"program":"python","args":["-B","-c",` ~ JSONValue(probe).toString() ~ `]}`);
        assert(numericalProbeMissing(notInvoked), "Loading a module or calling another source satisfied numerical grounding");
    }
    foreach(probe; [
        `import importlib; m=importlib.import_module('invoice'); print(m.total(49,True))`,
        `import importlib as loader; m=loader.import_module('invoice'); print(m.total(49,True))`,
        `from importlib import import_module as load; m=load('invoice'); print(m.total(49,True))`,
        `import importlib; print(importlib.import_module('invoice').total(49,True))`,
        `import importlib; importlib=importlib.import_module('invoice'); print(importlib.total(49,True))`,
        `import importlib; m=importlib.import_module('invoice'); print(m.total(49,True)); print(49*.9+(5 if 49<50 else 0))`])
    {
        ChatSession imported;add(imported,"user",question);
        add(imported,"tool","44.10 49.10","run",`{"program":"python","args":["-B","-c",`~JSONValue(probe).toString()~`]}`);
        assert(!numericalProbeMissing(imported),"A genuine importlib invocation was rejected: "~probe);
        assert(numericalProbeContext(imported).indexOf("44.10")>=0);
        assert(imported.verificationStatus=="not_required");
    }
    foreach(probe; [
        `import importlib; m=importlib.import_module('invoice'); print('44.10')`,
        `import importlib; importlib=importlib.import_module('invoice'); print('44.10')`,
        `import importlib; m=importlib.import_module('invoice'); False and m.total(49,True); print('44.10')`,
        `import importlib; m=importlib.import_module('invoice'); True or m.total(49,True); print('44.10')`,
        `import importlib; m=importlib.import_module('invoice'); values=(m.total(49,True) for _ in []); print('44.10')`,
        `import importlib; m=importlib.import_module('invoice'); assert True,m.total(49,True); print('44.10')`,
        `import importlib; print(importlib.import_module('invoice').total(49,True) if False else 44.10)`,
        `import importlib,sys; sys.modules['invoice']=other; m=importlib.import_module('invoice'); print(m.total(49,True))`,
        `import importlib; m=importlib.import_module('invoice'); globals().update({'m':other}); print(m.total(49,True))`,
        `import importlib; m=importlib.import_module('other'); print(m.total(49,True))`,
        `import importlib; m=importlib.import_module('invoice'); m=other; print(m.total(49,True))`,
        `import importlib; importlib=other; m=importlib.import_module('invoice'); print(m.total(49,True))`,
        `from importlib import import_module as load; load=other; m=load('invoice'); print(m.total(49,True))`,
        `print("import importlib; m=importlib.import_module('invoice'); print(m.total(49,True))")`,
        "# import importlib; m=importlib.import_module('invoice'); print(m.total(49,True))\nprint('44.10')",
        "import importlib\nif False:\n    m=importlib.import_module('invoice')\n    print(m.total(49,True))"])
    {
        ChatSession unproven;add(unproven,"user",question);
        add(unproven,"tool","44.10","run",`{"program":"python","args":["-B","-c",`~JSONValue(probe).toString()~`]}`);
        assert(numericalProbeMissing(unproven),"An unexecuted or overwritten module binding established grounding: "~probe);
    }
    ChatSession revised; add(revised, "user", question);
    add(revised, "tool", "44.10 48.60", "run",
        `{"program":"python","args":["-B","-c","from invoice import total; print(total(49, True)); print((49 + 5) * .9)"]}`);
    add(revised, "tool", "44.10 49.10", "run",
        `{"program":"python","args":["-B","-c","from invoice import total; print(total(49, True)); print(49 * .9 + 5)"]}`);
    const handoff = numericalProbeContext(revised);
    assert(handoff.indexOf("49 * .9 + 5") >= 0, "The answer handoff omitted the actual independent probe formula");
    assert(handoff.indexOf("49.10") >= 0 && handoff.indexOf("48.60") < 0,
        "A corrected probe left the earlier incorrect expected calculation pinned into the handoff");
    ChatSession recreated; add(recreated, "user", question);
    add(recreated, "tool", "def total(subtotal, coupon=False): return subtotal * .9", "read", `{"filePath":"invoice.py"}`);
    add(recreated, "tool", "44.10 49.10 54.00", "run",
        `{"program":"python","args":["-B","-c","def total(subtotal, coupon=False): return subtotal * .9; print(total(49, True))"]}`);
    add(recreated, "assistant", `{"current":"44.10","required":"49.10","at_60_with_coupon":"54.00"}`);
    assert(numericalProbeMissing(recreated), "Executing a copied function established behavior of an unexecuted source file");
    assert(executionState(recreated).guidance().indexOf("copied source definition") >= 0,
        "Probe recovery repeated a generic demand without explaining the copied-source grounding gap");
    add(recreated, "tool", "44.10", "run",
        `{"program":"python","args":["-B","-c","from invoice import total; print(total(49, True))"]}`);
    assert(!numericalProbeMissing(recreated) && !continues(recreated), "Actual referenced-code execution did not resolve the missing probe");
    foreach (plain; ["Calculate 19 * 4.75 plus 8 * 3.20.", "Explain Python lists.",
            "Review invoice.py for bugs; do not edit files.",
            "Independently calculate invoice.py results without running code.",
            "Independently compute invoice.py values; do not execute code."])
        assert(!numericalCodeRequest(plain), plain);
    ChatSession unavailable; add(unavailable, "user", question);
    assert(!continues(unavailable, false));
    add(unavailable, "tool", "Traceback: ModuleNotFoundError: invoice", "run",
        `{"program":"python","args":["-B","-c","import invoice; print(invoice.total(49,True))"]}`);
    unavailable.messages[$ - 1].failed = true;
    assert(!numericalProbeMissing(unavailable), "An unavailable implementation forced an endless analysis retry");
    assert(answerContract(question, "").indexOf(numericalGroundingInstruction) >= 0);
    assert(answerContract(question, "", false).indexOf(numericalGroundingInstruction) < 0,
        "An execution-disabled review was instructed to invoke unavailable tools");
    writeln("PASS explicit numerical code questions need a relevant read-only execution; simple answers and explicit no-execution scope stay lightweight");
    return 0;
}
