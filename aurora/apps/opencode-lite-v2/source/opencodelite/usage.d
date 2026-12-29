module opencodelite.usage;

import std.conv : to;
import std.datetime : Date, DayOfWeek, SysTime, hours;
import std.string : toLower, split;

/// The same Flash calendar as Pro's deepseekpeak.d. This is a local
/// schedule hint. The selected provider determines actual usage and rates.
private bool scheduledPeak(SysTime utc)
{
    const day = Date(utc.year, utc.month, utc.day).dayOfWeek;
    if (day == DayOfWeek.sat || day == DayOfWeek.sun ||
        !(utc.hour >= 1 && utc.hour < 4 || utc.hour >= 6 && utc.hour < 10)) return false;
    const china = utc + hours(8);
    const date = cast(int)china.month * 100 + china.day;
    if (china.year == 2025)
        return !(date == 101 || date >= 128 && date <= 204 || date >= 404 && date <= 406 ||
            date >= 501 && date <= 505 || date >= 531 && date <= 602 || date >= 1001 && date <= 1008);
    if (china.year == 2026)
        return !(date >= 101 && date <= 103 || date >= 215 && date <= 223 ||
            date >= 404 && date <= 406 || date >= 501 && date <= 505 ||
            date >= 619 && date <= 621 || date >= 925 && date <= 927 ||
            date >= 1001 && date <= 1007);
    return true;
}

string flashSchedule(string model, SysTime time)
{
    if (model.split("/")[$ - 1].toLower != "deepseek-v4.1-flash") return "";
    const utc = time.toUTC();
    const peak = scheduledPeak(utc);
    const label = peak ? "Peak" : "Off-peak";
    // All transitions are on an hour. Find the next one without polling
    // individual minutes throughout a long weekend.
    foreach (i; 1 .. 15 * 24)
        if (scheduledPeak(utc + hours(i)) != peak)
        {
            const minutes = i * 60 - utc.minute;
            return label ~ " " ~ to!string(minutes / 60) ~ "h " ~
                (minutes % 60 < 10 ? "0" : "") ~ to!string(minutes % 60) ~ "m";
        }
    return label;
}

string totalTime(long millis)
{
    const s = millis / 1000;
    if (s >= 3600) return to!string(s / 3600) ~ "h " ~ to!string(s / 60 % 60) ~ "m";
    if (s >= 60) return to!string(s / 60) ~ "m " ~ to!string(s % 60) ~ "s";
    return s ? to!string(s) ~ "s" : "0";
}

string grouped(long value)
{
    const digits = to!string(value);
    string result;
    foreach (i, c; digits)
    {
        if (i && (digits.length - i) % 3 == 0) result ~= ',';
        result ~= c;
    }
    return result;
}

/// Read a point-in-time snapshot on request, off the UI thread. No new
/// database, constant scanning or requests for private account information.
string usageReport(string workspace, string active, string month)
{
    import opencodelite.store : loadStore, stampKey;
    import opencodelite.settings : sameWorkspace;
    import std.algorithm.sorting : sort;
    import std.array : join;
    import std.string : startsWith;

    struct Totals
    {
        long input, output, total, time;
        size_t replies;
        bool[string] seen;

        void add(string id, int prompt, int completion, int tokens, int elapsed)
        {
            if (id.length && id in seen) return;
            if (id.length) seen[id] = true;
            ++replies;
            input += prompt;
            output += completion;
            total += tokens;
            time += elapsed;
        }

        string line(string title) const
        {
            return title ~ "    " ~ grouped(total) ~ " tokens    " ~ grouped(input) ~
                " in    " ~ grouped(output) ~ " out" ~
                (time ? "    " ~ (time < 1000 ? to!string(time) ~ " ms" : totalTime(time)) : "");
        }
    }

    Totals here, project, all;
    long[string] providers;
    auto store = loadStore(true);
    foreach (session; store.sessions)
    {
        const local = sameWorkspace(session.workspace, workspace);
        foreach (ref message; session.messages)
        {
            if (message.role != "assistant" || message.totalTokens <= 0) continue;
            const id = message.id;
            if (session.id == active)
                here.add(id, message.promptTokens, message.completionTokens,
                    message.totalTokens, message.elapsedMs);
            if (local)
                project.add(id, message.promptTokens, message.completionTokens,
                    message.totalTokens, message.elapsedMs);
            // Copied chats and branches retain the IDs of earlier replies.
            if (id.length && id in all.seen) continue;
            all.add(id, message.promptTokens, message.completionTokens,
                message.totalTokens, message.elapsedMs);
            if (stampKey(message.timestamp).startsWith(month))
            {
                const label = message.usageProvider;
                providers[label.length ? label : "Unattributed"] += message.totalTokens;
            }
        }
    }
    string[] lines = [here.line("This chat"), project.line("This project"), all.line("All chats"),
        "", "This month by provider"];
    if (!providers.length) lines ~= "No recorded usage this month.";
    foreach (provider; providers.keys.sort)
        lines ~= provider ~ "    " ~ grouped(providers[provider]) ~ " tokens";
    lines ~= "";
    lines ~= grouped(all.replies) ~ (all.replies == 1 ? " reply" : " replies") ~
        " with recorded usage. Shared branch history counts once.";
    lines ~= "Includes imported usage. Your provider determines actual charges.";
    return lines.join("\n");
}
