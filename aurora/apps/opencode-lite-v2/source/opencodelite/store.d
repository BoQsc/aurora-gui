module opencodelite.store;

import opencodelite.passage : Passage;
public import opencodelite.messages : Attachment, LiteMessage, PlanItem,
    QueuedPrompt, ToolActivity;
import opencodelite.messages : parseTranscript;
import opencodelite.settings : defaultSettingsPath, sameWorkspace;
import std.algorithm.sorting : sort;
import std.conv : to;
import std.datetime : Clock, SysTime;
import aurorahost.atomic_file : publishParts, readPublishedBytes, readPublishedText;
import std.utf : validate;
import aurorahost.text_preview : previewText, utf8Suffix;
import std.file : exists, mkdirRecurse;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : baseName, buildPath, dirName;
import std.string : CaseSensitive, indexOf, splitLines, startsWith, strip;

/// A named conversation. Sessions are the product's unit of history; they are
/// not fixed workspace slots.
struct LiteSession
{
    string id;
    string name;
    string createdAt;
    string updatedAt;
    string draft;
    string model;
    bool thinkingOn;
    bool thinkingSet;
    bool pinned;
    bool archived;
    string workspace;
    string proSource;
    string provider;
    string effort;
    string goal;
    string reminder;
    bool planOn;
    bool planReview;
    PlanItem[] plan;
    QueuedPrompt[] queue;
    Attachment[] attachments;
    int contextLimit;
    int compactFrom;

    private SavedMessage[] _saved;
    private string _historySource, _encodedHistory;
    private string _railPreview, _railTitle;

    // The JSON ranges borrow the current immutable input until selected.
    // Re-saving a dormant chat copies both ranges verbatim.
    private string _messageJson;
    private LiteMessage[] _messages;
    private string _history;
    private bool _wasStreaming, _historyRead;

    @property bool hasMessages() const
    {
        return _messageJson.length ? _messageJson != "[]" : _messages.length != 0;
    }

    @property bool interrupted() const
    {
        return _messageJson.length ? _wasStreaming :
            _messages.length != 0 && _messages[$ - 1].status == "streaming";
    }

    @property ref LiteMessage[] messages()
    {
        if (_messageJson.length)
        {
            _messages = decodeMessages(_messageJson);
            _messageJson = null;
            _railPreview = _railTitle = null;
        }
        return _messages;
    }

    /// Prime a large import on its worker. saveStore rechecks each value and
    /// can immediately reuse its encoding without blocking the UI on JSON.
    void prepareForSave()
    {
        _saved.length = messages.length;
        foreach (i, ref message; messages) _saved[i].encode(message);
    }

    @property const(LiteMessage)[] messages() const
    {
        return _messageJson.length ? decodeMessages(_messageJson) : _messages;
    }

    @property ref string providerHistory()
    {
        if (!_historyRead && _encodedHistory.length)
        {
            _history = parseJSON(_encodedHistory).str;
            _historySource = _history;
        }
        _historyRead = true;
        return _history;
    }

    @property void providerHistory(string value)
    {
        if (!_historyRead) _encodedHistory = null;
        _historyRead = true;
        _history = value;
    }
}

struct SessionStore
{
    string activeId;
    LiteSession[] sessions;
    string search;
    bool projectOnly;
    bool archiveView;
    Passage highlight;
}

string sessionsPath()
{
    return buildPath(dirName(defaultSettingsPath()), "sessions.json");
}

/// System timestamps use English month names. Lexical order would put
/// November after December and February after April.
string stampKey(string stamp)
{
    if (stamp.length < 11 || stamp[4] != '-' || stamp[8] != '-') return stamp;
    enum months = "JanFebMarAprMayJunJulAugSepOctNovDec";
    enum numbers = "010203040506070809101112";
    auto i = months.indexOf(stamp[5 .. 8]);
    if (i < 0 || i % 3) return stamp;
    i = i / 3 * 2;
    return stamp[0 .. 5] ~ numbers[i .. i + 2] ~ stamp[8 .. $];
}

string dayLabel(string stamp, string today, string yesterday)
{
    const key = stampKey(stamp);
    if (key.length < 10 || key[4] != '-' || key[7] != '-') return "Recent";
    const day = key[0 .. 10];
    if (day == today) return "Today";
    if (day == yesterday) return "Yesterday";
    enum months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
        "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
    const month = (day[5] - '0') * 10 + day[6] - '0';
    if (month < 1 || month > 12) return day;
    return months[month - 1] ~ " " ~ day[day[8] == '0' ? 9 : 8 .. 10] ~
        (day[0 .. 4] == today[0 .. 4] ? "" : ", " ~ day[0 .. 4]);
}

private string nowStamp()
{
    return Clock.currTime().toString();
}

string newId(string prefix)
{
    static long sequence;
    ++sequence;
    return prefix ~ "-" ~ to!string(Clock.currTime.stdTime) ~ "-" ~
        to!string(sequence);
}

LiteSession makeSession(string name = "")
{
    LiteSession session;
    session.id = newId("session");
    session.name = name.length > 0 ? name : "New chat";
    session.createdAt = nowStamp();
    session.updatedAt = session.createdAt;
    return session;
}

LiteMessage makeMessage(string role, string content, string status = "done")
{
    LiteMessage message;
    message.id = newId("message");
    message.role = role;
    message.timestamp = nowStamp();
    message.content = content;
    message.status = status;
    return message;
}

LiteSession duplicateChat(LiteSession source)
{
    const fresh = makeSession(sessionTitle(source) ~ " copy");
    source.name = fresh.name;
    source.id = fresh.id;
    source.createdAt = source.updatedAt = fresh.createdAt;
    source.archived = source.pinned = false;
    source.proSource = "";
    source.queue = null;
    source.messages = source.messages.dup;
    source._saved = source._saved.dup;
    if (source.messages.length && source.messages[$ - 1].status == "streaming")
        source.messages[$ - 1].status = "stopped";
    return source;
}

int sessionIndex(const ref SessionStore store, string id)
{
    foreach (index, session; store.sessions)
        if (session.id == id)
            return cast(int) index;
    return -1;
}

int activeIndex(const ref SessionStore store)
{
    int index = sessionIndex(store, store.activeId);
    return index >= 0 ? index : (store.sessions.length > 0 ? 0 : -1);
}

LiteSession* activeSession(ref SessionStore store)
{
    const index = activeIndex(store);
    return index >= 0 ? &store.sessions[cast(size_t) index] : null;
}

bool includesChat(const ref SessionStore store, const ref LiteSession session)
{
    // Search includes archived hits with an explicit label.
    if (!store.search.length && session.archived != store.archiveView) return false;
    if (store.archiveView && !session.archived) return false;
    if (!store.projectOnly) return true;
    const active = activeIndex(store);
    return active < 0 || sameWorkspace(store.sessions[active].workspace, session.workspace);
}

/// Removing the last chat in a filtered project leaves a blank chat there.
/// A rail action must not silently switch to a different project.
void removeChat(ref SessionStore store, size_t index)
{
    if (index >= store.sessions.length) return;
    auto removed = store.sessions[index];
    store.sessions = store.sessions[0 .. index] ~ store.sessions[index + 1 .. $];
    if (sessionIndex(store, store.activeId) >= 0) return;
    foreach (ref remaining; store.sessions)
        if (!store.projectOnly || sameWorkspace(remaining.workspace, removed.workspace))
        {
            store.activeId = remaining.id;
            return;
        }
    auto blank = makeSession();
    blank.workspace = removed.workspace;
    blank.provider = removed.provider;
    blank.planOn = removed.planOn;
    store.sessions ~= blank;
    store.activeId = blank.id;
}

string sessionTitle(const ref LiteSession session)
{
    if (session.name.length > 0 && session.name != "New chat")
        return session.name;
    if (session._railTitle.length) return session._railTitle;
    foreach (message; session.messages)
    {
        if (message.role != "user")
            continue;
        foreach (line; message.content.splitLines)
        {
            const text = line.strip;
            if (text.length == 0)
                continue;
            return previewText(text, 42);
        }
    }
    return session.name.length > 0 ? session.name : "New chat";
}

string sessionPreview(const ref LiteSession session)
{
    if (session._railPreview.length) return session._railPreview;
    if (session.queue.length)
        return "Queued · " ~ previewText(session.queue[0].text, 56);
    if (session.draft.strip.length)
        return "Draft · " ~ previewText(session.draft.strip.splitLines[0], 72);
    string statusPrefix;
    if (session.messages.length > 0)
    {
        const last = session.messages[session.messages.length - 1];
        if (last.status == "streaming")
            statusPrefix = "Working · ";
        else if (last.status == "failed")
            statusPrefix = "Failed · ";
        else if (last.status == "stopped")
            statusPrefix = "Stopped · ";
    }
    for (size_t index = session.messages.length; index-- > 0;)
    {
        const message = session.messages[index];
        foreach (line; message.content.splitLines)
        {
            auto text = line.strip;
            if (text.startsWith("```")) continue;
            if (text.startsWith("#"))
            {
                const title = text.strip("#");
                if (title.startsWith(" ")) text = title.strip;
            }
            if (!text.length) continue;
            return statusPrefix ~ (message.role == "user" ? "You: " : "") ~
                previewText(text, 72);
        }
    }
    return statusPrefix.length > 0
        ? statusPrefix ~ "No messages yet" : "No messages yet";
}

// Read searchable strings from Lite's packed message array. The arrays also
// contain large command results and reasoning. Skip their quoted values, and
// leave decoding of escaped text to the ordinary JSON reader.
private string searchPacked(string data, scope string delegate(string, string) find)
{
    size_t i;
    int depth;
    string key, collection, best, content, file, tool;
    bool user;
    while (i < data.length)
    {
        const ch = data[i++];
        if (ch == '{') { ++depth; continue; }
        if (ch == '}')
        {
            if (--depth == 0)
            {
                if (auto snippet = find(content, user ? "You · " : "")) best = snippet;
                else if (file.length) best = file;
                else if (tool.length) best = tool;
                user = false;
                content = file = tool = null;
            }
            continue;
        }
        if (ch == '[' && depth == 1) collection = key;
        if (ch != '"') continue;
        const start = i;
        while (true)
        {
            const end = data.indexOf('"', i);
            if (end < 0) throw new Exception("Incomplete message text");
            i = end + 1;
            size_t slash = end;
            while (slash > start && data[slash - 1] == '\\') --slash;
            if ((end - slash) % 2 == 0) break;
        }
        const raw = data[start .. i - 1];
        while (i < data.length && data[i] <= ' ') ++i;
        if (i < data.length && data[i] == ':') { key = raw; continue; }
        const body = depth == 1 && key == "content";
        const attachment = depth == 2 && collection == "attachments" && key == "name";
        const label = depth == 2 && collection == "activity" && key == "label";
        if (depth == 1 && key == "role") user = raw == "user";
        if (!body && !attachment && !label) continue;
        const text = raw.indexOf('\\') < 0 ? raw :
            parseJSON(data[start - 1 .. start + raw.length + 1]).str;
        if (body) content = text;
        else if (attachment && !file.length) file = find(text, "File · ");
        else if (label && !tool.length) tool = find(text, "Tool · ");
    }
    return best;
}

/// Use the same search terms and snippets for the controller, reloadable
/// rail and embedded fallback. Match the original string so case conversion
/// never changes byte offsets into a UTF-8 message.
string searchSnippet(const ref LiteSession session, string query)
{
    if (!query.length) return null;
    string find(string value, string prefix = "")
    {
        const at = value.indexOf(query, CaseSensitive.no);
        if (at < 0) return null;
        const before = utf8Suffix(value[0 .. at], 18);
        const start = at - before.length;
        auto part = previewText(value[start .. $], 72);
        import std.string : replace;
        part = part.replace("\r", " ").replace("\n", " ").strip;
        return prefix ~ (start ? "…" : "") ~ part;
    }

    if (sessionTitle(session).indexOf(query, CaseSensitive.no) >= 0)
        return sessionPreview(session);
    if (auto match = find(session.goal, "Goal · ")) return match;
    if (auto match = find(session.reminder, "Reminder · ")) return match;
    if (auto match = find(session.draft, "Draft · ")) return match;
    foreach (ref file; session.attachments)
        if (auto match = find(file.name, "File · ")) return match;
    foreach (ref pending; session.queue)
    {
        if (auto match = find(pending.text, "Queued · ")) return match;
        foreach (ref file; pending.attachments)
            if (auto match = find(file.name, "File · ")) return match;
    }
    if (session._messageJson.length)
    {
        if (auto match = searchPacked(session._messageJson, &find)) return match;
    }
    else foreach_reverse (ref message; session.messages)
    {
        if (auto match = find(message.content, message.role == "user" ? "You · " : ""))
            return match;
        foreach (ref file; message.attachments)
            if (auto match = find(file.name, "File · ")) return match;
        foreach (ref tool; message.activity)
            if (auto match = find(tool.label, "Tool · ")) return match;
    }
    return find(baseName(session.workspace), "Project · ");
}

// Plain value records only. Omit empty fields, and tolerate old stores that
// predate a field. Each reader (including the rail's edit path) preserves it.
JSONValue encodeRecords(T)(T[] values)
{
    JSONValue[] records;
    foreach (ref value; values)
    {
        JSONValue record = JSONValue.init;
        static foreach (i; 0 .. T.tupleof.length)
        {{
            enum key = __traits(identifier, T.tupleof[i]);
            alias Field = typeof(value.tupleof[i]);
            static if (is(Field == Attachment[]))
            {
                if (value.tupleof[i].length)
                    record[key] = encodeRecords(value.tupleof[i]);
            }
            else record[key] = JSONValue(value.tupleof[i]);
        }}
        records ~= record;
    }
    return JSONValue(records);
}

T[] decodeRecords(T)(JSONValue parent, string name)
{
    T[] result;
    const records = name in parent.object;
    if (records is null || records.type != JSONType.array) return result;
    foreach (item; records.array)
    {
        if (item.type != JSONType.object) continue;
        T entry;
        static foreach (i; 0 .. T.tupleof.length)
        {{
            enum key = __traits(identifier, T.tupleof[i]);
            alias Field = typeof(entry.tupleof[i]);
            static if (is(Field == Attachment[]))
                entry.tupleof[i] = decodeRecords!Attachment(item, key);
            else if (auto value = key in item.object)
            {
                static if (is(Field == string))
                {
                    if (value.type == JSONType.string) entry.tupleof[i] = value.str;
                }
                else static if (is(Field == bool))
                {
                    if (value.type == JSONType.true_ || value.type == JSONType.false_)
                        entry.tupleof[i] = value.boolean;
                }
                else static if (is(Field == int))
                {
                    if (value.type == JSONType.integer) entry.tupleof[i] = cast(int) value.integer;
                }
                else static assert(0, "Unhandled record field");
            }
        }}
        result ~= entry;
    }
    return result;
}

// Keep one JSON string per stable turn. A stream changes its last record,
// while pinning, switching, typing and queue changes only touch metadata.
private struct SavedMessage
{
    LiteMessage value;
    string json;

    string encode(ref LiteMessage message)
    {
        if (json.length && value == message) return json;
        value = message;
        // The controller appends to these arrays and may update an item in
        // place. Never compare a live slice to itself when reusing JSON.
        value.activity = message.activity.dup;
        value.attachments = message.attachments.dup;
        json = encodeMessage(message).toString();
        return json;
    }
}

private JSONValue encodeMessage(ref LiteMessage message)
{
    JSONValue item;
    item["id"] = message.id;
    item["role"] = message.role;
    item["timestamp"] = message.timestamp;
    item["content"] = message.content;
    item["reasoning"] = message.reasoning;
    item["status"] = message.status;
    item["error"] = message.error;
    if (message.activity.length) item["activity"] = encodeRecords(message.activity);
    if (message.attachments.length) item["attachments"] = encodeRecords(message.attachments);
    if (message.historyStart >= 0) item["historyStart"] = message.historyStart;
    if (message.elapsedMs) item["elapsedMs"] = message.elapsedMs;
    if (message.compacted) item["compacted"] = true;
    if (message.totalTokens)
    {
        item["promptTokens"] = message.promptTokens;
        item["completionTokens"] = message.completionTokens;
        item["totalTokens"] = message.totalTokens;
        if (message.contextTokens && message.contextTokens != message.totalTokens)
            item["contextTokens"] = message.contextTokens;
        if (message.usageProvider.length) item["usageProvider"] = message.usageProvider;
    }
    return item;
}

private JSONValue metadata(ref LiteSession session)
{
    JSONValue encoded;
    encoded["id"] = session.id;
    encoded["name"] = session.name;
    encoded["createdAt"] = session.createdAt;
    encoded["updatedAt"] = session.updatedAt;
    if (session.proSource.length) encoded["proSource"] = session.proSource;
    encoded["draft"] = session.draft;
    encoded["model"] = session.model;
    encoded["thinkingOn"] = JSONValue(session.thinkingOn);
    encoded["thinkingSet"] = JSONValue(session.thinkingSet);
    encoded["pinned"] = JSONValue(session.pinned);
    encoded["archived"] = JSONValue(session.archived);
    // Older and imported entries may have a folder but no provider yet.
    // A save of the active chat must not orphan the unopened ones.
    if (session.workspace.length || session.provider.length)
        encoded["workspace"] = session.workspace;
    if (session.provider.length)
    {
        encoded["provider"] = session.provider;
        encoded["effort"] = session.effort;
        encoded["planOn"] = session.planOn;
    }
    if (session.goal.length) encoded["goal"] = session.goal;
    if (session.reminder.length) encoded["reminder"] = session.reminder;
    if (session.planReview) encoded["planReview"] = true;
    if (session.plan.length) encoded["plan"] = encodeRecords(session.plan);
    if (session.queue.length) encoded["queue"] = encodeRecords(session.queue);
    if (session.attachments.length) encoded["attachments"] = encodeRecords(session.attachments);
    if (session.contextLimit) encoded["contextLimit"] = session.contextLimit;
    if (session.compactFrom) encoded["compactFrom"] = session.compactFrom;
    encoded["railPreview"] = sessionPreview(session);
    if (session.interrupted) encoded["streaming"] = true;
    if (session.name == "New chat") encoded["railTitle"] = sessionTitle(session);
    return encoded;
}

// Still a single ordinary JSON document, atomically replaced. Put each
// large field on its own line so the two read-only views can skip fields
// they never display. Unopened payloads stay in the original UTF-8 buffer.
void saveStore(ref SessionStore store)
{
    const path = sessionsPath();
    const directory = dirName(path);
    if (!exists(directory)) mkdirRecurse(directory);
    JSONValue header;
    header["activeId"] = store.activeId;
    header["search"] = store.search;
    header["liteIndex"] = 1;
    if (store.projectOnly) header["projectOnly"] = true;
    if (store.archiveView) header["archiveView"] = true;
    if (store.highlight.message.length)
    {
        // The transcript DLL needs the destination, never the typed query.
        header["highlight"] = JSONValue([JSONValue(store.highlight.message),
            JSONValue(store.highlight.start), JSONValue(store.highlight.end)]);
    }
    const top = header.toString();
    string[] chunks = [top[0 .. $ - 1], ",\"sessions\":[\n"];
    foreach (i, ref session; store.sessions)
    {
        if (i) chunks ~= ",";
        const record = metadata(session).toString();
        chunks ~= record[0 .. $ - 1];
        chunks ~= "\n,\"messages\":";
        if (session._messageJson.length)
            chunks ~= session._messageJson;
        else
        {
            chunks ~= "[";
            session._saved.length = session.messages.length;
            foreach (j, ref message; session.messages)
            {
                if (j) chunks ~= ",";
                chunks ~= session._saved[j].encode(message);
            }
            chunks ~= "]";
        }
        chunks ~= "\n,\"providerHistory\":";
        if (!session._encodedHistory.length ||
            (session._historyRead && session._historySource != session._history))
        {
            session._historySource = session._history;
            session._encodedHistory = JSONValue(session._history).toString();
        }
        chunks ~= session._encodedHistory;
        chunks ~= "\n}";
    }
    chunks ~= "]}\n";
    publishParts(path, chunks);
}

enum StoreView { full, transcript, rail }

private LiteMessage[] decodeMessages(string data)
{
    LiteMessage[] messages;
    foreach (item; parseJSON(data).array)
        messages ~= messageFromJson(item);
    return messages;
}

/// Reader-side cache for the active transcript only. A draft, a Find jump
/// and a queue edit leave the body unchanged. On a stream only decode rows
/// whose serialized representation actually changed. Published rows are
/// immutable to the view, including their attachment and activity arrays.
struct TranscriptCache
{
    private string payload;
    private string[] records;
    private LiteMessage[] decoded;

    void read(ref LiteSession session)
    {
        import opencodelite.snapshot : objectRows;
        const data = session._messageJson;
        if (!data.length)
        {
            this = TranscriptCache.init;
            return;
        }
        if (payload != data)
        {
            // A slice into the original file would pin every other chat.
            const current = data.idup;
            auto next = objectRows(current);
            auto values = new LiteMessage[next.length];
            foreach (i, ref row; next)
                values[i] = i < records.length && records[i] == row ?
                    decoded[i] : messageFromJson(parseJSON(row));
            payload = current;
            records = next;
            decoded = values;
        }
        session._messages = decoded;
        session._messageJson = null;
    }
}

private struct ChatPayload
{
    string messages, history;
}

/// Fast path for Lite's own line-framed JSON only. Metadata, the message
/// array and the quoted provider history occupy three successive lines.
/// Reformatting with another JSON editor simply selects the general reader.
private string readIndex(string data, out ChatPayload[] payloads)
{
    import std.array : appender;
    import std.string : endsWith;
    auto rest = data;
    string takeLine()
    {
        const nl = rest.indexOf('\n');
        if (nl < 0) { rest = null; return null; }
        auto line = rest[0 .. nl];
        rest = rest[nl + 1 .. $];
        return line;
    }

    const top = takeLine();
    if (!top.endsWith(",\"sessions\":[") || top.indexOf("\"liteIndex\":1") < 0)
        return data;
    enum rows = ",\"messages\":";
    enum history = ",\"providerHistory\":";
    auto compact = appender!string();
    compact.put(top);
    ChatPayload[] bodies;
    while (rest.length)
    {
        const meta = takeLine();
        if (meta == "}]}" && !rest.length && bodies.length)
        {
            compact.put(meta);
            payloads = bodies;
            return compact.data;
        }
        if (!meta.startsWith(bodies.length ? "},{" : "{")) break;
        const messages = takeLine();
        const provider = takeLine();
        if (!messages.startsWith(rows ~ "[") || !messages.endsWith("]") ||
            !provider.startsWith(history ~ "\"") || !provider.endsWith("\"")) break;
        compact.put(meta);
        bodies ~= ChatPayload(messages[rows.length .. $], provider[history.length .. $]);
    }
    return data;
}

private LiteMessage messageFromJson(JSONValue value)
{
    LiteMessage message;
    if (value.type != JSONType.object)
        return message;
    if (auto field = "id" in value.object)
        if (field.type == JSONType.string) message.id = field.str;
    if (auto field = "role" in value.object)
        if (field.type == JSONType.string) message.role = field.str;
    if (auto field = "timestamp" in value.object)
        if (field.type == JSONType.string) message.timestamp = field.str;
    if (auto field = "content" in value.object)
        if (field.type == JSONType.string) message.content = field.str;
    if (auto field = "reasoning" in value.object)
        if (field.type == JSONType.string) message.reasoning = field.str;
    if (auto field = "status" in value.object)
        if (field.type == JSONType.string) message.status = field.str;
    if (auto field = "error" in value.object)
        if (field.type == JSONType.string) message.error = field.str;
    message.activity = decodeRecords!ToolActivity(value, "activity");
    message.attachments = decodeRecords!Attachment(value, "attachments");
    if (auto field = "usageProvider" in value.object)
        if (field.type == JSONType.string) message.usageProvider = field.str;
    static foreach (key; ["promptTokens", "completionTokens", "totalTokens", "contextTokens", "elapsedMs", "historyStart"])
        if (auto field = key in value.object)
            if (field.type == JSONType.integer && field.integer >= 0 && field.integer <= int.max)
                __traits(getMember, message, key) = cast(int) field.integer;
    if (auto field = "compacted" in value.object)
        message.compacted = field.type == JSONType.true_;
    if (message.role.length == 0)
        message.role = "assistant";
    if (message.status.length == 0)
        message.status = "done";
    return message;
}

private LiteSession sessionFromJson(JSONValue value, ChatPayload payload)
{
    LiteSession session;
    if (value.type != JSONType.object)
        return session;
    if (auto field = "id" in value.object)
        if (field.type == JSONType.string) session.id = field.str;
    if (auto field = "name" in value.object)
        if (field.type == JSONType.string) session.name = field.str;
    if (auto field = "createdAt" in value.object)
        if (field.type == JSONType.string) session.createdAt = field.str;
    if (auto field = "updatedAt" in value.object)
        if (field.type == JSONType.string) session.updatedAt = field.str;
    if (auto field = "proSource" in value.object)
        if (field.type == JSONType.string) session.proSource = field.str;
    if (auto field = "draft" in value.object)
        if (field.type == JSONType.string) session.draft = field.str;
    if (auto field = "model" in value.object)
        if (field.type == JSONType.string) session.model = field.str;
    if (auto field = "thinkingOn" in value.object)
        if (field.type == JSONType.true_ || field.type == JSONType.false_)
        {
            session.thinkingOn = field.boolean;
            session.thinkingSet = true;
        }
    if (auto field = "thinkingSet" in value.object)
        if (field.type == JSONType.true_ || field.type == JSONType.false_)
            session.thinkingSet = field.boolean;
    if (auto field = "pinned" in value.object)
        if (field.type == JSONType.true_ || field.type == JSONType.false_)
            session.pinned = field.boolean;
    if (auto field = "archived" in value.object)
        if (field.type == JSONType.true_ || field.type == JSONType.false_)
            session.archived = field.boolean;
    if (auto field = "messages" in value.object)
        if (field.type == JSONType.array)
            foreach (item; field.array)
                session.messages ~= messageFromJson(item);
    if (payload.messages.length)
    {
        session._messageJson = payload.messages;
        session._encodedHistory = payload.history;
        if (auto field = "streaming" in value.object)
            session._wasStreaming = field.type == JSONType.true_;
        if (auto field = "railPreview" in value.object)
            if (field.type == JSONType.string) session._railPreview = field.str;
        if (auto field = "railTitle" in value.object)
            if (field.type == JSONType.string) session._railTitle = field.str;
    }
    if (auto field = "providerHistory" in value.object)
        if (field.type == JSONType.string)
            session.providerHistory = field.str;
    static foreach (key; ["workspace", "provider", "effort", "goal", "reminder"])
        if (auto field = key in value.object)
            if (field.type == JSONType.string) __traits(getMember, session, key) = field.str;
    static foreach (key; ["planOn", "planReview"])
        if (auto field = key in value.object)
            __traits(getMember, session, key) = field.type == JSONType.true_;
    static foreach (key; ["contextLimit", "compactFrom"])
        if (auto field = key in value.object)
            if (field.type == JSONType.integer && field.integer > 0 && field.integer <= int.max)
                __traits(getMember, session, key) = cast(int) field.integer;
    session.plan = decodeRecords!PlanItem(value, "plan");
    session.queue = decodeRecords!QueuedPrompt(value, "queue");
    session.attachments = decodeRecords!Attachment(value, "attachments");
    if (session.id.length == 0)
        session.id = newId("session");
    if (session.name.length == 0)
        session.name = "New chat";
    return session;
}

private void migrateLegacy(ref SessionStore store)
{
    // The previous Lite builds stored three transcript strings in
    // workspace.json. Import them once so an existing user keeps their history
    // instead of starting over with an empty session list.
    const path = buildPath(dirName(defaultSettingsPath()), "workspace.json");
    if (!exists(path))
        return;
    try
    {
        const document = parseJSON(readPublishedText(path));
        if (auto rows = "slots" in document.object)
            if (rows.type == JSONType.array)
            {
                string[] names;
                if (auto storedNames = "names" in document.object)
                    if (storedNames.type == JSONType.array)
                        foreach (name; storedNames.array)
                            if (name.type == JSONType.string)
                                names ~= name.str;
                size_t index;
                foreach (row; rows.array)
                {
                    if (row.type != JSONType.object)
                        continue;
                    string transcript;
                    if (auto text = "transcript" in row.object)
                        if (text.type == JSONType.string)
                            transcript = text.str;
                    if (transcript.strip.length == 0 ||
                        transcript.strip == "New session.")
                    {
                        ++index;
                        continue;
                    }
                    auto session = makeSession(index < names.length
                        ? names[index] : "");
                    auto parsed = parseTranscript(transcript);
                    foreach (message; parsed)
                    {
                        auto record = makeMessage(
                            message.role == "user" ? "user" : "assistant",
                            message.body);
                        if (message.timestamp.length > 0)
                            record.timestamp = message.timestamp;
                        session.messages ~= record;
                    }
                    if (session.messages.length > 0)
                        store.sessions ~= session;
                    ++index;
                }
            }
    }
    catch (Exception)
    {
    }
}

SessionStore loadStore(bool strict = false, StoreView view = StoreView.full)
{
    SessionStore store;
    const path = sessionsPath();
    if (exists(path))
    {
        try
        {
            auto data = cast(string) readPublishedBytes(path);
            ChatPayload[] payloads;
            const index = readIndex(data, payloads);
            validate(view == StoreView.full ? data : index);
            const document = parseJSON(index);
            if (strict && (document.type != JSONType.object ||
                ("sessions" in document.object) is null ||
                document["sessions"].type != JSONType.array))
                throw new Exception("Invalid session store");
            if (auto active = "activeId" in document.object)
                if (active.type == JSONType.string)
                    store.activeId = active.str;
            if (auto search = "search" in document.object)
                if (search.type == JSONType.string)
                    store.search = search.str;
            if (auto only = "projectOnly" in document.object)
                store.projectOnly = only.type == JSONType.true_;
            if (auto archive = "archiveView" in document.object)
                store.archiveView = archive.type == JSONType.true_;
            if (auto mark = "highlight" in document.object)
                if (mark.type == JSONType.array && mark.array.length == 3 &&
                    mark.array[0].type == JSONType.string && mark.array[1].type == JSONType.integer &&
                    mark.array[2].type == JSONType.integer && mark.array[1].integer >= 0 &&
                    mark.array[2].integer > mark.array[1].integer && mark.array[2].integer <= int.max)
                    store.highlight = Passage(mark.array[0].str, cast(size_t) mark.array[1].integer,
                        cast(size_t) mark.array[2].integer);
            if (auto sessions = "sessions" in document.object)
                if (sessions.type == JSONType.array)
                    foreach (i, item; sessions.array)
                    {
                        if (payloads.length && payloads.length != sessions.array.length)
                            throw new Exception("Invalid session index");
                        auto session = sessionFromJson(item, payloads.length ?
                            payloads[i] : ChatPayload.init);
                        if (session.hasMessages ||
                            session.name.length > 0)
                            store.sessions ~= session;
                    }
        }
        catch (Exception error)
        {
            if (strict)
                throw error;
            store = SessionStore.init;
        }
    }
    else
    {
        if (strict)
            throw new Exception("Missing session store");
        migrateLegacy(store);
    }
    if (store.sessions.length == 0)
        store.sessions ~= makeSession("New chat");
    if (sessionIndex(store, store.activeId) < 0)
        store.activeId = store.sessions[0].id;
    import std.algorithm.sorting : schwartzSort;
    schwartzSort!(s => stampKey(s.updatedAt), "a > b")(store.sessions);
    return store;
}

void touchSession(ref LiteSession session)
{
    session.updatedAt = nowStamp();
}

string activeSessionId(ref SessionStore store)
{
    const index = activeIndex(store);
    return index < 0 ? "" : store.sessions[cast(size_t) index].id;
}
