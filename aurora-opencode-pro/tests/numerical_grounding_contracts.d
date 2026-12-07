module numerical_grounding_contracts;

import auroraopencode.core;
import auroraopencode.numericalgrounding;
import auroraopencode.turnpolicy;
import std.conv : to;
import std.stdio : writeln;
import std.string : indexOf;

void add(ref ChatSession s, string role, string content, string tool = "", string args = "")
{
    ChatMessage m;
    m.id = "m" ~ to!string(s.messages.length);
    m.parentId = s.activeLeafId;
    m.role = role; m.content = content; m.toolName = tool; m.toolArgs = args;
    s.messages ~= m; s.activeLeafId = m.id;
}

int main()
{
    const question = "Read invoice.py without changing files. Independently calculate the current result for 49 with a coupon and the required result under the original rule.";
    assert(numericalCodeRequest(question));

    ChatSession s;
    add(s, "user", question);
    add(s, "tool", "Source", "read", `{"filePath":"invoice.py"}`);
    add(s, "assistant", "Current result 48.60");
    TurnPolicy policy;
    policy.toolsEnabled = true;
    assert(decideTurn(s, policy).action == TurnAction.settle,
        "natural flow must settle the model reply");
    assert(numericalProbeMissing(s), "an unexecuted numerical claim must remain visible");

    add(s, "tool", "48.60", "calculate", `{"expression":"(49+5)*.9"}`);
    assert(numericalProbeMissing(s), "calculating the intended formula is not running the existing code");

    add(s, "tool", "source text", "run",
        `{"program":"python","args":["-c","print(open('invoice.py').read())"]}`);
    assert(numericalProbeMissing(s), "reading the source is not executing its function");

    add(s, "tool", "44.1", "run",
        `{"program":"python","args":["-B","-c","from invoice import total; print(total(49,True))"]}`);
    assert(!numericalProbeMissing(s), "a real import/call must satisfy the probe");
    assert(numericalProbeContext(s).indexOf("44.1") >= 0);

    ChatSession dynamicImport;
    add(dynamicImport, "user", question);
    add(dynamicImport, "tool", "44.10", "run",
        `{"program":"python","args":["-B","-c","print(__import__('invoice').total(49, True))"]}`);
    assert(!numericalProbeMissing(dynamicImport), "a dynamic import call is real execution");

    add(dynamicImport, "user",
        "Read invoice.PY without changing files. Independently calculate its current result.");
    assert(numericalProbeMissing(dynamicImport), "uppercase extension still names the same module");

    writeln("PASS numerical grounding remains a pure detection helper; natural flow settles the reply");
    return 0;
}
