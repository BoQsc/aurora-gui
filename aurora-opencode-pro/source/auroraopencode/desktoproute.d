module auroraopencode.desktoproute;

import auroraopencode.core : ChatMessage, ChatSession, activeMessagePath;
import auroraopencode.contextpolicy : currentResponseRequest;
import auroraopencode.requestintent : instructionText, requestsVerb, diagnosticFollowUpRequest, directQuestionRequest, requestIntent, RequestIntent;
import auroraopencode.taskflow : taskActionPath, taskMessagePath, taskInstruction;
import auroraopencode.nativetooldefs : nativeOperationReadOnly;
// experimental: computer use - the capture opt-in is the read-only screen
// tool's authority, independent of request wording.
import auroraopencode.computeruse : experimentalScreenCaptureEnabled;
import std.algorithm : canFind;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : toLower, strip;

public import auroraopencode.desktopaccess;

private bool containsAny(string text, const(string)[] phrases)
{
    foreach (phrase; phrases) if (text.canFind(phrase)) return true;
    return false;
}

/// A noun that names a browsable surface. Navigation verbs become desktop work
/// only when they point at one of these; "navigate the repository" and "browse
/// the files" stay programmatic. Whole words only: "table" must not match
/// "tab".
private bool namesBrowsableSurface(string text)
{
    import std.regex : matchFirst;
    return cast(bool) matchFirst(text,
        `\b(?:videos?|channels?|playlists?|tabs?|pages?|websites?|webpages?|browsers?|urls?|youtube|google|feeds?)\b`);
}

/// A cause-seeking message can still ask for the whole working path to be
/// exercised. That is an explicit action request, not permission to resume an
/// unrelated desktop task: the task instruction still has to grant input.
private bool requestsWholePathTest(string request)
{
    const asksToExercise = containsAny(request, ["to test", "test the", "test this",
        "test it", "test end", "test entire", "test whole", "verify the",
        "verify this", "verify end", "check the path", "check the flow"]);
    return asksToExercise &&
        containsAny(request, ["entire path", "whole path", "full path",
            "working path", "end to end", "end-to-end", "flow through"]);
}

/// The desktop access one instruction asks for, judged by its own words.
private DesktopRoute instructionRoute(string raw, out bool gui,
    out bool observation, out bool explicitControl)
{
    DesktopRoute result;
    const request = instructionText(raw).toLower();
    gui = containsAny(request, ["screen", "desktop", "window", "browser", " gui", "visual", "game", "application", " app"]);
    observation = (gui && requestsVerb(request, ["capture", "screenshot", "observe", "look"])) ||
        (containsAny(request, ["screenshot", "screen capture"]) && requestsVerb(request, ["take", "show"])) ||
        containsAny(request, ["what do you see", "what can you see", "what is on screen", "what's on screen",
            "what is on the screen", "what is on my desktop", "visually inspect", "visually verify"]);
    // Hovering is pointer input like click/drag. Without it, "open ... and
    // hover ..." was routed as ordinary work and the computer tool was
    // withheld, so the agent could not perform the requested interaction.
    // Navigation is pointer work. "try to list all the videos by navigating"
    // was routed as ordinary work, so the computer tool was withheld and the
    // agent had no route to the page it was told to read. A method clause
    // ("by navigating") never sits in imperative position, so it needs its own
    // form. The surface word keeps source-tree navigation programmatic.
    const navigation = requestsVerb(request,
            ["navigate", "navigating", "navigation", "browse", "browsing"]) ||
        containsAny(request, ["by navigating", "by browsing", "via navigating",
            "through navigation"]);
    const gestures = requestsVerb(request, ["click", "double-click", "right-click", "drag", "scroll", "play", "hover"]) ||
        (gui && requestsVerb(request, ["press", "type", "focus"])) ||
        (navigation && namesBrowsableSurface(request));
    // The Settings label is "Computer use": naming the feature ("use computer
    // use to ...") is as explicit as "use the computer tool" and must expose
    // the tool even when the request contains no click/drag verb.
    explicitControl = gestures || containsAny(request, ["use computer tools", "use the computer tool",
        "use desktop control", "use computer use", "use computer-use", "using computer use", "using computer-use"]);
    // A bug description containing "click" is not authorization to click.
    // Explanatory follow-ups also cannot resume old input.
    result.observe = observation || explicitControl;
    result.input = explicitControl;
    // Pixels the human asked the agent to look at are the whole observation,
    // not a riddle about window titles: a tasked capture dead-ended until the
    // request happened to contain "full screen", and an interaction task could
    // never see the window it was told to click. Observation stays optional and
    // input/native input stay separately gated.
    result.fullDesktop = result.observe;
    return result;
}

/// Desktop access the task's establishing instruction requested. A follow-up
/// that continues that task keeps the authorization the human gave there,
/// instead of hiding the very tool the task is about; capability evidence is
/// still per-request, and a withdrawal below still wins.
private DesktopRoute taskInstructionRoute(const ref ChatSession session)
{
    foreach (index; taskMessagePath(session))
    {
        const ref message = session.messages[index];
        if (!taskInstruction(session, message)) continue;
        bool gui, observation, explicitControl;
        return instructionRoute(message.content, gui, observation, explicitControl);
    }
    return DesktopRoute.init;
}

/// Desktop observation a diagnosis inherits from the work it diagnoses. When
/// the previous instruction was desktop work and this task was opened to
/// explain that work's failure, the failure has to stay observable. History
/// never grants input, and an unrelated new task gets nothing.
private DesktopRoute diagnosedDesktopRoute(const ref ChatSession session)
{
    DesktopRoute result;
    if (!session.contract.startMessageId.length) return result;
    const path = activeMessagePath(session);
    size_t start = size_t.max;
    foreach (i, index; path)
        if (session.messages[index].id == session.contract.startMessageId) start = i;
    if (start is size_t.max || start == 0) return result;
    if (requestIntent(session.messages[path[start]].content) != RequestIntent.diagnosis)
        return result;
    foreach_reverse (index; path[0 .. start])
    {
        const ref message = session.messages[index];
        if (!taskInstruction(session, message)) continue;
        bool gui, observation, explicitControl;
        const prior = instructionRoute(message.content, gui, observation, explicitControl);
        if (prior.observe)
        {
            result.observe = true;
            result.fullDesktop = prior.fullDesktop;
        }
        break;
    }
    return result;
}

DesktopRoute desktopRoute(const ref ChatSession session)
{
    bool gui, observation, explicitControl;
    DesktopRoute result = instructionRoute(currentResponseRequest(session),
        gui, observation, explicitControl);
    // Settings > "See the screen" is an explicit, read-only opt-in. It
    // authorizes the screen tool on its own, so a task whose wording does not
    // mention pixels still receives it instead of falling back to a
    // PowerShell/Python screenshot script.
    result.capture = experimentalScreenCaptureEnabled();
    if (result.capture) result.fullDesktop = true;
    // An explicit programmatic-only/no-screenshot instruction is a withdrawal
    // that outranks the Settings opt-in and any inherited route. Read it before
    // the early return so an ordinary-worded turn cannot skip it.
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
    if (forbidden) result = DesktopRoute.init;
    const request = instructionText(currentResponseRequest(session)).toLower();
    // A cause-seeking follow-up may still observe, but it never resumes input.
    const diagnostic = diagnosticFollowUpRequest(currentResponseRequest(session));
    // One exception: when that message explicitly asks to exercise the whole
    // working path, testing it is the point of the follow-up. Input still comes
    // only from the task's own instruction below, never from the diagnostic.
    const pauseInput = diagnostic && !requestsWholePathTest(request);
    result.input = result.input && !pauseInput;

    // The human's own instruction is the lasting authorization for this task:
    // "rework the minimized-window capture" after "look at the Edge window"
    // still needs the desktop tool offered so its behavior can be verified.
    // Without this, every follow-up hid the tool the task was about.
    bool inherited;
    if (!result.observe && !result.input)
    {
        const fromTask = taskInstructionRoute(session);
        if (fromTask.observe || fromTask.input)
        {
            inherited = true;
            result.observe = fromTask.observe;
            result.input = fromTask.input && !pauseInput;
            result.fullDesktop = fromTask.fullDesktop;
        }
    }
    // A task opened to diagnose desktop work the previous instruction asked
    // for stays observable: the window the user reported is the subject.
    bool diagnosed;
    if (!result.observe && !result.input)
    {
        const fromDiagnosis = diagnosedDesktopRoute(session);
        if (fromDiagnosis.observe)
        {
            diagnosed = true;
            result.observe = true;
            result.fullDesktop = fromDiagnosis.fullDesktop;
        }
    }
    if (result.observe || result.input) result.reason = diagnosed
        ? "This task diagnoses desktop work from the previous instruction; observation stays available."
        : inherited
            ? "This task's instruction requested desktop work, and this follow-up continues that task."
            : "The current request requires visible observation or GUI interaction.";
    const actionQuestion = requestsWholePathTest(request) ||
        requestsVerb(request, ["fix", "repair", "verify", "test", "check", "implement", "configure"]);
    // Ordinary turns need neither a desktop tool nor a scan of long task
    // histories for capability receipts. A side question cannot inherit them.
    if ((!gui && !explicitControl && !observation && !result.observe && !result.input) ||
        (directQuestionRequest(currentResponseRequest(session)) && !actionQuestion && !explicitControl && !observation))
    {
        // The capture opt-in survives on its own; any wording-derived or
        // inherited observation/input does not. Returning the inherited route
        // here let a diagnostic question keep desktop access again.
        result.observe = false;
        result.input = false;
        result.fullDesktop = result.capture;
        result.reason = "";
        return result;
    }

    // Only execution receipts from this action scope can establish a missing
    // programmatic capability. Ordinary build/test/network failures cannot.
    bool gap;
    string receipt;
    foreach (index; taskActionPath(session))
    {
        const ref message = session.messages[index];
        if (message.role != "tool") continue;
        if (["write", "edit", "apply_patch", "copy", "move", "rename", "remove", "download", "youtube_download", "create_folder"].canFind(message.toolName) ||
            (["data", "archive"].canFind(message.toolName) && !nativeOperationReadOnly(message.toolName, message.toolArgs)))
        { gap = false; receipt = ""; }
        if (!["run", "verify", "computer"].canFind(message.toolName)) continue;
        const output = message.content.toLower();
        const capability = containsAny(output, ["no automation api", "no automation interface", "no cli interface", "gui-only workflow",
            "headless mode is not supported", "background input is not supported", "requires native input", "requires physical input"]);
        const ordinaryFailure = containsAny(output, ["assertionerror", "syntaxerror", "compile error", "linker error", "http 429", "http 503", "timed out"]);
        if (message.failed && capability && !ordinaryFailure && !output.canFind(desktopPolicyRefusalPrefix.toLower()))
        {
            gap = true; receipt = message.id;
        }
        else if (!message.failed && message.toolName != "computer" &&
            containsAny(output, ["ui verification passed", "visual verification passed", "headless verification passed"]))
        { gap = false; receipt = ""; }
    }
    if (gui && gap && (!directQuestionRequest(currentResponseRequest(session)) || actionQuestion || explicitControl || observation))
    {
        result.observe = true;
        result.input = !diagnosticFollowUpRequest(currentResponseRequest(session));
        result.reason = "A current execution receipt establishes a missing programmatic UI capability: " ~ receipt;
    }

    // Persist an explicit programmatic-only restriction within this task,
    // including across reply/research follow-ups and goal continuations.
    if (forbidden) return DesktopRoute.init;
    if (inputForbidden) result.input = false;
    return result;
}
