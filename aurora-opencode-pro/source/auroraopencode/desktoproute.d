module auroraopencode.desktoproute;

import auroraopencode.core : ChatSession;
import auroraopencode.contextpolicy : currentResponseRequest;
import auroraopencode.requestintent : instructionText, requestsVerb, diagnosticFollowUpRequest, directQuestionRequest;
import auroraopencode.taskflow : taskActionPath, taskMessagePath, taskInstruction;
import auroraopencode.nativetooldefs : nativeOperationReadOnly;
import std.algorithm : canFind;
import std.json : JSONType, JSONValue;
import std.string : toLower, strip;

public import auroraopencode.desktopaccess;

private bool containsAny(string text, const(string)[] phrases)
{
    foreach (phrase; phrases) if (text.canFind(phrase)) return true;
    return false;
}

DesktopRoute desktopRoute(const ref ChatSession session)
{
    DesktopRoute result;
    const request = instructionText(currentResponseRequest(session)).toLower();
    const gui = containsAny(request, ["screen", "desktop", "window", "browser", " gui", "visual", "game", "application", " app"]);
    const observation = (gui && requestsVerb(request, ["capture", "screenshot", "observe", "look"])) ||
        (containsAny(request, ["screenshot", "screen capture"]) && requestsVerb(request, ["take", "show"])) ||
        containsAny(request, ["what do you see", "what can you see", "what is on screen", "what's on screen",
            "what is on the screen", "what is on my desktop", "visually inspect", "visually verify"]);
    const gestures = requestsVerb(request, ["click", "double-click", "right-click", "drag", "scroll", "play"]) ||
        (gui && requestsVerb(request, ["press", "type", "focus"]));
    const explicitControl = gestures || containsAny(request, ["use computer tools", "use the computer tool", "use desktop control"]);
    // A bug description containing "click" is not authorization to click.
    // Explanatory follow-ups also cannot resume old input.
    result.observe = observation || explicitControl;
    result.input = explicitControl && !diagnosticFollowUpRequest(currentResponseRequest(session));
    result.fullDesktop = containsAny(request, ["whole desktop", "entire desktop", "full screen", "full-screen", "all windows", "visible desktop"]);
    result.nativeInput = result.input && containsAny(request, ["native input", "physical input", "real mouse", "real pointer", "foreground", "play"]);
    if (result.observe || result.input) result.reason = "The current request requires visible observation or GUI interaction.";
    const actionQuestion = requestsVerb(request, ["fix", "repair", "verify", "test", "check", "implement", "configure"]);
    // Ordinary turns need neither a desktop tool nor a scan of long task
    // histories for capability receipts. A side question cannot inherit them.
    if ((!gui && !explicitControl && !observation) ||
        (directQuestionRequest(currentResponseRequest(session)) && !actionQuestion && !explicitControl && !observation))
        return DesktopRoute.init;

    // Only execution receipts from this action scope can establish a missing
    // programmatic capability. Ordinary build/test/network failures cannot.
    bool gap, nativeGap;
    string receipt;
    foreach (index; taskActionPath(session))
    {
        const ref message = session.messages[index];
        if (message.role != "tool") continue;
        if (["write", "edit", "apply_patch", "copy", "move", "rename", "remove", "download", "create_folder"].canFind(message.toolName) ||
            (["data", "archive"].canFind(message.toolName) && !nativeOperationReadOnly(message.toolName, message.toolArgs)))
        { gap = nativeGap = false; receipt = ""; }
        if (!["run", "verify", "computer"].canFind(message.toolName)) continue;
        const output = message.content.toLower();
        const capability = containsAny(output, ["no automation api", "no automation interface", "no cli interface", "gui-only workflow",
            "headless mode is not supported", "background input is not supported", "requires native input", "requires physical input"]);
        const ordinaryFailure = containsAny(output, ["assertionerror", "syntaxerror", "compile error", "linker error", "http 429", "http 503", "timed out"]);
        if (message.failed && capability && !ordinaryFailure && !output.canFind(desktopPolicyRefusalPrefix.toLower()))
        {
            gap = true; receipt = message.id;
            nativeGap = containsAny(output, ["background input is not supported", "requires native input", "requires physical input"]);
        }
        else if (!message.failed && message.toolName != "computer" &&
            containsAny(output, ["ui verification passed", "visual verification passed", "headless verification passed"]))
        { gap = nativeGap = false; receipt = ""; }
    }
    if (gui && gap && (!directQuestionRequest(currentResponseRequest(session)) || actionQuestion || explicitControl || observation))
    {
        result.observe = true;
        result.input = !diagnosticFollowUpRequest(currentResponseRequest(session));
        result.nativeInput = result.input && (result.nativeInput || nativeGap);
        result.reason = "A current execution receipt establishes a missing programmatic UI capability: " ~ receipt;
    }

    // Persist an explicit programmatic-only restriction within this task,
    // including across reply/research follow-ups and goal continuations.
    bool forbidden, inputForbidden;
    foreach (index; taskMessagePath(session))
    {
        const ref message = session.messages[index];
        if (!taskInstruction(session, message)) continue;
        const text = instructionText(message.content).toLower();
        if (containsAny(text, ["do not use computer", "don't use computer", "no computer use", "no screenshots", "do not use screenshots", "don't use screenshots", "do not capture", "don't capture", "programmatic only", "programmatic-only"]))
            forbidden = true;
        else if (requestsVerb(text, ["click", "drag", "scroll", "press", "focus", "play"]) ||
            containsAny(text, ["use the computer tool", "use computer tools", "take a screenshot"])) forbidden = false;
        if (containsAny(text, ["no desktop control", "no desktop input", "do not control", "don't control", "do not click", "don't click"]))
            inputForbidden = true;
        else if (requestsVerb(text, ["click", "drag", "scroll", "press", "focus", "play"])) inputForbidden = false;
    }
    if (forbidden) return DesktopRoute.init;
    if (inputForbidden) result.input = result.nativeInput = false;
    return result;
}
