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
    check(r.observe && r.input && !r.nativeInput, "explicit gestures allow background input");
    check(offered(gui, "computer"), "a requested interaction is offered");
    check(desktopCallError(r, parseJSON(`{"action":"click","window":"Editor","x":10,"y":20}`)) == "", "named background click allowed");
    check(desktopCallError(r, parseJSON(`{"action":"click","x":10,"y":20}`)).startsWith(desktopPolicyRefusalPrefix), "ambient target denied");
    check(desktopCallError(r, parseJSON(`{"action":"type","window":"Editor","input_mode":"native"}`)).length > 0, "native override denied");
    check(desktopCallError(r, parseJSON(`{"action":"screen","full_screen":true}`)).length > 0, "no whole-desktop fallback");
    check(desktopCallError(r, parseJSON(`{"action":"screen","list_windows":true}`)).length > 0, "no unrelated title inventory");
    check(desktopCallError(r, parseJSON(`{"action":"screen","list_windows":true,"app":"editor"}`)) == "", "filtered target discovery allowed");
    check(desktopCallError(r, parseJSON(`{"window":"Editor","steps":[{"action":"type","input_mode":"native"}]}`)).length > 0, "nested mode escalation denied");
    check(desktopCallError(r, parseJSON(`{"window":"Editor","steps":[{"action":"wait"},{"action":"type","input_mode":"native"}]}`)).length > 0, "later batch steps cannot evade validation after an allowed step");
    check(desktopCallError(r, parseJSON(`{"window":"Editor","steps":[{"action":"type","text":"Hello"}]}`)) == "", "batch inherits named target");
    check(!desktopNativeInputAllowed(r, false), "OS boundary independently rejects unauthorized native input");
    check(desktopPolicyRefused("computer", "Loop stopped: step 2: Desktop route: native override denied"), "nested policy refusal is not a transient execution failure");
    check(!desktopPolicyRefused("run", "AssertionError: expected Desktop route: error"), "policy text in a failed test never hides failed verification");
    auto native = task("Click Save in the editor window using native input.");
    const nr = desktopRoute(native);
    check(nr.nativeInput && desktopNativeInputAllowed(nr, false) && !desktopNativeInputAllowed(nr, true), "native authorization never changes background mode");
    add(native, "tool", "Error: no automation API", "run", true);
    check(desktopRoute(native).nativeInput, "a capability gap does not revoke an explicit native requirement");
    auto whole = task("Take a screenshot of the whole desktop.");
    check(desktopRoute(whole).fullDesktop, "explicit whole-desktop observation supported");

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
    add(fallback, "tool", "Error: requires native input", "run", true);
    check(desktopRoute(fallback).nativeInput, "actual native capability requirement permits explicit native mode");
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

    check(screenCaptureTools().length == 0 && experimentalComputerUseTools().length == 0, "old off settings stay off");
    setScreenCaptureSetting(true);
    check(screenCaptureTools().length == 1 && experimentalComputerUseTools().length == 0, "capture opt-in never grants input");
    check(nativeOperationReadOnly("screen", "{}") && diagnosticToolAllowed("screen"), "capture stays read-only for diagnostics and snapshots");
    const capturePrompt = renderSystemPrompt(SystemPromptContext.init);
    check(capturePrompt.canFind("Desktop input is disabled") && capturePrompt.canFind("read-only screen"), "capture availability is described independently");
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
