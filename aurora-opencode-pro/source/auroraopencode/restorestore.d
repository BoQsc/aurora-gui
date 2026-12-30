module auroraopencode.restorestore;

import auroraopencode.core : ChatMessage, ChatSession, PlanHistoryEntry;
import auroraopencode.atomicfile : preserveBackupOnNextWrite, writeFileAtomically;
import auroraopencode.runtime : AgentRuntime, AgentRuntimeEvent, AgentEventKind,
    projectAgentRuntimeEvents, deletedAgentRuntimeThreadIds;
import auroraopencode.attachmentstore : AttachmentStore, AttachmentHydrationCache;
import auroraopencode.conversationcodec : decodeSessionMetadata, decodeMessages,
    applyMessageFields;
import auroraopencode.snapshotjson : parseSnapshotJson, readIndexMetadata;
import auroraopencode.utf8text : sanitizeUtf8;
import std.json : JSONValue, JSONType, parseJSON;
import std.file : exists, getSize, read, readText, dirEntries, SpanMode;
import std.path : buildPath, baseName;
import std.string : startsWith, indexOf;
import std.conv : to;
import std.algorithm : splitter;
import std.stdio : File;

public struct RestoredHistory
{
    ChatMessage[] messages;
    string error;
    bool hasOlder;
    bool recoveredFromBackup;
}

public struct LegacySnapshot
{
    ChatSession[] sessions;
    int current = -1;
    bool hasCurrent;
    string currentId;
}

/// Detached startup input. Only the storage owner performs reads; the UI
/// receives this bundle after every required range has either loaded or failed.
public struct RestoreBundle
{
    JSONValue index, pins, archived;
    ChatSession[] sessions;
    LegacySnapshot[string] legacySnapshots;
    string[] candidates;
    RestoredHistory[string] histories;
    AgentRuntimeEvent[] events;
    ChatSession[] journalSessions;
    JSONValue[string] journalPatches;
    string[] deletedThreads;
    ulong sequence, bytes, foldedSequence, foldedOffset;
    bool folded;
    string journalError;
    string[] errors;
}

public bool readRestoreMarker(string directory, out ulong sequence, out ulong offset)
{
    try
    {
        const path = buildPath(directory, "journal.folded");
        if (!exists(path)) return false;
        auto fields = readText(path).splitter();
        if (fields.empty) return false;
        sequence = to!ulong(fields.front); fields.popFront();
        offset = fields.empty ? 0 : to!ulong(fields.front);
        return true;
    }
    catch (Exception) return false;
}

public string historyFilePath(string directory, string id)
{
    char[] safe;
    foreach (ch; id)
        safe ~= ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
            (ch >= '0' && ch <= '9') || ch == '-' || ch == '_') ? ch : '_';
    return buildPath(directory, "threads", (safe.length ? safe.idup : "unnamed") ~ ".json");
}

/// Files above this size are paged from disk instead of eagerly parsed in full
/// when opened. This keeps very large chats responsive even when only a small
/// tail page is on screen.
public enum size_t lazyHistoryFileThreshold = 8 * 1024 * 1024;

public size_t threadFileSize(string directory, string id)
{
    try return getSize(historyFilePath(directory, id));
    catch (Exception) return 0;
}

/// Read text that may contain legacy invalid UTF-8 from a byte-capped
/// truncation, replacing only the broken sequences so the conversation stays
/// open instead of failing as an unreadable thread.
private string readTextLenient(string path)
{
    auto bytes = read(path);
    return sanitizeUtf8(cast(const(char)[]) bytes);
}

private ChatMessage[] parseThreadMessages(string directory, string path)
{
    const data = readTextLenient(path);
    size_t messagesPos;
    if (!findMessagesArray(data, messagesPos))
        throw new Exception("Conversation messages are missing or invalid");
    auto attachments = AttachmentStore(buildPath(directory, "attachments"));
    auto cache = new AttachmentHydrationCache();
    ChatSession detached;
    if (!decodeStreamedMessages(data, messagesPos, detached, attachments, cache))
        throw new Exception("Conversation messages are missing or invalid");
    return detached.messages;
}

private bool messageIdsSuffix(const(ChatMessage)[] tail, const(ChatMessage)[] full)
{
    if (!tail.length) return true;
    if (full.length < tail.length) return false;
    const offset = full.length - tail.length;
    foreach (i, ref message; tail)
        if (!message.id.length || message.id != full[offset + i].id)
            return false;
    return true;
}

private void repairThreadFileFromBackup(string path, string backupPath)
{
    try
    {
        const complete = readTextLenient(backupPath);
        // Keep the verified complete backup copy while replacing the truncated
        // live file with it.
        preserveBackupOnNextWrite(path);
        writeFileAtomically(path, complete);
    }
    catch (Exception) {}
}

/// A save interrupted by an app close could write only a bounded preview tail
/// over the complete thread file. The atomic writer keeps the previous file as
/// `.bak`, so when the live messages are a strict suffix of a longer backup the
/// backup is the complete history and the live file is repaired from it.
private void recoverTruncatedThread(string directory, string path,
    ref RestoredHistory result, bool repair)
{
    try
    {
        const backupPath = path ~ ".bak";
        if (!exists(backupPath) || getSize(backupPath) <= getSize(path)) return;
        auto backup = parseThreadMessages(directory, backupPath);
        if (!backup.length || backup.length <= result.messages.length) return;
        if (!messageIdsSuffix(result.messages, backup)) return;
        if (repair) repairThreadFileFromBackup(path, backupPath);
        result.messages = backup;
        result.recoveredFromBackup = true;
    }
    catch (Exception) {}
}

private bool usableIndex(ref JSONValue value)
{
    if (value.type != JSONType.object) return false;
    if (auto versionField = "version" in value.object)
        if (versionField.type != JSONType.integer || versionField.integer != 2) return false;
    auto sessions = "sessions" in value.object;
    return sessions !is null && sessions.type == JSONType.array;
}

private void skipJsonWhitespace(const(char)[] data, ref size_t pos)
{
    while (pos < data.length && jsonWhitespace(data[pos])) ++pos;
}

private bool skipJsonString(const(char)[] data, ref size_t pos)
{
    if (pos >= data.length || data[pos] != '"') return false;
    ++pos;
    while (pos < data.length)
    {
        const ch = data[pos++];
        if (ch == '\\')
        {
            if (pos >= data.length) return false;
            ++pos;
            continue;
        }
        if (ch == '"') return true;
    }
    return false;
}

private bool skipJsonValue(const(char)[] data, ref size_t pos)
{
    skipJsonWhitespace(data, pos);
    if (pos >= data.length) return false;
    const first = data[pos];
    if (first == '"') return skipJsonString(data, pos);
    if (first == '{' || first == '[')
    {
        const close = first == '{' ? '}' : ']';
        int depth;
        while (pos < data.length)
        {
            const ch = data[pos];
            if (ch == '"')
            {
                if (!skipJsonString(data, pos)) return false;
                continue;
            }
            ++pos;
            if (ch == first) ++depth;
            else if (ch == close)
            {
                --depth;
                if (depth == 0) return true;
            }
        }
        return false;
    }
    while (pos < data.length)
    {
        const ch = data[pos];
        if (ch == ',' || ch == '}' || ch == ']' || jsonWhitespace(ch)) return true;
        ++pos;
    }
    return true;
}

private bool findMessagesArray(const(char)[] data, out size_t arrayPos)
{
    arrayPos = size_t.max;
    size_t pos;
    skipJsonWhitespace(data, pos);
    if (pos >= data.length || data[pos] != '{') return false;
    ++pos;
    while (true)
    {
        skipJsonWhitespace(data, pos);
        if (pos >= data.length || data[pos] == '}') return false;
        if (data[pos] != '"') return false;
        const keyStart = pos;
        if (!skipJsonString(data, pos)) return false;
        const keyEnd = pos;
        skipJsonWhitespace(data, pos);
        if (pos >= data.length || data[pos] != ':') return false;
        ++pos;
        skipJsonWhitespace(data, pos);
        if (keyEnd - keyStart == `"messages"`.length &&
            data[keyStart .. keyEnd] == `"messages"` &&
            pos < data.length && data[pos] == '[')
        {
            arrayPos = pos;
            return true;
        }
        if (!skipJsonValue(data, pos)) return false;
        skipJsonWhitespace(data, pos);
        if (pos >= data.length) return false;
        if (data[pos] == ',') { ++pos; continue; }
        return false;
    }
}

private bool decodeStreamedMessages(string data, size_t arrayPos,
    ref ChatSession session, AttachmentStore attachments,
    AttachmentHydrationCache cache)
{
    size_t pos = arrayPos;
    if (pos >= data.length || data[pos] != '[') return false;
    ++pos;
    skipJsonWhitespace(data, pos);
    if (pos < data.length && data[pos] == ']') return true;
    while (true)
    {
        skipJsonWhitespace(data, pos);
        if (pos >= data.length || data[pos] != '{') return false;
        const start = pos;
        if (!skipJsonValue(data, pos)) return false;
        auto value = parseSnapshotJson(data[start .. pos], true);
        if (value.type != JSONType.object) return false;
        attachments.hydrate(value, cache);
        ChatMessage message;
        applyMessageFields(value, message);
        session.messages ~= message;
        skipJsonWhitespace(data, pos);
        if (pos >= data.length) return false;
        if (data[pos] == ',') { ++pos; continue; }
        if (data[pos] == ']') return true;
        return false;
    }
}

public RestoredHistory readThreadHistory(string directory, string id,
    bool repair = true)
{
    RestoredHistory result;
    try
    {
        const path = historyFilePath(directory, id);
        if (!exists(path)) throw new Exception("Conversation file is missing");
        result.messages = parseThreadMessages(directory, path);
        recoverTruncatedThread(directory, path, result, repair);
    }
    catch (Exception error) { result.error = error.msg; }
    return result;
}

private bool jsonWhitespace(char ch) pure nothrow @safe @nogc
{
    return ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n';
}

private bool jsonQuoteEscaped(const(char)[] data, size_t quote) pure nothrow @safe @nogc
{
    size_t slashes;
    while (quote > slashes && data[quote - slashes - 1] == '\\')
        ++slashes;
    return (slashes & 1) != 0;
}

private char[] readTailBytes(string path, ulong fileSize, size_t wanted)
{
    auto file = File(path, "rb");
    const offset = fileSize > wanted ? fileSize - wanted : 0;
    if (offset) file.seek(cast(long) offset);
    auto buffer = new char[cast(size_t) (fileSize - offset)];
    size_t received;
    while (received < buffer.length)
    {
        const got = file.rawRead(buffer[received .. $]);
        if (!got.length) break;
        received += got.length;
    }
    return buffer[0 .. received];
}

/// Extract a valid JSON array containing up to `limit` complete trailing
/// message objects. The scan is bounded to the supplied tail bytes and only
/// recognizes top-level objects inside the thread file's `messages` array.
private bool tailMessageArrayJson(const(char)[] data, size_t limit,
    out string arrayJson)
{
    arrayJson = "";
    if (data.length == 0 || limit == 0) return false;
    size_t end = data.length;
    while (end > 0 && jsonWhitespace(data[end - 1])) --end;
    if (end < 2 || data[end - 1] != '}') return false;
    --end;
    while (end > 0 && jsonWhitespace(data[end - 1])) --end;
    if (end == 0 || data[end - 1] != ']') return false;
    const arrayClose = end - 1;
    size_t pos = arrayClose;
    size_t first = arrayClose;
    size_t count;
    while (count < limit)
    {
        while (pos > 0 && jsonWhitespace(data[pos - 1])) --pos;
        if (pos == 0 || data[pos - 1] != '}') return false;
        const objEnd = pos;
        bool inString;
        size_t depth;
        size_t objStart = size_t.max;
        size_t i = objEnd;
        while (i > 0)
        {
            const ch = data[i - 1];
            if (inString)
            {
                if (ch == '"' && !jsonQuoteEscaped(data, i - 1))
                    inString = false;
            }
            else if (ch == '"') inString = true;
            else if (ch == '}') ++depth;
            else if (ch == '{')
            {
                --depth;
                if (depth == 0)
                {
                    objStart = i - 1;
                    break;
                }
            }
            --i;
        }
        if (objStart == size_t.max) return false;
        first = objStart;
        ++count;
        pos = objStart;
        if (count >= limit) break;
        size_t sep = pos;
        while (sep > 0 && jsonWhitespace(data[sep - 1])) --sep;
        if (sep == 0) return false;
        if (data[sep - 1] == ',') pos = sep - 1;
        else if (data[sep - 1] == '[') { pos = 0; break; }
        else return false;
    }
    import std.exception : assumeUnique;
    auto slice = "[" ~ data[first .. arrayClose] ~ "]";
    arrayJson = assumeUnique(slice);
    return true;
}

/// Read only the tail of a saved conversation file so the last visible page
/// can be rendered before a large full-history parse finishes. The returned
/// messages are valid only when they form the active linear tail; callers
/// must still load the complete history before sending or mutating.
public RestoredHistory readThreadHistoryPreview(string directory, string id,
    string activeLeafId, size_t maxMessages, bool repair = true)
{
    RestoredHistory result;
    if (maxMessages == 0) return result;
    try
    {
        const path = historyFilePath(directory, id);
        if (!exists(path)) return result;
        result = readHistoryPreviewFile(directory, path, id, activeLeafId,
            maxMessages);
        const backupPath = path ~ ".bak";
        if (!exists(backupPath) || getSize(backupPath) <= getSize(path))
            return result;
        auto backup = readHistoryPreviewFile(directory, backupPath, id,
            activeLeafId, maxMessages);
        if (!backup.messages.length) return result;
        if (!backupPreviewCompletes(result.messages, backup)) return result;
        if (!backup.hasOlder && backup.messages.length <= result.messages.length)
            return result;
        // The live file was a bounded preview tail of this complete backup.
        if (repair) repairThreadFileFromBackup(path, backupPath);
        result = backup;
        result.recoveredFromBackup = true;
        return result;
    }
    catch (Exception) {}
    return result;
}

private bool backupPreviewCompletes(const(ChatMessage)[] primary,
    ref const(RestoredHistory) backup)
{
    if (!backup.messages.length) return false;
    if (!primary.length) return true;
    if (backup.messages.length < primary.length) return false;
    if (primary[$ - 1].id != backup.messages[$ - 1].id) return false;
    const offset = backup.messages.length - primary.length;
    foreach (i, ref message; primary)
        if (!message.id.length || message.id != backup.messages[offset + i].id)
            return false;
    return true;
}

private RestoredHistory readHistoryPreviewFile(string directory, string path,
    string id, string activeLeafId, size_t maxMessages)
{
    RestoredHistory result;
    if (maxMessages == 0) return result;
    try
    {
        const fileSize = getSize(path);
        enum size_t initialWindow = 1024 * 1024;
        enum size_t secondWindow = 4 * 1024 * 1024;
        enum size_t finalWindow = 16 * 1024 * 1024;
        string arrayJson;
        bool wholeFile;
        const wantedMessages = maxMessages == size_t.max ? maxMessages : maxMessages + 1;
        bool readSlice(size_t limit)
        {
            foreach (attempt; 0 .. 3)
            {
                const size_t request = attempt == 0 ? initialWindow :
                    attempt == 1 ? secondWindow : finalWindow;
                const wanted = fileSize < request ? cast(size_t) fileSize : request;
                auto tail = readTailBytes(path, fileSize, wanted);
                if (tailMessageArrayJson(tail, limit, arrayJson))
                {
                    arrayJson = sanitizeUtf8(arrayJson);
                    wholeFile = wanted >= fileSize;
                    return true;
                }
                if (wanted >= fileSize) break;
            }
            return false;
        }
        if (!readSlice(wantedMessages)) return result;
        auto value = parseSnapshotJson(arrayJson, true);
        if (value.type != JSONType.array || value.array.length == 0)
            return result;
        const firstHasOlder = value.array.length > maxMessages;
        if (firstHasOlder)
        {
            JSONValue kept;
            kept.array = value.array[$ - maxMessages .. $];
            value = kept;
        }
        auto attachments = AttachmentStore(buildPath(directory, "attachments"));
        attachments.hydrate(value);
        ChatSession detached;
        detached.id = id;
        decodeMessages(value, detached);
        if (!detached.messages.length) return result;
        bool linear = !activeLeafId.length ||
            detached.messages[$ - 1].id == activeLeafId;
        if (linear)
            foreach (i; 1 .. detached.messages.length)
                if (detached.messages[i].parentId != detached.messages[i - 1].id)
                {
                    linear = false;
                    break;
                }
        if (linear)
        {
            result.messages = detached.messages;
            result.hasOlder = firstHasOlder;
            return result;
        }
        // Older pages can cross a branch or abandoned sibling in the saved
        // array. Resolve the active parent chain from a slightly wider tail
        // instead of giving up on paging.
        const wantedBranch = maxMessages <= size_t.max - 64
            ? maxMessages + 64 : maxMessages;
        if (wantedBranch <= wantedMessages || !readSlice(wantedBranch)) return result;
        auto branchValue = parseSnapshotJson(arrayJson, true);
        if (branchValue.type != JSONType.array || branchValue.array.length == 0)
            return result;
        attachments = AttachmentStore(buildPath(directory, "attachments"));
        attachments.hydrate(branchValue);
        ChatSession branch;
        branch.id = id;
        decodeMessages(branchValue, branch);
        if (!branch.messages.length) return result;
        if (activeLeafId.length && branch.messages[$ - 1].id != activeLeafId)
            return result;
        size_t[string] indexById;
        foreach (index, ref message; branch.messages)
            if (message.id.length) indexById[message.id] = index;
        string cursor = activeLeafId.length ? activeLeafId
            : branch.messages[$ - 1].id;
        size_t[] reversedPath;
        while (cursor.length)
        {
            // A corrupt parent cycle must not monopolize the reader or grow
            // reversedPath indefinitely.
            if (reversedPath.length == branch.messages.length) return result;
            auto at = cursor in indexById;
            if (at is null) break;
            reversedPath ~= *at;
            cursor = branch.messages[*at].parentId;
        }
        if (!reversedPath.length) return result;
        if (wholeFile && cursor.length) return result;
        result.hasOlder = reversedPath.length > maxMessages || cursor.length > 0;
        const take = reversedPath.length < maxMessages
            ? reversedPath.length : maxMessages;
        result.messages.length = take;
        foreach (i; 0 .. take)
            result.messages[take - 1 - i] = branch.messages[reversedPath[i]];
    }
    catch (Exception) {}
    return result;
}

public RestoreBundle readRestoreBundle(string directory, AgentRuntime runtime)
{
    RestoreBundle result;
    PlanHistoryEntry[][] histories;
    JSONValue readJson(string path, bool index = false)
    {
        try
        {
            if (exists(path))
            {
                auto data = readTextLenient(path);
                return index ? readIndexMetadata(data, histories) : parseSnapshotJson(data);
            }
        }
        catch (Exception error) { result.errors ~= path ~ ": " ~ error.msg; }
        return JSONValue.init;
    }
    result.pins = readJson(buildPath(directory, "pins.json"));
    result.archived = readJson(buildPath(directory, "archived.json"));
    const primaryIndex = buildPath(directory, "threads.index.json");
    const backupIndex = primaryIndex ~ ".bak";
    const hadIndex = exists(primaryIndex) || exists(backupIndex);
    result.index = readJson(primaryIndex, true);
    const primaryValid = usableIndex(result.index);
    if (!primaryValid)
    {
        result.index = readJson(backupIndex, true);
        if (usableIndex(result.index)) preserveBackupOnNextWrite(primaryIndex);
    }
    result.folded = readRestoreMarker(directory, result.foldedSequence, result.foldedOffset);
    // A backup can predate the fold marker. Replay the authority in full when
    // the corresponding primary index cannot be trusted.
    if (!primaryValid)
    {
        result.folded = false;
        result.foldedSequence = result.foldedOffset = 0;
    }
    try
    {
        // The ordered read also waits for journal initialization off the UI
        // thread. An empty result is success, never a reason to reread on UI.
        result.events = runtime.eventsFrom(result.folded ? result.foldedOffset : 0);
        result.sequence = runtime.latestSequence();
        result.bytes = runtime.journalSize();
        if (result.foldedSequence > result.sequence || result.foldedOffset > result.bytes)
        {
            result.folded = false;
            result.foldedSequence = result.foldedOffset = 0;
            result.events = runtime.eventsFrom(0);
        }
    }
    catch (Throwable error) { result.journalError = error.msg; }

    if (usableIndex(result.index))
    {
        auto sessions = result.index["sessions"].array;
        int current;
        string currentId;
        if (auto field = "current" in result.index.object)
            if (field.type == JSONType.integer) current = cast(int) field.integer;
        if (auto field = "currentId" in result.index.object)
            if (field.type == JSONType.string) currentId = field.str;
        if (current < 0 || current >= sessions.length) current = 0;
        bool[string] needed, indexed, changed, completeCopies;
        foreach (event; result.events) if (event.threadId.length)
        {
            needed[event.threadId] = true; changed[event.threadId] = true;
            if (event.kind == AgentEventKind.threadStarted && event.parsedPayload.type == JSONType.object)
                if (auto snapshot = "snapshot" in event.parsedPayload.object)
                    if (snapshot.type == JSONType.object)
                        if (auto messages = "messages" in snapshot.object)
                            if (messages.type == JSONType.array) completeCopies[event.threadId] = true;
        }
        bool matchedCurrent;
        result.sessions.length = sessions.length;
        foreach (i, session; sessions)
        {
            if (session.type != JSONType.object) throw new Exception("Invalid conversation metadata");
            auto id = "id" in session.object;
            if (id is null || id.type != JSONType.string || !id.str.length)
                throw new Exception("Conversation identity is missing");
            decodeSessionMetadata(session, result.sessions[i]);
            if (histories.length) result.sessions[i].planHistory = histories[i];
            indexed[id.str] = true;
            if (id.str == currentId) { needed[id.str] = true; matchedCurrent = true; }
            if (auto field = "turnStatus" in session.object)
                if (field.type == JSONType.string && field.str == "running") needed[id.str] = true;
            if (auto field = "goalStatus" in session.object)
                if (field.type == JSONType.string && field.str == "active") needed[id.str] = true;
        }
        if (!matchedCurrent && sessions.length && sessions[current].type == JSONType.object)
            if (auto id = "id" in sessions[current].object)
                if (id.type == JSONType.string) needed[id.str] = true;
        foreach (id, _; needed)
        {
            // A journal delta needs its complete base before merge. A paged
            // tail cannot establish which earlier messages already exist.
            if (id !in changed && threadFileSize(directory, id) >= lazyHistoryFileThreshold)
                continue;
            auto history = readThreadHistory(directory, id);
            if (history.error.length && id in completeCopies) history = RestoredHistory.init;
            if (history.error.length && id in indexed && id in changed)
                result.journalError = "Conversation " ~ id ~ " needs recovery before its journal can be merged: " ~ history.error;
            result.histories[id] = history;
        }
    }
    else
    {
        result.index = JSONValue.init;
        string[] candidates = [buildPath(directory, "sessions.recovery.json"),
            buildPath(directory, "sessions.json")];
        try
        {
            foreach (entry; dirEntries(directory, SpanMode.shallow))
            {
                const name = baseName(entry.name);
                if (!entry.isFile || !name.startsWith("sessions") || name.indexOf(".json") < 0 ||
                    name.indexOf(".bad") >= 0 || name.indexOf(".preserve") >= 0) continue;
                candidates ~= entry.name;
            }
        }
        catch (Exception error) { result.errors ~= error.msg; }
        bool[string] seen;
        bool hadSnapshot;
        bool canonicalLoaded;
        foreach (path; candidates)
        {
            if (path in seen) continue;
            seen[path] = true;
            const name = baseName(path);
            if (canonicalLoaded && (name.indexOf(".bak") >= 0 || name.indexOf(".tmp") >= 0)) continue;
            hadSnapshot |= exists(path);
            auto value = readJson(path);
            if (value.type != JSONType.object) continue;
            auto sessions = "sessions" in value.object;
            if (sessions is null || sessions.type != JSONType.array) continue;
            auto attachments = AttachmentStore(buildPath(directory, "attachments"));
            attachments.hydrate(value);
            try
            {
                LegacySnapshot snapshot;
                if (auto current = "current" in value.object)
                    if (current.type == JSONType.integer)
                    { snapshot.current = cast(int) current.integer; snapshot.hasCurrent = true; }
                foreach (sessionValue; sessions.array)
                {
                    if (sessionValue.type != JSONType.object) throw new Exception("Invalid conversation metadata");
                    ChatSession session;
                    decodeSessionMetadata(sessionValue, session);
                    if (auto messages = "messages" in sessionValue.object) decodeMessages(*messages, session);
                    snapshot.sessions ~= session;
                }
                if (snapshot.current >= 0 && snapshot.current < snapshot.sessions.length)
                    snapshot.currentId = snapshot.sessions[snapshot.current].id;
                result.candidates ~= path;
                result.legacySnapshots[path] = snapshot;
                if (name == "sessions.json") canonicalLoaded = true;
            }
            catch (Exception error) { result.errors ~= path ~ ": " ~ error.msg; }
        }
        // An existing store is not a fresh installation. Keep it unavailable
        // for repair rather than overwriting it with a partial journal view.
        if ((hadIndex || hadSnapshot) && !result.candidates.length)
            result.journalError = "Saved conversation indexes could not be read. Original files are preserved.";
    }
    if (!result.journalError.length)
    {
        result.journalSessions = projectAgentRuntimeEvents(result.events, true, &result.journalPatches);
        result.deletedThreads = deletedAgentRuntimeThreadIds(result.events);
    }
    return result;
}
