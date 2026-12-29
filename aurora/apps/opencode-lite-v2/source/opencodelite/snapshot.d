module opencodelite.snapshot;

import std.exception : enforce;
import std.json : JSONValue, parseJSON;
import std.string : indexOf;

/// Index the two arrays in Pro's on-disk snapshots. Keep record boundaries
/// as slices of one read-only revision, and use std.json for actual decoding.
/// A large thread can contain many megabytes of hidden state per conversation.
private struct Cursor
{
    string source;
    size_t pos;

    private char peek()
    {
        while (pos < source.length && source[pos] <= ' ') ++pos;
        enforce(pos < source.length, "Incomplete Pro document");
        return source[pos];
    }

    bool take(char ch)
    {
        if (peek() != ch) return false;
        ++pos;
        return true;
    }

    private void skipString()
    {
        ++pos;
        while (true)
        {
            const end = source.indexOf('"', pos);
            enforce(end >= 0, "Incomplete quoted string");
            size_t first = end;
            while (first > pos && source[first - 1] == '\\') --first;
            pos = end + 1;
            if ((end - first) % 2 == 0) return;
        }
    }

    string next()
    {
        const first = peek();
        const start = pos;
        if (first == '"') skipString();
        else if (first == '[' || first == '{')
        {
            int depth;
            do
            {
                enforce(pos < source.length, "Incomplete Pro record");
                const ch = source[pos];
                if (ch == '"') { skipString(); continue; }
                if (ch == '{' || ch == '[') ++depth;
                if (ch == '}' || ch == ']') --depth;
                ++pos;
            } while (depth);
        }
        else
            while (pos < source.length && source[pos] > ' ' &&
                source[pos] != ',' && source[pos] != '}' && source[pos] != ']') ++pos;
        enforce(pos > start, "Missing Pro field value");
        return source[start .. pos];
    }

    string field()
    {
        const key = next();
        enforce(key.length >= 2 && key[0] == '"' && take(':'), "Invalid JSON field");
        return key[1 .. $ - 1];
    }
}

/// Pro writes literal ASCII field names. Ignore nested fields with the same
/// name and never interpret a quoted fragment of a message as a record.
string rawField(string object, string name)
{
    auto c = Cursor(object);
    if (!c.take('{') || c.take('}')) return "";
    do
    {
        const key = c.field();
        const value = c.next();
        if (key == name) return value;
    } while (c.take(','));
    enforce(c.take('}'), "Incomplete Pro record");
    return "";
}

string textField(string object, string name)
{
    const raw = rawField(object, name);
    if (raw.length < 2 || raw[0] != '"') return "";
    const inner = raw[1 .. $ - 1];
    return inner.indexOf('\\') < 0 ? inner : parseJSON(raw).str;
}

string[] snapshotRows(string object, string name)
{
    return objectRows(rawField(object, name));
}

string[] objectRows(string array)
{
    auto c = Cursor(array);
    enforce(c.take('['), "Expected a record array");
    if (c.take(']')) return null;
    string[] result;
    do
    {
        const row = c.next();
        enforce(row[0] == '{' && row[$ - 1] == '}', "Expected an object");
        result ~= row;
    } while (c.take(','));
    enforce(c.take(']'), "Incomplete record array");
    return result;
}

/// Avoid instantiating large nested tool requests, images, reasoning or
/// task snapshots. All accepted values are still decoded by the JSON parser.
JSONValue visibleRecord(string row, bool details)
{
    auto c = Cursor(row);
    auto result = JSONValue((JSONValue[string]).init);
    if (!c.take('{') || c.take('}')) return result;
    string content;
    bool tool;
    do
    {
        const key = c.field();
        const raw = c.next();
        switch (key)
        {
            case "internal":
                if (raw == "true") return JSONValue.init;
                break;
            case "toolCalls":
            case "tool_calls":
                result["toolCalls"] = true;
                break;
            case "content": content = raw; break;
            case "role":
                auto role = parseJSON(raw);
                tool = role == JSONValue("tool");
                result[key] = role;
                break;
            case "toolDiff":
                if (details) result[key] = parseJSON(raw);
                break;
            case "toolName": case "toolElapsedMs": case "failed":
            case "time": case "timestamp": case "createdAt":
            case "promptTokens": case "completionTokens": case "totalTokens":
            case "elapsedMs": case "workedSeconds":
                result[key] = parseJSON(raw);
                break;
            default: break;
        }
    } while (c.take(','));
    enforce(c.take('}'), "Incomplete Pro message");
    if (content.length && (!tool || details)) result["content"] = parseJSON(content);
    return result;
}

/// A thread includes abandoned answers and edited prompts. Walk the selected
/// leaf back to the root, including internal messages for ancestry only.
string[] activeRows(string[] rows, string leaf)
{
    import std.algorithm.mutation : reverse;
    if (!leaf.length) return rows;
    size_t[string] index;
    foreach (i, row; rows)
    {
        const id = textField(row, "id");
        enforce(id.length && !(id in index), "Invalid Pro message ID");
        index[id] = i;
    }
    string[] path;
    while (leaf.length)
    {
        const next = leaf in index;
        enforce(next !is null, "Missing or circular Pro branch");
        const row = rows[*next];
        index.remove(leaf);
        path ~= row;
        leaf = textField(row, "parentId");
    }
    return path.reverse;
}
