module opencodelite.store;

public import opencodelite.messages : LiteMessage;
import opencodelite.messages : parseTranscript;
import opencodelite.settings : defaultSettingsPath;
import std.algorithm.sorting : sort;
import std.conv : to;
import std.datetime : Clock, SysTime;
import aurorahost.atomic_file : publishFile, readPublishedText;
import aurorahost.text_preview : previewText;
import std.file : exists, mkdirRecurse;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.string : splitLines, startsWith, strip;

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
    LiteMessage[] messages;
    string providerHistory;
}

struct SessionStore
{
    string activeId;
    LiteSession[] sessions;
    string search;
}

string sessionsPath()
{
    return buildPath(dirName(defaultSettingsPath()), "sessions.json");
}

private string nowStamp()
{
    return Clock.currTime().toString();
}

private string newId(string prefix)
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

string sessionTitle(const ref LiteSession session)
{
    if (session.name.length > 0 && session.name != "New chat")
        return session.name;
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

/// Write through a temporary file so the host painter never reads a partial
/// sessions document while the controller is streaming.
void saveStore(ref SessionStore store)
{
    const path = sessionsPath();
    const directory = dirName(path);
    if (!exists(directory))
        mkdirRecurse(directory);
    JSONValue document;
    document["activeId"] = store.activeId;
    document["search"] = store.search;
    JSONValue[] encodedSessions;
    foreach (session; store.sessions)
    {
        JSONValue encoded;
        encoded["id"] = session.id;
        encoded["name"] = session.name;
        encoded["createdAt"] = session.createdAt;
        encoded["updatedAt"] = session.updatedAt;
        encoded["draft"] = session.draft;
        encoded["model"] = session.model;
        encoded["thinkingOn"] = JSONValue(session.thinkingOn);
        encoded["thinkingSet"] = JSONValue(session.thinkingSet);
        encoded["pinned"] = JSONValue(session.pinned);
        encoded["archived"] = JSONValue(session.archived);
        JSONValue[] encodedMessages;
        foreach (message; session.messages)
        {
            JSONValue item;
            item["id"] = message.id;
            item["role"] = message.role;
            item["timestamp"] = message.timestamp;
            item["content"] = message.content;
            item["reasoning"] = message.reasoning;
            item["status"] = message.status;
            item["error"] = message.error;
            encodedMessages ~= JSONValue(item);
        }
        encoded["messages"] = JSONValue(encodedMessages);
        encoded["providerHistory"] = session.providerHistory;
        encodedSessions ~= JSONValue(encoded);
    }
    document["sessions"] = JSONValue(encodedSessions);
    publishFile(path, document.toString() ~ "\n", true);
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
    if (message.role.length == 0)
        message.role = "assistant";
    if (message.status.length == 0)
        message.status = "done";
    return message;
}

private LiteSession sessionFromJson(JSONValue value)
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
    if (auto field = "providerHistory" in value.object)
        if (field.type == JSONType.string)
            session.providerHistory = field.str;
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

SessionStore loadStore(bool strict = false)
{
    SessionStore store;
    const path = sessionsPath();
    if (exists(path))
    {
        try
        {
            const document = parseJSON(readPublishedText(path));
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
            if (auto sessions = "sessions" in document.object)
                if (sessions.type == JSONType.array)
                    foreach (item; sessions.array)
                    {
                        auto session = sessionFromJson(item);
                        if (session.messages.length > 0 ||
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
    store.sessions.sort!((a, b) => a.updatedAt > b.updatedAt);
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
