module desktop_route_contracts;

// Isolated policy/dispatch tests. Never capture the real screen, activate a
// window, post input, start a provider, or touch the user's persisted settings.
import auroraopencode.core;
import auroraopencode.desktoproute;
import auroraopencode.computeruse;
import auroraopencode.requestpolicy;
import auroraopencode.systemprompt : renderSystemPrompt, SystemPromptContext;
import auroraopencode.nativetooldefs : nativeOperationReadOnly;
import auroraopencode.taskpolicy : diagnosticToolAllowed;
import std.algorithm : canFind;
import std.conv : to;
import std.json : JSONValue, parseJSON;
import std.process : environment;
import std.string : startsWith;
import std.file : tempDir, mkdirRecurse;
import std.path : buildPath;
import std.uuid : randomUUID;
import std.stdio : writeln;

private size_t cases;
void check(bool condition, string label)
{ ++cases; assert(condition, label); }

void add(ref ChatSession s, string role, string content, string tool = "", bool failed = false, string args = "{}")
{
    ChatMessage m;
    m.id = "m-" ~ to!string(s.messages.length); m.parentId = s.activeLeafId;
    m.role = role; m.content = content; m.toolName = tool; m.failed = failed; m.toolArgs = args;
    s.messages ~= m; s.activeLeafId = m.id;
}

ChatSession task(string request)
{
    ChatSession s; s.id = "desktop-route-fixture";
    add(s, "user", request); s.contract.startMessageId = s.activeLeafId;
    return s;
}

bool offered(ref ChatSession s, string name)
{
    RequestPolicy p; p.toolsEnabled = true;
    p.availableTools = [OpenCodeToolDef("screen", "screen", "{}"), OpenCodeToolDef("computer", "input", "{}"),
        OpenCodeToolDef("read", "read", "{}"), OpenCodeToolDef("verify", "verify", "{}")];
    foreach (tool; prepareAgentRequest(s, p).tools) if (tool.name == name) return true;
    return false;
}

int main()
{
    auto previousEnv = environment.get("AURORA_COMPUTER_USE", null);
    environment.remove("AURORA_COMPUTER_USE");
    setComputerUseSetting(false); setScreenCaptureSetting(false);
    scope (exit)
    {
        setComputerUseSetting(false); setScreenCaptureSetting(false);
        if (previousEnv is null) environment.remove("AURORA_COMPUTER_USE");
        else environment["AURORA_COMPUTER_USE"] = previousEnv;
    }

    foreach (request; ["What is 2 + 2?", "Research D language documentation.", "Review browser.py for bugs.",
            "Fix the button that doesn't click in the application.", "Implement a screenshot exporter in app.d.",
            "Explain why screen capture is unavailable.", "How can we click the Save button in the browser?",
            "Repeat this text: click Save in the browser.", "Write a function that types text.",
            "Do not click the application window. Read its source.", "List the files in my Desktop folder."])
    {
        auto s = task(request); const r = desktopRoute(s);
        check(!r.observe && !r.input, "ordinary work cannot obtain desktop access: " ~ request);
        check(!offered(s, "computer") && !offered(s, "screen") && offered(s, "verify"), "tools remain programmatic: " ~ request);
    }
    foreach (request; ["Take a screenshot of the Calculator window.", "What do you see on my visible desktop?",
            "Capture the browser window.", "Visually inspect the application window."])
    {
        auto s = task(request); const r = desktopRoute(s);
        check(r.observe && !r.input, "observation does not grant input: " ~ request);
        check(offered(s, "screen") && !offered(s, "computer"), "observation exposes only capture: " ~ request);
    }
    auto gui = task("Click Save in the editor window.");
    auto r = desktopRoute(gui);
    check(r.observe && r.input, "explicit gestures allow desktop input");
    check(offered(gui, "computer"), "a requested interaction is offered");
    auto feature = task("Use computer use to open boqsc.eu website and hover over the more.");
    const featureRoute = desktopRoute(feature);
    check(featureRoute.observe && featureRoute.input,
        "the feature name plus a hover is an explicit desktop request");
    check(offered(feature, "computer"), "the reported computer-use request exposes the computer tool");
    auto hover = task("Hover over the More menu.");
    check(desktopRoute(hover).input, "hover is a pointer gesture");
    auto noHover = task("Do not hover over the More menu; read its markup instead.");
    check(!desktopRoute(noHover).input, "a negated hover grants no input");
    check(desktopCallError(r, parseJSON(`{"action":"click","window":"Editor","x":10,"y":20}`)) == "", "named native click allowed");
    check(desktopCallError(r, parseJSON(`{"action":"click","x":10,"y":20}`)) == "",
        "a coordinate click resolves its own target");
    check(desktopCallError(r, parseJSON(`{"action":"type"}`)).startsWith(desktopPolicyRefusalPrefix),
        "keyboard input still needs a target");
    check(desktopCallError(r, parseJSON(`{"action":"type"}`), "", false, true) == "",
        "keyboard input inherits a committed click target");
    check(desktopCallError(r, parseJSON(`{"action":"type","window":"Editor","input_mode":"native"}`)) == "", "native is the default mode");
    check(desktopCallError(r, parseJSON(`{"action":"type","input_mode":"virtual"}`)).length > 0, "virtual input requires ghost mouse mode");
    check(desktopCallError(r, parseJSON(`{"action":"type","app":"editor"}`)) == "",
        "an app name is a named input target");
    check(desktopCallError(r, parseJSON(`{"action":"screen","full_screen":true}`)) == "",
        "granted observation may capture the whole desktop");
    check(desktopCallError(r, parseJSON(`{"action":"screen","list_windows":true}`)) == "",
        "window discovery needs no guessed filter");
    DesktopRoute none;
    check(desktopCallError(none, parseJSON(`{"action":"screen","list_windows":true}`))
        .startsWith(desktopPolicyRefusalPrefix), "discovery still needs granted observation");
    check(desktopCallError(none, parseJSON(`{"action":"screen","full_screen":true}`))
        .startsWith(desktopPolicyRefusalPrefix), "whole-desktop pixels still need granted observation");
    check(desktopCallError(r, parseJSON(`{"action":"screen","list_windows":true,"app":"editor"}`)) == "", "filtered target discovery allowed");
    check(desktopCallError(r, parseJSON(`{"action":"screen","list_windows":true,"window":"boqsc"}`)) == "", "title-filtered target discovery allowed");
    check(desktopCallError(r, parseJSON(`{"window":"Editor","steps":[{"action":"type","input_mode":"native"}]}`)) == "", "nested native mode follows the setting");
    check(desktopCallError(r, parseJSON(`{"window":"Editor","steps":[{"action":"type","input_mode":"virtual"}]}`)).length > 0, "nested virtual mode needs ghost mouse mode");
    check(desktopCallError(r, parseJSON(`{"window":"Editor","steps":[{"action":"wait"},{"action":"type","input_mode":"virtual"}]}`)).length > 0, "later batch steps cannot evade validation after an allowed step");
    check(desktopCallError(r, parseJSON(`{"window":"Editor","steps":[{"action":"type","text":"Hello"}]}`)) == "", "batch inherits named target");
    check(desktopCallError(r, parseJSON(`{"action":"steps","steps":[{"action":"focus","title":"Editor"},{"action":"key","name":"ctrl+a"}]}`)) == "",
        "a batch target named by an earlier step is inherited");
    check(desktopCallError(r, parseJSON(`{"action":"steps","steps":[{"action":"focus","app":"editor"},{"action":"key","name":"ctrl+a"}]}`)) == "",
        "a batch inherits a target named by app");
    check(desktopCallError(r, parseJSON(`{"action":"steps","steps":[{"action":"key","name":"ctrl+a"}]}`)).startsWith(desktopPolicyRefusalPrefix),
        "a batch still needs a target before its first input");
    check(desktopNativeInputAllowed(r, false), "native input is allowed for an authorized route");
    check(!desktopNativeInputAllowed(r, true), "the OS boundary rejects native input in background mode");
    check(desktopPolicyRefused("computer", "Loop stopped: step 2: Desktop route: native override denied"), "nested policy refusal is not a transient execution failure");
    check(!desktopPolicyRefused("run", "AssertionError: expected Desktop route: error"), "policy text in a failed test never hides failed verification");
    auto native = task("Click Save in the editor window using native input.");
    const nr = desktopRoute(native);
    check(nr.input && desktopNativeInputAllowed(nr, false) && !desktopNativeInputAllowed(nr, true), "native mode is primary and background mode is separate");
    check(desktopCallError(nr, parseJSON(`{"action":"click","input_mode":"native","window":"Editor","x":10,"y":20}`)) == "",
        "an explicit native click is allowed");
    check(desktopCallError(nr, parseJSON(`{"action":"click","input_mode":"virtual","window":"Editor","x":10,"y":20}`)).length > 0,
        "an explicit virtual click needs ghost mouse mode");
    check(desktopCallError(nr, parseJSON(`{"action":"mouse_move","input_mode":"native","window":"Editor","x":10,"y":20}`), "", true).length > 0,
        "ghost mouse mode refuses native input");
    check(desktopCallError(nr, parseJSON(`{"action":"mouse_move","input_mode":"virtual","window":"Editor","x":10,"y":20}`), "", true) == "",
        "ghost mouse mode allows virtual input");

    auto whole = task("Take a screenshot of the whole desktop.");
    const wholeRoute = desktopRoute(whole);
    check(wholeRoute.fullDesktop, "explicit whole-desktop observation supported");
    check(desktopCallError(wholeRoute, parseJSON(`{"action":"screen","list_windows":true}`)) == "",
        "a whole-desktop request permits an unfiltered inventory");

    foreach (failure; ["HTTP 503", "Timed out", "AssertionError: wrong color", "SyntaxError", "compiler failed", "unknown argument",
            "AssertionError: expected no automation API", "SyntaxError near requires native input", "HTTP 503: GUI-only workflow unavailable"])
    {
        auto s = task("Fix the application window rendering."); add(s, "tool", failure, "run", true);
        check(!desktopRoute(s).observe && !desktopRoute(s).input, "repair ordinary errors programmatically: " ~ failure);
    }
    auto fallback = task("Fix the application window rendering.");
    add(fallback, "tool", "Error: headless mode is not supported; no automation API.", "run", true);
    check(desktopRoute(fallback).observe && desktopRoute(fallback).input, "actual capability gap enables fallback");
    check(desktopRoute(fallback).reason.canFind(fallback.activeLeafId), "route identifies its evidence receipt");
    add(fallback, "tool", "Saved source", "edit");
    check(!desktopRoute(fallback).input, "source edit invalidates previous capability evidence");
    add(fallback, "tool", "Error: no automation API", "run", true);
    add(fallback, "tool", "Updated configuration", "data", false, `{"action":"set","path":"config.json"}`);
    check(!desktopRoute(fallback).input, "native data edits also invalidate fallback evidence");

    add(fallback, "user", "What API does the application use?");
    check(!desktopRoute(fallback).observe && !desktopRoute(fallback).input, "side question cannot inherit fallback access");
    add(fallback, "user", "Fix the application window rendering.");
    add(fallback, "tool", "Error: requires native input", "run", true);
    add(fallback, "tool", "Headless verification passed", "verify");
    check(!desktopRoute(fallback).input, "successful programmatic UI verification resolves gap");
    add(fallback, "user", "Why did that click fail?");
    check(!desktopRoute(fallback).input, "diagnostic follow-up does not resume input");
    add(fallback, "user", "Research the framework API instead.");
    check(!desktopRoute(fallback).input && !desktopRoute(fallback).observe, "research follow-up loses desktop privileges");
    auto separate = task("Research D language documentation.");
    check(!desktopRoute(separate).input, "capability evidence cannot leak across chats");
    auto restricted = task("Fix the application window. Programmatic only; no screenshots.");
    add(restricted, "tool", "Error: no automation API", "run", true);
    check(!desktopRoute(restricted).observe, "explicit restriction survives capability failure");
    add(restricted, "user", "What is the status?");
    check(!desktopRoute(restricted).input, "restriction persists across side replies");
    auto captureOnly = task("Take a screenshot of the editor window. No desktop control.");
    check(desktopRoute(captureOnly).observe && !desktopRoute(captureOnly).input, "input restriction preserves requested capture");

    // A follow-up continues the authorization its own task instruction gave,
    // so the tool a task is reworking stays available to verify it.
    auto desktopTask = task("Use the computer tool to look at the Edge window showing boqsc.eu.");
    check(desktopRoute(desktopTask).observe && desktopRoute(desktopTask).input, "the task instruction authorizes desktop work");
    add(desktopTask, "user", "Rework so a minimized window can be captured.");
    const followUp = desktopRoute(desktopTask);
    check(followUp.observe && followUp.input, "a follow-up keeps the task's desktop authorization");
    check(followUp.reason.canFind("continues that task"), "the inherited route names its source");
    check(offered(desktopTask, "computer") && offered(desktopTask, "screen"), "the follow-up exposes the tool its task is about");
    // A delivered task restarts the scope at its follow-up, so the follow-up's
    // own words decide the route. "list ... by navigating" states the method
    // instead of an imperative; the request still needs the desktop tool, and
    // without it the agent had no route to the page it was told to read.
    auto navigationFollowUp = task("quickly use computer use and navigate to profile of youtube");
    add(navigationFollowUp, "assistant", "Opened the channel profile.");
    add(navigationFollowUp, "user", "try to list all the videos by navigating");
    navigationFollowUp.contract.startMessageId = navigationFollowUp.activeLeafId;
    const navigationRoute = desktopRoute(navigationFollowUp);
    check(navigationRoute.observe && navigationRoute.input,
        "a navigation follow-up in a new task scope keeps desktop access");
    check(offered(navigationFollowUp, "computer") && offered(navigationFollowUp, "screen"),
        "the navigation follow-up exposes the tools it needs");
    // Navigation grants the desktop only for a browsable surface: source trees,
    // files and API research stay programmatic.
    foreach (request; ["Navigate the repository to find the parser.",
            "Browse the files in the workspace.", "Research the YouTube API instead."])
    {
        auto programmatic = task(request);
        check(!desktopRoute(programmatic).observe,
            "navigation without a browsable surface stays programmatic: " ~ request);
    }
    // A cause-seeking question stays a direct question: it never resumes
    // desktop input, and the inherited route is discarded below.
    add(desktopTask, "user", "Why did the minimized capture fail?");
    check(!desktopRoute(desktopTask).observe && !desktopRoute(desktopTask).input, "a diagnostic question still gets no desktop access");
    auto wholePath = task("Use the computer tool to click More in the BOQSC tab.");
    add(wholePath, "user", "Why no flow through the entire path to test?");
    const wholePathRoute = desktopRoute(wholePath);
    check(wholePathRoute.observe && wholePathRoute.input,
        "a diagnostic follow-up that asks to test the whole path keeps desktop input");
    check(offered(wholePath, "computer"), "the end-to-end test exposes the computer tool");
    add(desktopTask, "user", "What is the capital of France?");
    check(!desktopRoute(desktopTask).observe && !desktopRoute(desktopTask).input, "a direct side question still loses desktop access");
    add(desktopTask, "user", "Rework the capture again.");
    check(desktopRoute(desktopTask).observe && desktopRoute(desktopTask).input, "work resumes the task's authorization");
    auto withdrawal = task("Use the computer tool to look at the editor window.");
    add(withdrawal, "user", "Rework the capture.");
    add(withdrawal, "user", "Programmatic only; no screenshots.");
    check(!desktopRoute(withdrawal).observe && !desktopRoute(withdrawal).input, "a restriction overrides the task instruction");

    // A task opened to diagnose the desktop work the previous instruction asked
    // for keeps observation (never input), so the reported failure can be seen
    // while the tool is repaired.
    auto diagnosing = task("Use the computer tool to look at the Edge window.");
    add(diagnosing, "user", "Why did the minimized capture fail?");
    diagnosing.contract.startMessageId = diagnosing.messages[$ - 1].id;
    add(diagnosing, "user", "Rework so a minimized window can be captured.");
    const repaired = desktopRoute(diagnosing);
    check(repaired.observe && !repaired.input, "a desktop diagnosis keeps observation, not input");
    check(repaired.reason.canFind("diagnoses desktop work"), "the diagnosis route names its source");
    check(offered(diagnosing, "screen") && !offered(diagnosing, "computer"), "the repair can see the window but cannot act on it");
    auto unrelated = task("Take a screenshot of the editor window.");
    add(unrelated, "user", "Now write a summary of the changes.");
    unrelated.contract.startMessageId = unrelated.messages[$ - 1].id;
    check(!desktopRoute(unrelated).observe && !desktopRoute(unrelated).input, "an unrelated task does not inherit a previous grant");

    check(screenCaptureTools().length == 0 && experimentalComputerUseTools().length == 0, "old off settings stay off");
    setScreenCaptureSetting(true);
    check(screenCaptureTools().length == 1 && experimentalComputerUseTools().length == 0, "capture opt-in never grants input");
    check(screenCaptureTools()[0].description.canFind("filter list_windows"),
        "capture guidance explains how to scope window discovery");
    // The explicit capture opt-in is the read-only screen tool's authority,
    // independent of request wording. Otherwise an ordinary task received no
    // screen tool, the model reported having none, and it wrote PowerShell
    // screenshot scripts instead.
    auto ordinaryCapture = task("Summarize the repository README.");
    const ordinaryCaptureRoute = desktopRoute(ordinaryCapture);
    check(ordinaryCaptureRoute.capture && !ordinaryCaptureRoute.input,
        "the capture setting grants observation without input");
    check(offered(ordinaryCapture, "screen") && !offered(ordinaryCapture, "computer"),
        "the enabled screen tool is offered for ordinary work");
    check(desktopCallError(ordinaryCaptureRoute,
        parseJSON(`{"action":"screen","full_screen":true}`)) == "",
        "the enabled capture setting permits a whole-desktop screen call");
    auto noScreenshots = task("Summarize the README. No screenshots.");
    check(!desktopRoute(noScreenshots).capture && !desktopRoute(noScreenshots).observe,
        "an explicit no-screenshot restriction still denies capture");
    check(!offered(noScreenshots, "screen"),
        "the restriction removes the screen tool");
    check(nativeOperationReadOnly("screen", "{}") && diagnosticToolAllowed("screen"), "capture stays read-only for diagnostics and snapshots");
    const capturePrompt = renderSystemPrompt(SystemPromptContext.init);
    check(capturePrompt.canFind("Mouse and keyboard input is disabled") && capturePrompt.canFind("read-only screen"), "capture availability is described independently");
    foreach (args; [`{"action":"click"}`, `{"steps":[{"action":"type"}]}`, `{"input_mode":"native"}`, `{"focus":true}`])
        check(screenCaptureExecute(args, "").output.startsWith(desktopPolicyRefusalPrefix), "capture rejects control arguments before any OS call: " ~ args);
    // Allowed arguments with no owner authorization must also stop before OS.
    check(screenCaptureExecute(`{"window":"Fixture"}`, "").output.startsWith(desktopPolicyRefusalPrefix), "unscoped capture cannot bypass host policy");
    auto oldContext = installComputerUseContext(ComputerUseContext.init);
    scope(exit) installComputerUseContext(oldContext);
    check(experimentalComputerUseExecute(`{"action":"click","window":"Fixture"}`, "").failed, "capture-only setting cannot execute input");
    setScreenCaptureSetting(false);
    check(screenCaptureExecute("{}", "").output.canFind("disabled in Settings"), "disabled capture is not reported as a Windows capture failure");

    const state = buildPath(tempDir(), "aurora-screen-policy-" ~ randomUUID().toString());
    mkdirRecurse(state); setOpencodeStateDirectoryForTesting(state);
    Settings settings; check(!settings.experimentalScreenCapture, "independent capture defaults off");
    settings.experimentalScreenCapture = true; settings.experimentalComputerUse = false;
    saveSettings(settings);
    const loaded = loadSettings();
    check(loaded.experimentalScreenCapture && !loaded.experimentalComputerUse, "settings round trip keeps capture independent");
    writeln("PASS ", cases, " desktop routing/capture contracts; no desktop or provider interaction");
    return 0;
}
