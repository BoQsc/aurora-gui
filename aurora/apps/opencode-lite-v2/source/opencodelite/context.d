module opencodelite.context;

import aurorahost.text_preview : previewText, utf8Prefix, utf8Suffix;
import opencodelite.attachments : attachedContent;
import opencodelite.store : Attachment, PlanItem, encodeRecords, decodeRecords;
import opencodelite.settings : LiteSettings, isCommandCodeBaseUrl, isOpenCodeBaseUrl;
import std.algorithm.comparison : max, min;
import std.conv : to;
import std.exception : enforce;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : indexOf, join, replace, strip, toLower;

struct ChatMessage
{
    string role;
    string content;
    string reasoning;
    string toolCallsJson;
    string toolCallId;
    Attachment[] attachments;
}

struct TurnContext
{
    string goal;
    PlanItem[] plan;
    int limit;
    int compactFrom;
    string reminder;
}

string encodeHistory(ChatMessage[] messages)
{
    JSONValue[] records;
    foreach (ref message; messages)
    {
        JSONValue item;
        item["role"] = message.role;
        item["content"] = message.content;
        if (message.reasoning.length) item["reasoning"] = message.reasoning;
        if (message.toolCallsJson.length) item["toolCallsJson"] = message.toolCallsJson;
        if (message.toolCallId.length) item["toolCallId"] = message.toolCallId;
        if (message.attachments.length) item["attachments"] = encodeRecords(message.attachments);
        records ~= item;
    }
    return JSONValue(records).toString();
}

ChatMessage[] decodeHistory(string json)
{
    if (!json.length) return null;
    ChatMessage[] history;
    try
    {
        auto document = parseJSON(json);
        if (document.type != JSONType.array) return null;
        foreach (item; document.array)
        {
            if (item.type != JSONType.object) continue;
            ChatMessage message;
            static foreach (key; ["role", "content", "reasoning", "toolCallsJson", "toolCallId"])
                if (auto field = key in item.object)
                    if (field.type == JSONType.string) __traits(getMember, message, key) = field.str;
            if (message.toolCallsJson == "[]") message.toolCallsJson = "";
            message.attachments = decodeRecords!Attachment(item, "attachments");
            if (message.role.length) history ~= message;
        }
    }
    catch (Exception) return null;
    return history;
}

string planText(in PlanItem[] plan)
{
    string[] lines;
    foreach (ref item; plan)
        lines ~= (item.status == "completed" ? "[x] " :
            item.status == "in_progress" ? "[>] " : "[ ] ") ~ item.step;
    return lines.join("\n");
}

PlanItem[] parsePlan(JSONValue args)
{
    auto entries = decodeRecords!PlanItem(args, "plan");
    enforce(entries.length && entries.length <= 16, "Supply one to sixteen plan steps.");
    bool working;
    foreach (ref entry; entries)
    {
        entry.step = entry.step.strip;
        enforce(entry.step.length && entry.step.length <= 500 && entry.step.indexOf('\n') < 0,
            "Each step must be one short line.");
        if (entry.status == "in_progress")
        {
            enforce(!working, "Only one step can be in progress.");
            working = true;
        }
        else enforce(entry.status == "pending" || entry.status == "completed",
            "Use pending, in_progress or completed.");
    }
    return entries;
}

string recall(in ChatMessage[] history, string query, string role = "", int limit = 8)
{
    import std.algorithm.comparison : clamp;
    import std.string : CaseSensitive;
    const needle = query.strip;
    enforce(!role.length || role == "user" || role == "assistant", "Use user or assistant for role.");
    limit = clamp(limit, 1, 16);
    string[] found;
    if (history.length)
        foreach_reverse (ref message; history[0 .. $ - 1])
        {
            if (message.role != "user" && message.role != "assistant") continue;
            if (role.length && message.role != role || !message.content.strip.length) continue;
            const at = needle.length ? message.content.indexOf(needle, CaseSensitive.no) : 0;
            if (at < 0) continue;
            const start = at - utf8Suffix(message.content[0 .. at], 160).length;
            found ~= message.role ~ " · " ~ (start ? "…" : "") ~ previewText(message.content[start .. $], 600);
            if (found.length == limit) break;
        }
    return found.length ? found.join("\n") : "No matching messages in this chat.";
}

private size_t messageCost(in ChatMessage message, bool includeReasoning, bool images)
{
    size_t size = 28 + message.content.length + message.toolCallsJson.length + message.toolCallId.length;
    if (includeReasoning) size += message.reasoning.length;
    foreach (ref file; message.attachments)
    {
        size += file.name.length + 52;
        if (file.mime == "text/plain" && file.bytes > 0) size += file.bytes;
        else if (images) size += 3000;
    }
    return size;
}

private string abbreviated(string text, size_t limit)
{
    if (text.length <= limit) return text;
    enum marker = "\n[...]\n";
    if (limit <= marker.length) return utf8Prefix(text, limit);
    const half = (limit - marker.length) / 2;
    return utf8Prefix(text, half) ~ marker ~ utf8Suffix(text, half);
}

struct Projection
{
    JSONValue[] messages;
    int first;
    bool compacted;
}

/// Leave saved messages untouched. Trim old turns as units, and keep tool
/// calls with their results. For a very long *current* turn, retain its
/// original user request plus the most recent complete tool batches.
Projection projectHistory(in ChatMessage[] history, in LiteSettings settings,
    in TurnContext context, string instructions)
{
    Projection result;
    if (!history.length) return result;
    size_t lastUser = history.length - 1;
    while (lastUser && history[lastUser].role != "user") --lastUser;
    const replay = isCommandCodeBaseUrl(settings.baseUrl) || isOpenCodeBaseUrl(settings.baseUrl) ||
        settings.model.toLower.indexOf("deepseek") >= 0;
    // Byte estimates are deliberately conservative. Prefer the actual context
    // length reported by the provider over a guessed model catalog.
    const size_t budget = context.limit > 0 ?
        max(1024L, min(1_500_000L, context.limit * 2L - 4096L)) : 192_000;
    if (context.goal.length) instructions ~= "\nGoal for this conversation: " ~ context.goal;
    if (context.reminder.length) instructions ~= "\n[Request reminder: chat]\n" ~ context.reminder;
    size_t latestBatch = history.length;
    while (latestBatch > lastUser && history[latestBatch - 1].role == "tool") --latestBatch;
    size_t costOf(size_t index)
    {
        return messageCost(history[index], replay, index == lastUser || index >= latestBatch);
    }
    size_t used = costOf(lastUser) + instructions.length;
    enforce(used <= budget, "This message exceeds the context budget. Shorten it or remove a file.");
    const floor = min(lastUser, cast(size_t) max(0, context.compactFrom));
    size_t first = history.length;
    while (first > floor)
    {
        size_t start = first - 1;
        while (start && history[start].role == "tool") --start;
        if (start < floor) break;
        size_t cost;
        foreach (i; start .. first)
            if (i != lastUser) cost += costOf(i);
        if (cost + used > budget) break;
        used += cost;
        first = start;
    }
    // When trimming a past exchange, do not start mid-way through it.
    while (first < lastUser && history[first].role != "user") used -= costOf(first++);
    result.first = cast(int) min(first, lastUser);
    result.compacted = first > 0;
    size_t toolAllowance = size_t.max;
    if (first == history.length && latestBatch < history.length)
    {
        // Keep the entire last call envelope, including every result id.
        // Only result text may be shortened, never function arguments.
        enforce(latestBatch > lastUser + 1 && history[latestBatch - 1].toolCallsJson.length,
            "The saved tool results do not have a matching request.");
        first = latestBatch - 1;
        size_t overhead = costOf(first);
        foreach (i; latestBatch .. history.length)
            overhead += costOf(i) - history[i].content.length;
        const count = history.length - latestBatch;
        enforce(used + overhead + 64 * count <= budget,
            "Latest tool call exceeds the context budget. Try a smaller operation.");
        toolAllowance = (budget - used - overhead) / count;
        used = budget;
    }
    if (instructions.length)
    {
        JSONValue system;
        system["role"] = "system";
        system["content"] = instructions.strip;
        result.messages ~= system;
    }

    // Prior requests and an assistant-generated checklist are context, not
    // system instructions. Normally the checklist is already in a tool result.
    if (result.compacted && used + 160 < budget)
    {
        string summary;
        if (context.plan.length) summary = "Previous checklist:\n" ~ planText(context.plan) ~ "\n";
        string[] lines;
        foreach_reverse (ref older; history[0 .. min(first, lastUser)])
        {
            if (older.role != "user") continue;
            lines = [previewText(older.content, 220)] ~ lines;
            if (lines.length == 5) break;
        }
        if (lines.length) summary ~= "Earlier requests:\n" ~ lines.join("\n");
        if (summary.length)
        {
            JSONValue recap;
            recap["role"] = "user";
            recap["content"] = "Earlier conversation for context only (history shortened):\n" ~
                abbreviated(summary, min(4096, budget - used - 100));
            result.messages ~= recap;
        }
    }
    Attachment[] toolImages;
    foreach (i, ref message; history)
    {
        if (i < first && i != lastUser) continue;
        JSONValue item;
        item["role"] = message.role;
        if (message.role == "tool" && message.attachments.length && i >= latestBatch)
        {
            item["content"] = abbreviated(message.content, toolAllowance);
            foreach (ref file; message.attachments)
                toolImages ~= Attachment(file.id, file.name, file.mime, file.bytes);
        }
        else if (message.attachments.length && message.role == "user")
            item["content"] = attachedContent(message.content, message.attachments, i >= lastUser);
        else item["content"] = message.role == "tool" ?
            abbreviated(message.content, toolAllowance) : message.content;
        if (message.toolCallId.length) item["tool_call_id"] = message.toolCallId;
        if (message.toolCallsJson.length && message.toolCallsJson != "[]")
            item["tool_calls"] = parseJSON(message.toolCallsJson);
        if (replay && message.role == "assistant" &&
            (message.reasoning.length || message.toolCallsJson.length))
            item["reasoning_content"] = message.reasoning;
        result.messages ~= item;
        // Image parts are valid on user messages. Never interrupt the
        // sequence of tool results that satisfies an assistant tool call.
        if (toolImages.length && i + 1 == history.length)
        {
            JSONValue images;
            images["role"] = "user";
            images["content"] = attachedContent("Requested workspace images:", toolImages, true);
            result.messages ~= images;
        }
    }
    return result;
}
