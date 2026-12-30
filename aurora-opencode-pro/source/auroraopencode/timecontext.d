module auroraopencode.timecontext;

import auroraopencode.core : ChatSession, activeMessagePath;
import core.time : Duration;
import std.array : appender;
import std.conv : to;
import std.datetime : Clock, SysTime;
import std.format : format;
import std.string : strip;

private static immutable string[7] weekdayNames = [
    "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"
];

private string oneLine(string value)
{
    auto result = appender!string();
    foreach (char ch; value)
        result.put(ch == '\r' || ch == '\n' || ch == '\t' ? ' ' : ch);
    return result.data.strip();
}

private string clockText(SysTime value)
{
    return format("%04d-%02d-%02d %02d:%02d:%02d",
        cast(int) value.year, cast(int) value.month, cast(int) value.day,
        cast(int) value.hour, cast(int) value.minute, cast(int) value.second);
}

private string weekdayName(SysTime value)
{
    const index = cast(int) value.dayOfWeek;
    return index >= 0 && index < weekdayNames.length
        ? weekdayNames[index] : "unknown";
}

private string utcOffsetText(Duration offset)
{
    long minutes = offset.total!"minutes";
    const negative = minutes < 0;
    if (negative) minutes = -minutes;
    return format("UTC%s%02d:%02d", negative ? "-" : "+",
        cast(int) (minutes / 60), cast(int) (minutes % 60));
}

private string timezoneText(SysTime local)
{
    auto text = appender!string();
    text.put(utcOffsetText(local.utcOffset));
    const zone = local.timezone;
    string name = local.dstInEffect ? zone.dstName : zone.stdName;
    if (name.length == 0) name = zone.name;
    name = oneLine(name);
    if (name.length)
    {
        text.put(" (" ~ name);
        if (local.dstInEffect) text.put(", daylight saving time");
        text.put(")");
    }
    else if (local.dstInEffect) text.put(" (daylight saving time)");
    return text.data;
}

private string elapsedDurationText(long seconds)
{
    if (seconds < 60) return to!string(seconds) ~ "s";
    const minutes = seconds / 60;
    if (minutes < 60)
    {
        const remainder = seconds % 60;
        return remainder
            ? format("%dm %ds", cast(int) minutes, cast(int) remainder)
            : format("%dm", cast(int) minutes);
    }
    const hours = minutes / 60;
    if (hours < 24)
    {
        const remainder = minutes % 60;
        return remainder
            ? format("%dh %dm", cast(int) hours, cast(int) remainder)
            : format("%dh", cast(int) hours);
    }
    const days = hours / 24;
    const remainder = hours % 24;
    return remainder
        ? format("%dd %dh", cast(int) days, cast(int) remainder)
        : format("%dd", cast(int) days);
}

private string toolDurationText(long milliseconds)
{
    if (milliseconds < 1000) return to!string(milliseconds) ~ "ms";
    const tenths = (milliseconds + 50) / 100;
    if (tenths < 600)
        return format("%d.%ds", cast(int) (tenths / 10), cast(int) (tenths % 10));
    const seconds = milliseconds / 1000;
    return elapsedDurationText(seconds);
}

private string ageText(long createdAt, long nowUnix)
{
    if (createdAt <= 0 || nowUnix <= 0) return "time unavailable";
    if (createdAt > nowUnix)
        return "timestamp is " ~ elapsedDurationText(createdAt - nowUnix) ~
            " after this snapshot";
    return elapsedDurationText(nowUnix - createdAt) ~ " ago";
}

private string eventLine(string label, long createdAt, SysTime localNow,
    long nowUnix, string detail = "")
{
    if (createdAt <= 0) return "";
    const eventLocal = SysTime.fromUnixTime(createdAt, localNow.timezone);
    auto line = appender!string();
    line.put("  " ~ label ~ ": " ~ clockText(eventLocal) ~ " local (" ~
        ageText(createdAt, nowUnix));
    if (detail.length) line.put("; " ~ detail);
    line.put(")\n");
    return line.data;
}

/// Build the model-visible time snapshot for one request. `localNow` is the
/// request instant already expressed in the timezone the model should use.
/// Persisted message timestamps are projected into that same timezone so local
/// clock times and relative ages cannot drift apart across timezone changes.
public string timePerceptionContext(const ref ChatSession session, SysTime localNow)
{
    const nowUnix = localNow.toUnixTime();
    const utc = localNow.toUTC();
    long humanAt, assistantAt, toolAt, toolMs;
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.createdAt <= 0) continue;
        if (humanAt == 0 && message.role == "user" && !message.internal)
            humanAt = message.createdAt;
        else if (assistantAt == 0 && message.role == "assistant")
            assistantAt = message.createdAt;
        else if (toolAt == 0 && message.role == "tool")
        {
            toolAt = message.createdAt;
            toolMs = message.toolElapsedMs;
        }
        if (humanAt && assistantAt && toolAt) break;
    }

    auto output = appender!string();
    output.put("\n# Time perception\n<time>\n");
    output.put("  Clock snapshot (request preparation): " ~ weekdayName(localNow) ~
        ", " ~ clockText(localNow) ~ " local\n");
    output.put("  Local timezone: " ~ timezoneText(localNow) ~ "\n");
    output.put("  UTC time: " ~ utc.toISOExtString()[0 .. 19] ~ "Z\n");
    bool hasEvent;
    if (humanAt)
    {
        output.put(eventLine("Latest human message", humanAt, localNow, nowUnix));
        hasEvent = true;
    }
    if (assistantAt)
    {
        output.put(eventLine("Latest assistant message", assistantAt, localNow, nowUnix));
        hasEvent = true;
    }
    if (toolAt)
    {
        const detail = toolMs > 0
            ? "tool took " ~ toolDurationText(toolMs) : "";
        output.put(eventLine("Latest tool result", toolAt, localNow, nowUnix, detail));
        hasEvent = true;
    }
    if (session.goal.length && session.goalStatus == "active" &&
        session.goalStartedAt > 0)
    {
        output.put(eventLine("Active goal started", session.goalStartedAt,
            localNow, nowUnix));
        hasEvent = true;
    }
    if (!hasEvent)
        output.put("  No timestamped conversation events are recorded in the active branch.\n");
    output.put("</time>\n");
    output.put("Treat this snapshot as the authoritative current time for this request, " ~
        "and compare it with recorded message timestamps instead of guessing. The snapshot " ~
        "does not advance while you think or stream; event ages are measured from the " ~
        "snapshot instant. Do not infer elapsed time for unrecorded work, and do not promise " ~
        "to wait or act later unless an available tool can actually do so.\n");
    return output.data;
}

/// Normal request-boundary entry point: capture the host's current local clock.
public string agentTimeContext(const ref ChatSession session)
{
    return timePerceptionContext(session, Clock.currTime.toLocalTime());
}