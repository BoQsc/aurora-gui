module opencodelite.transfer;

import aurorahost.atomic_file : publishFile;
import aurorahost.text_preview : previewText, utf8Prefix;
import opencodelite.messages : parseTranscript;
import opencodelite.settings : defaultSettingsPath;
import opencodelite.store : LiteMessage, LiteSession, ToolActivity, makeMessage, makeSession;
import std.algorithm.comparison : min;
import std.conv : to;
import std.exception : enforce;
import std.file : exists, getSize, isDir, mkdirRecurse, readText;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : baseName, buildPath, dirName, extension, stripExtension;
import std.process : environment;
import std.string : indexOf, join, replace, splitLines, startsWith, strip, toLower;

string proThreadsFolder()
{
    import opencodelite.projects : proDirectory;
    const selected = proDirectory();
    if (selected.length && isDir(selected) && exists(buildPath(selected, "threads")))
        return buildPath(selected, "threads");
    if (environment.get("AURORA_LITE_STATE_DIR", "").length) return "";
    const data = environment.get("APPDATA", "");
    if (data.length)
    {
        const pro = buildPath(data, "Aurora OpenCode");
        foreach (dir; [buildPath(pro, "threads"), buildPath(pro, "Aurora OpenCode", "threads")])
            if (exists(dir) && isDir(dir)) return dir;
    }
    return "";
}

private string value(in JSONValue row, string key)
{
    if (row.type == JSONType.object)
        if (auto v = key in row.object)
            if (v.type == JSONType.string) return v.str;
    return "";
}

private int number(in JSONValue row, string key)
{
    if (auto v = key in row.object)
        if (v.type == JSONType.integer && v.integer > 0) return cast(int) min(int.max, v.integer);
    return 0;
}

private bool flag(in JSONValue row, string key)
{
    if (auto v = key in row.object) return v.type == JSONType.true_;
    return false;
}

// Only visible dialogue goes into future requests. Imported tool output
// stays in the local, expandable history. Never inherit provider credentials,
// prompts, pending work, tool permissions, paths or executable tool calls.
private void readConversation(ref LiteSession session, in JSONValue document)
{
    auto rows = document.type == JSONType.object ? "messages" in document.object : &document;
    if (rows is null || rows.type != JSONType.array) return;
    if (auto title = value(document, "title").strip)
        if (title.length) session.name = previewText(title, 100);
    foreach (ref row; rows.array) appendRecord(session, row, true);
    trimEmptyTail(session);
}

private void appendRecord(ref LiteSession session, in JSONValue row, bool details)
{
    if (row.type != JSONType.object || flag(row, "internal")) return;
    const role = value(row, "role");
    auto text = value(row, "content");
    if (role == "tool")
    {
        if (!session.messages.length || session.messages[$ - 1].role != "assistant") return;
        const name = value(row, "toolName");
        const label = name.length ? previewText(name, 60) : "Tool result";
        auto activity = ToolActivity(label.idup, label.idup,
            details ? utf8Prefix(value(row, "toolDiff"), 8000).idup : "",
            details ? utf8Prefix(text, 4000).idup : "", number(row, "toolElapsedMs"), flag(row, "failed"));
        session.messages[$ - 1].activity ~= activity;
        return;
    }
    if (role != "user" && role != "assistant") return;
    if (auto body = "content" in row.object)
        if (body.type == JSONType.array)
            foreach (ref part; body.array)
                if (value(part, "type") == "text") text ~= value(part, "text") ~ "\n";
    if (!text.strip.length && (role != "assistant" ||
        !("toolCalls" in row.object || "tool_calls" in row.object))) return;
    // A series of tool-only assistant records belongs to the answer
    // that follows. Avoid filling the rail with empty assistant rows.
    if (role != "assistant" || !session.messages.length ||
        session.messages[$ - 1].role != "assistant" || session.messages[$ - 1].content.length)
        session.messages ~= makeMessage(role, "");
    ref message = session.messages[$ - 1];
    message.content = text.idup;
    const time = value(row, "time").length ? value(row, "time") : value(row, "timestamp");
    import std.datetime : SysTime;
    const created = number(row, "createdAt");
    if (created) message.timestamp = SysTime.fromUnixTime(created).toString();
    else if (time.length) message.timestamp = previewText(time, 48).idup;
    const total = number(row, "totalTokens");
    if (total)
    {
        message.usageProvider = "Imported";
        message.contextTokens = total;
        message.promptTokens = cast(int) min(int.max, cast(long) message.promptTokens + number(row, "promptTokens"));
        message.completionTokens = cast(int) min(int.max, cast(long) message.completionTokens + number(row, "completionTokens"));
        message.totalTokens = cast(int) min(int.max, cast(long) message.totalTokens + total);
    }
    message.elapsedMs = number(row, "elapsedMs");
    if (!message.elapsedMs) message.elapsedMs = min(86400, number(row, "workedSeconds")) * 1000;
}

private void trimEmptyTail(ref LiteSession session)
{
    while (session.messages.length && !session.messages[$ - 1].content.strip.length &&
        !session.messages[$ - 1].activity.length) --session.messages.length;
}

/// A linked copy is requested explicitly. Recheck the index at that point so
/// a branch selected in Pro since the last rail refresh takes precedence.
/// Drafts and checklist text never go into the title cache.
LiteSession copyProThread(string root, string id, string project)
{
    import aurorahost.atomic_file : readPublishedText;
    import opencodelite.links : threadId;
    import opencodelite.snapshot : activeRows, snapshotRows, textField, visibleRecord;
    import opencodelite.messages : PlanItem;

    string readRevision(string file)
    {
        enforce(getSize(file) <= 128 * 1024 * 1024, "Pro file exceeds 128 MiB.");
        auto data = readPublishedText(file);
        return data.startsWith("\uFEFF") ? data[3 .. $] : data;
    }

    enforce(threadId(id) && project.length, "Invalid thread");
    auto session = makeSession();
    string leaf;
    bool found;
    foreach (record; snapshotRows(readRevision(buildPath(root, "threads.index.json")), "sessions"))
    {
        if (textField(record, "id") != id) continue;
        const header = parseJSON(record);
        enforce(value(header, "project") == project && !flag(header, "archived"), "Pro thread moved");
        leaf = value(header, "activeLeaf");
        const draft = value(header, "draft");
        if (draft.length <= 96_000) session.draft = draft.idup;
        if (auto steps = "taskSteps" in header.object)
            if (steps.type == JSONType.array && steps.array.length <= 16)
                foreach (ref step; steps.array)
                {
                    const status = value(step, "status");
                    const text = value(step, "text").strip;
                    if (!text.length || text.length > 500 || text.indexOf('\n') >= 0) continue;
                    if (status == "in_progress" || status == "pending" || status == "completed")
                        session.plan ~= PlanItem(text.idup, status.idup);
                }
        found = true;
        break;
    }
    enforce(found, "Pro thread no longer available");
    const file = buildPath(root, "threads", id ~ ".json");
    auto rows = activeRows(snapshotRows(readRevision(file), "messages"), leaf);
    foreach (i, row; rows)
    {
        // Keep all visible dialogue and the tool list. Bound diagnostic
        // text for very long histories. The original always stays in Pro.
        const details = rows.length <= 2_048 || rows.length - i <= 256;
        appendRecord(session, visibleRecord(row, details), details);
    }
    trimEmptyTail(session);
    session.prepareForSave();
    return session;
}

private void readMarkdown(ref LiteSession session, string source)
{
    string role, body, fence;
    void flush()
    {
        if (body.strip.length) session.messages ~= makeMessage(role.length ? role : "assistant", body.strip);
        body = "";
    }
    foreach (line; source.splitLines)
    {
        const header = line.strip;
        if (!fence.length && (header.startsWith("~~~") || header.startsWith("```")))
            fence = header[0 .. 3];
        else if (fence.length && header.startsWith(fence)) fence = "";
        else if (!fence.length && (header == "## You" || header == "You:" ||
            header == "## Aurora" || header == "## Assistant" || header == "Assistant:"))
        {
            flush();
            role = header == "## You" || header == "You:" ? "user" : "assistant";
            continue;
        }
        body ~= line ~ "\n";
    }
    if (!role.length && (source.indexOf("] You:") >= 0 || source.indexOf("] Assistant:") >= 0))
    {
        foreach (message; parseTranscript(source))
            if (message.role == "user" || message.role == "assistant")
                session.messages ~= makeMessage(message.role, message.body);
        return;
    }
    flush();
}

LiteSession importConversation(string path)
{
    enforce(getSize(path) <= 32 * 1024 * 1024, "Choose a conversation under 32 MB.");
    auto session = makeSession(stripExtension(baseName(path)));
    auto source = readText(path);
    if (source.startsWith("\uFEFF")) source = source[3 .. $];
    if (extension(path).toLower == ".json") readConversation(session, parseJSON(source));
    else readMarkdown(session, source);
    return session;
}

string exportFolder()
{
    return buildPath(dirName(defaultSettingsPath()), "exports");
}

string exportConversation(in LiteSession session)
{
    const directory = exportFolder();
    if (!exists(directory)) mkdirRecurse(directory);
    const id = session.id;
    enforce(id.length && id == baseName(id) && id.indexOf(':') < 0 && id.indexOf('\0') < 0,
        "Invalid conversation identifier.");
    const path = buildPath(directory, "session-" ~ id ~ ".md");
    publishFile(path, conversationText(session), true);
    return path;
}

string conversationText(in LiteSession session)
{
    string[] parts;
    foreach (ref message; session.messages)
    {
        parts ~= message.role == "user" ? "## You" : "## Aurora";
        foreach (ref file; message.attachments) parts ~= "> Attached: " ~ file.name;
        if (message.content.length) parts ~= message.content;
        if (message.activity.length)
        {
            string[] labels;
            foreach (ref call; message.activity)
                labels ~= call.name ~ (call.failed ? " (failed)" : "");
            parts ~= "> Tools: " ~ labels.join(", ");
        }
        if (message.error.length) parts ~= "> Error: " ~ message.error;
    }
    return parts.length ? parts.join("\n\n") ~ "\n" : "";
}
