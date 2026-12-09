module desktop_route_inheritance_test;

// Desktop authorization must survive the task it belongs to: a follow-up keeps
// the tool its task is about, a diagnosis of previous desktop work keeps
// observation, and an unrelated task inherits nothing. Runs the production
// router and tool offering; never touches the desktop.
import auroraopencode.core;
import auroraopencode.computeruse : experimentalComputerUseTools,
    screenCaptureTools, setComputerUseSetting, setScreenCaptureSetting;
import auroraopencode.desktoproute;
import auroraopencode.requestpolicy;
import std.algorithm : canFind;
import std.conv : to;
import std.stdio : writeln;

void add(ref ChatSession s, string content)
{
    ChatMessage m;
    m.id = "m-" ~ to!string(s.messages.length); m.parentId = s.activeLeafId;
    m.role = "user"; m.content = content; m.toolArgs = "{}";
    s.messages ~= m; s.activeLeafId = m.id;
}

ChatSession task(string request)
{
    ChatSession s; s.id = "desktop-route-inheritance";
    add(s, request); s.contract.startMessageId = s.activeLeafId;
    return s;
}

string offered(ref ChatSession s)
{
    RequestPolicy p; p.toolsEnabled = true;
    p.availableTools = screenCaptureTools() ~ experimentalComputerUseTools();
    string names;
    foreach (tool; prepareAgentRequest(s, p).tools) names ~= tool.name ~ " ";
    return names;
}

void main()
{
    setComputerUseSetting(true);
    setScreenCaptureSetting(true);

    // A follow-up continues the route its own task instruction established.
    auto followUp = task("Use the computer tool to look at the Edge window showing boqsc.eu.");
    add(followUp, "rework so it's possible in aurora pro");
    const followUpRoute = desktopRoute(followUp);
    assert(followUpRoute.observe && followUpRoute.input,
        "a follow-up lost its task's authorization");
    assert(offered(followUp).canFind("screen") && offered(followUp).canFind("computer"),
        "follow-up tools: " ~ offered(followUp));

    // A task opened to diagnose that desktop work keeps observation, never input.
    auto diagnosis = task("Use the computer tool to look at the Edge window showing boqsc.eu.");
    add(diagnosis, "why you failed with computer tool");
    diagnosis.contract.startMessageId = diagnosis.activeLeafId;
    add(diagnosis, "if it's not exposed then it's a bug");
    const diagnosisRoute = desktopRoute(diagnosis);
    assert(diagnosisRoute.observe && !diagnosisRoute.input,
        "a desktop diagnosis did not keep observation: " ~
        to!string(diagnosisRoute.observe) ~ "/" ~ to!string(diagnosisRoute.input));
    assert(offered(diagnosis).canFind("screen") && !offered(diagnosis).canFind("computer"),
        "diagnosis tools: " ~ offered(diagnosis));

    // A new unrelated task does not inherit the previous desktop grant.
    auto unrelated = task("Take a screenshot of the editor window.");
    add(unrelated, "Now write a summary of the changes.");
    unrelated.contract.startMessageId = unrelated.activeLeafId;
    const unrelatedRoute = desktopRoute(unrelated);
    assert(!unrelatedRoute.observe && !unrelatedRoute.input,
        "an unrelated task inherited a desktop grant");
    // The capture opt-in is explicit and read-only, so the screen tool stays
    // available; input never inherits across an unrelated task.
    assert(offered(unrelated).canFind("screen") && !offered(unrelated).canFind("computer"),
        "unrelated tools: " ~ offered(unrelated));

    writeln("PASS: follow-up keeps the task route, a desktop diagnosis keeps observation only, an unrelated task inherits nothing");
}
