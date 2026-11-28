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
    bool observe, input, nativeInput, fullDesktop;
    string reason;
}

/// Shared at the native OS boundary as well as in argument validation. A
/// background-mode keyboard helper must never silently activate native input.
bool desktopNativeInputAllowed(const ref DesktopRoute route, bool background)
{ return route.input && route.nativeInput && !background; }

private string field(const ref JSONValue value, string name)
{
    if (value.type == JSONType.object)
        if (auto item = name in value.object)
            if (item.type == JSONType.string) return item.str.strip();
    return "";
}

/// Also called for each primitive in macros/loops. A hidden or hallucinated
/// tool name, nested batch or input-mode override cannot bypass routing.
string desktopCallError(const ref DesktopRoute route, const JSONValue value, string inheritedTarget = "")
{
    if (value.type != JSONType.object) return desktopPolicyRefusalPrefix ~ "Expected an object; use programmatic tools.";
    const action = field(value, "action").toLower();
    const target = field(value, "window").length ? field(value, "window") :
        field(value, "title").length ? field(value, "title") : inheritedTarget;
    if (action == "screen")
    {
        if ("steps" in value.object) return desktopPolicyRefusalPrefix ~ "Screen observation cannot contain input steps.";
        if (!route.observe) return desktopPolicyRefusalPrefix ~ "This task has no need for live pixels. Continue with files, APIs, CLI or headless checks.";
        foreach (key; ["full_screen", "list_windows"])
            if (auto flag = key in value.object)
                if (flag.type == JSONType.true_ && !route.fullDesktop &&
                    (key == "full_screen" || (!target.length && !field(value, "app").length)))
                    return desktopPolicyRefusalPrefix ~ "Scope observation to the relevant window/app; whole-desktop observation was not requested.";
        return "";
    }
    if (!route.input) return desktopPolicyRefusalPrefix ~ "Desktop input is unnecessary or paused for this request. Continue programmatically.";
    if (!target.length) return desktopPolicyRefusalPrefix ~ "Name the target window/title before desktop input; do not use ambient foreground focus.";
    if (field(value, "input_mode").toLower() == "native" && !route.nativeInput)
        return desktopPolicyRefusalPrefix ~ "Use virtual background input. Native input needs an explicit task requirement or a current capability failure.";
    if (auto steps = "steps" in value.object)
        if (steps.type == JSONType.array)
            foreach (step; steps.array)
            {
                const error = desktopCallError(route, step, target);
                if (error.length) return error;
            }
    return "";
}

string desktopRoutePrompt(const ref DesktopRoute route)
{
    return "Desktop routing: " ~ (route.reason.length ? route.reason :
        "Use files, APIs, CLI and headless checks; this request has no established need for desktop access.") ~
        " Desktop access is optional, never a routine verification prerequisite. " ~
        "When necessary, observe the relevant window, target input by window/title, default to virtual background input, " ~
        "and verify the application's actual response. Do not build scripts that bypass these rules. " ~
        "A policy refusal calls for a different route, not retries of the refused action or a request to press Continue.\n";
}
