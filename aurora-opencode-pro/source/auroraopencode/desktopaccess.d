module auroraopencode.desktopaccess;

import std.algorithm : canFind;
import std.json : JSONType, JSONValue;
import std.string : toLower, strip;

enum desktopPolicyRefusalPrefix = "Desktop route: ";

bool desktopPolicyRefused(string tool, string output)
{
    return (tool == "computer" || tool == "screen") && output.canFind(desktopPolicyRefusalPrefix);
}

/// Captured by the conversation owner, never granted by tool arguments or by
/// another chat. Settings remain the outer opt-in gate.
struct DesktopRoute
{
    bool observe, input, fullDesktop;
    string reason;
    /// Read-only capture the human enabled in Settings. It is independent of
    /// request wording; `observe` remains the wording-derived route and input
    /// stays separately gated. Appended so existing positional literals keep
    /// their meaning.
    bool capture;
}

/// Shared at the native OS boundary as well as in argument validation. Native
/// mouse and keyboard input is the primary mode; ghost mouse mode is the
/// background path and must never silently activate native input.
bool desktopNativeInputAllowed(const ref DesktopRoute route, bool backgroundInput)
{ return route.input && !backgroundInput; }

private string field(const ref JSONValue value, string name)
{
    if (value.type == JSONType.object)
        if (auto item = name in value.object)
            if (item.type == JSONType.string) return item.str.strip();
    return "";
}

/// Also called for each primitive in macros/loops. A hidden or hallucinated
/// tool name, nested batch or input-mode override cannot bypass routing.
string desktopCallError(const ref DesktopRoute route, const JSONValue value,
    string inheritedTarget = "", bool ghostMode = false,
    bool committedTarget = false)
{
    if (value.type != JSONType.object) return desktopPolicyRefusalPrefix ~ "Expected an object; use programmatic tools.";
    const action = field(value, "action").toLower();
    const inputMode = field(value, "input_mode").toLower();
    const target = field(value, "window").length ? field(value, "window") :
        field(value, "title").length ? field(value, "title") :
        field(value, "app").length ? field(value, "app") : inheritedTarget;
    if (action == "screen")
    {
        if ("steps" in value.object) return desktopPolicyRefusalPrefix ~ "Screen observation cannot contain input steps.";
        if (!route.observe && !route.capture) return desktopPolicyRefusalPrefix ~ "This task has no need for live pixels. Continue with files, APIs, CLI or headless checks.";
        // Observation the human granted covers the whole desktop and the
        // window names it contains. Waiting for a second literal opt-in (or a
        // title the agent has no way to know) only dead-ended the capture the
        // request asked for, so the granted tier no longer splits.
        return "";
    }
    if (!route.input) return desktopPolicyRefusalPrefix ~ "Desktop input is unnecessary or paused for this request. Continue programmatically.";
    if (inputMode.length && inputMode != "native" && inputMode != "virtual")
        return desktopPolicyRefusalPrefix ~ "input_mode must be native or virtual.";
    if (inputMode == "native" && ghostMode)
        return desktopPolicyRefusalPrefix ~ "Ghost mouse mode is on; it posts to the target window without controlling the real mouse and keyboard. Turn ghost mouse mode off to use native input.";
    if (inputMode == "virtual" && !ghostMode)
        return desktopPolicyRefusalPrefix ~ "Ghost mouse mode is off; native mouse and keyboard control is primary. Turn ghost mouse mode on for background input.";
    if (auto steps = "steps" in value.object)
        if (steps.type == JSONType.array)
        {
            // A batch may establish its target in an earlier step, e.g. focus a
            // window and then type into it. Requiring the same target again at
            // the top level made that natural batch fail before any step ran.
            string batchTarget = target;
            foreach (step; steps.array)
            {
                const error = desktopCallError(route, step, batchTarget,
                    ghostMode, committedTarget);
                if (error.length) return error;
                if (step.type == JSONType.object)
                {
                    const window = field(step, "window");
                    const title = field(step, "title");
                    const app = field(step, "app");
                    if (window.length) batchTarget = window;
                    else if (title.length) batchTarget = title;
                    else if (app.length) batchTarget = app;
                }
            }
            return "";
        }
    // A pointer action at an explicit point is not ambient focus: it resolves
    // the window under that point when it runs. Requiring a title made a
    // coordinate click fail before it could establish the target that the next
    // keystroke inherits.
    const pointerAction = action == "click" || action == "double_click" ||
        action == "right_click" || action == "drag" ||
        action == "mouse_move" || action == "scroll";
    if (pointerAction && ("x" in value.object || "y" in value.object))
        return "";
    // Timed actions send no input and need no target.
    if (action == "wait" || action == "wait_for_change") return "";
    // Keyboard input may follow a click/focus that already established a
    // non-ambient target; the committed window is that explicit evidence.
    if (!target.length && !committedTarget)
        return desktopPolicyRefusalPrefix ~ "Name the target window/title/app before desktop input; do not use ambient foreground focus.";
    return "";
}

string desktopRoutePrompt(const ref DesktopRoute route)
{
    return "Desktop routing: " ~ (route.reason.length ? route.reason :
        "Use files, APIs, CLI and headless checks; this request has no established need for computer use.") ~
        " Computer use is optional, never a routine verification prerequisite. " ~
        "When necessary, observe the relevant window, target input by window/title/app, and verify the application's actual response. " ~
        "Native mouse and keyboard control is the primary mode; ghost mouse mode is the opt-in background-input mode and never moves the real pointer. " ~
        "Do not build scripts that bypass these rules. " ~
        "A policy refusal calls for a different route, not retries of the refused action or a request to press Continue.\n";
}
