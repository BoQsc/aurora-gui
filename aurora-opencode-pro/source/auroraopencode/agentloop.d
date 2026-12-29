module auroraopencode.agentloop;

import auroraopencode.core : ChatSession, ChatMessage, activeMessagePath;
import auroraopencode.outputguard : outputRecoveryMarker;
import auroraopencode.outputrecovery : outputRecoveryCount;
import auroraopencode.taskcontext : taskExcerpt;
import auroraopencode.contextpolicy : latestActualUserRequest;
import auroraopencode.executioncontrol : checkCategory, checkCommands;
import std.conv : to;
import std.string : startsWith, toLower, indexOf, replace;
import std.json : JSONValue, JSONType, parseJSON;
import std.digest.sha : sha256Of;
import std.digest : toHexString;
import std.path : buildNormalizedPath;

/// Only an actual provider rejection can tighten a request budget. This is
/// distinct from the user's selected context target and never deletes history.
int providerContextLimit(string failure)
{
    import std.regex : matchFirst;
    const match = matchFirst(failure.toLower(),
        `(?:available context size\s*\(|maximum context length(?: is| of|:)?\s*|context (?:window|limit)(?: is| of|:)?\s*)([0-9][0-9,]*)`);
    if (!match.length) return 0;
    try return to!int(match[1].replace(",", ""));
    catch (Exception) return 0;
}

/// Explicit overflow wording is stronger evidence than a generic HTTP 400
/// type such as `invalid_request_error`, which providers also attach to
/// malformed requests, unsupported parameters and upstream rejections that
/// have nothing to do with context pressure.
bool explicitContextOverflowFailure(string failure)
{
    const lower = failure.toLower();
    return providerContextLimit(failure) > 0 ||
        lower.indexOf("context_length_exceeded") >= 0 ||
        lower.indexOf("maximum context length") >= 0 ||
        lower.indexOf("prompt is too long") >= 0 ||
        lower.indexOf("too many tokens") >= 0 ||
        lower.indexOf("context window exceeded") >= 0 ||
        lower.indexOf("available context size") >= 0 ||
        lower.indexOf("exceeds the available context") >= 0;
}

/// HTTP 400 also covers unsupported models, rejected credentials, exhausted
/// quotas and opaque upstream rejections such as CommandCode's generic
/// `invalid_request_error`. None of those is context pressure: treating one as
/// an overflow tightened the learned compaction budget on every automatic
/// retry until it reached a single token and compacted every message.
bool nonContextClientFailure(string failure)
{
    if (explicitContextOverflowFailure(failure)) return false;
    const lower = failure.toLower();
    foreach (phrase; [
        "not supported", "unsupported", "unknown model", "invalid model",
        "model_not_found", "model not found", "no such model", "does not exist",
        "isn't included", "is not included", "not included in",
        "isn't supported", "doesn't serve", "does not serve",
        "isn't available", "is not available", "not available on this endpoint",
        "invalid_request_error", "provider rejected this request",
        "invalid api key", "incorrect api key", "invalid_api_key",
        "unauthorized", "authentication", "forbidden", "permission denied",
        "rate limit", "rate_limit", "quota", "insufficient", "billing",
    ])
        if (lower.indexOf(phrase) >= 0) return true;
    return false;
}

int rejectedContextBudget(string failure, int current)
{
    const lower = failure.toLower();
    const available = providerContextLimit(failure);
    if (!available && lower.indexOf("context_length_exceeded") < 0 &&
        lower.indexOf("prompt is too long") < 0 && lower.indexOf("too many tokens") < 0 &&
        lower.indexOf("context window exceeded") < 0) return 0;
    int bound = current;
    if (available > 0 && (bound <= 0 || available < bound)) bound = available;
    if (bound <= 0) return 0;
    const reduced = cast(int)(cast(long) bound * 3 / 4);
    return reduced < 1024 && bound >= 1024 ? 1024 : reduced > 0 ? reduced : bound;
}

/// Both execution owners apply this value decision. Retries are scheduled,
/// cancellable operations, never recursive calls or a terminal attempt budget.
struct AgentRecovery
{
    string guidance;
    int delayMs;
    int attempt;
}

AgentRecovery recoverAgent(const ref ChatSession session, string cause, int attempts = -1)
{
    AgentRecovery result;
    const count = attempts < 0 ? outputRecoveryCount(session) : attempts;
    result.attempt = count == int.max ? int.max : count + 1;
    // Quick repairs first, then a bounded cadence during a persistent outage.
    // Productive work never waits, and no number of failed repairs ends work.
    result.delayMs = count < 2 ? 0 : count < 7 ? 500 << (count - 2) : 30_000;
    result.guidance = outputRecoveryMarker ~ " attempt=" ~ to!string(result.attempt) ~
        " cause=" ~ cause ~ "\n";
    result.guidance ~= "Continue from the recorded transcript and actual observations.\n";
    return result;
}

struct ObservationRecovery
{
    int repeats, notices, sinceNotice;
    string tool, arguments;
    bool focused() const { return repeats >= 3 && notices >= 1; }
}

/// Prefix of the guidance this module emits. The observation scan must
/// recognize its own notice, or it re-injects the same diagnosis on every call
/// without any new activity. The older cause marker stays readable so saved
/// histories keep their meaning.
private enum stagnantObservationMarker = "Observation state: ";

/// Identify repeated information independently of JSON argument order and read
/// defaults. Different ranges/results remain different observations. A process
/// poll, real edit, novel check or execution failure ends this streak.
private string observationKey(const ref ChatMessage message)
{
    if (!message.failed && message.verificationCheck.length)
        return acceptedCheckKey(message);
    string target = message.toolArgs;
    try
    {
        auto args = parseJSON(target);
        if (args.type == JSONType.object)
        {
            if (message.toolName == "read" || message.toolName == "list" || message.toolName == "dshell")
            {
                if (message.toolName == "dshell")
                {
                    const command = "command" in args.object;
                    if (command is null || command.type != JSONType.string || command.str != "list") return "";
                }
                auto path = "filePath" in args.object;
                if (path is null) path = "path" in args.object;
                if (path !is null && path.type == JSONType.string)
                {
                    target = buildNormalizedPath(path.str).replace("\\", "/");
                    version (Windows) target = target.toLower();
                }
            }
            else target = args.toString();
        }
    }
    catch (Exception) {}
    if (message.toolName != "read" && message.toolName != "list" && message.toolName != "dshell" &&
        message.toolName != "grep" && message.toolName != "glob" && message.toolName != "read_plan" &&
        message.toolName != "calculate" && message.toolName != "run" &&
        message.toolName != "bash" && message.toolName != "verify") return "";
    return message.toolName ~ "\n" ~ target ~ "\n" ~ sha256Of(message.content).toHexString().idup;
}

private string acceptedCheckKey(const ref ChatMessage message)
{
    string source = message.verificationScope;
    try
    {
        const report = parseJSON(message.content);
        if (report.type == JSONType.object)
            if (auto hash = "inputsSha256" in report.object)
                if (hash.type == JSONType.string) source = hash.str;
    }
    catch (Exception) {}
    auto commands = checkCommands(message);
    if (!commands.length) commands = [message.toolArgs];
    return "accepted-check\n" ~ checkCategory(message.verificationCheck) ~ "\n" ~ source ~ "\n" ~ JSONValue(commands).toString();
}

ObservationRecovery observationRecovery(const ref ChatSession session)
{
    ObservationRecovery result;
    int[string] observations;
    int inspected;
    bool latestNotice;
    const path = activeMessagePath(session);
    bool[string] accepted;
    bool[size_t] newChecks;
    const begin = path.length > 2048 ? path.length - 2048 : 0;
    foreach (index; path[begin .. $])
    {
        const ref message = session.messages[index];
        if ((message.role == "user" && !message.internal) || message.workspaceChanged)
            accepted = null;
        if (message.role != "tool") continue;
        if (message.failed && (message.toolName == "run" || message.toolName == "bash" || message.toolName == "verify"))
            accepted = null;
        if (message.failed || !message.verificationCheck.length) continue;
        const key = acceptedCheckKey(message);
        if (!(key in accepted)) newChecks[index] = true;
        accepted[key] = true;
    }
    foreach_reverse (index; path[begin .. $])
    {
        const ref message = session.messages[index];
        if (message.role == "user" && !message.internal) break;
        if (message.internal && (message.content.indexOf("cause=unchanged_tool_results") >= 0 ||
            message.content.startsWith(stagnantObservationMarker)))
        { ++result.notices; latestNotice = true; }
        if (message.role != "tool") continue;
        if (++inspected > 128) break;
        if (message.workspaceChanged || (index in newChecks)) break;
        // A concrete execution failure needs targeted inspection. A successful
        // file-viewer command and a duplicate passing checker do not retire an
        // unresolved observation loop or manufacture new verification progress.
        if (message.failed && (message.toolName == "run" || message.toolName == "bash" ||
            message.toolName == "verify" || message.toolName == "write" || message.toolName == "edit" ||
            message.toolName == "apply_patch")) break;
        if (message.toolName == "update_plan" || message.toolName == "update_subplan") continue;
        const key = observationKey(message);
        if (!key.length) break;
        if (!latestNotice) ++result.sinceNotice;
        const repeats = ++observations[key];
        if (repeats > result.repeats)
        {
            result.repeats = repeats;
            result.tool = message.toolName;
            result.arguments = message.toolArgs;
        }
    }
    return result;
}

string stagnantToolGuidance(const ref ChatSession session)
{
    const state = observationRecovery(session);
    if (state.repeats < 3 || (state.notices && state.sinceNotice < 3)) return "";
    return "Observation state: the same unchanged result was returned " ~ to!string(state.repeats) ~
        " times: " ~ state.tool ~ " " ~ taskExcerpt(state.arguments, 500) ~
        ". Its retained evidence is available. Run the next declared behavioral check or take a concrete action that advances the unresolved outcome rather than reconstructing the inventory.";
}
