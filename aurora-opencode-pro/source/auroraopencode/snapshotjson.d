module auroraopencode.snapshotjson;

import std.json : JSONValue, parseJSON;

/// Fast path for the compact JSON written by the conversation store. Keep
/// std.json as the authority for other formats, numbers, Unicode escapes and
/// diagnostics. In particular a failed scan never returns a partial object.
public JSONValue parseSnapshotJson(string data, bool detachStrings = false)
{
    SnapshotReader reader = SnapshotReader(data, detachStrings);
    JSONValue result;
    if (reader.value(result, 0) && reader.pos == data.length) return result;
    return parseJSON(data, 256);
}

private struct SnapshotReader
{
    string data;
    bool detachStrings;
    size_t pos;

    bool take(char ch)
    {
        if (pos == data.length || data[pos] != ch) return false;
        ++pos;
        return true;
    }

    bool value(out JSONValue result, uint depth)
    {
        if (pos == data.length || depth > 64) return false;
        if (take('{'))
        {
            result = JSONValue.emptyObject;
            if (take('}')) return true;
            do
            {
                string key;
                JSONValue field;
                if (!quoted(key, false) || !take(':') || !value(field, depth + 1))
                    return false;
                result[key] = field;
            } while (take(','));
            return take('}');
        }
        if (take('['))
        {
            JSONValue[] items;
            if (!take(']'))
            {
                do
                {
                    JSONValue item;
                    if (!value(item, depth + 1)) return false;
                    items ~= item;
                } while (take(','));
                if (!take(']')) return false;
            }
            result.array = items;
            return true;
        }
        if (data[pos] == '"')
        {
            string str;
            if (!quoted(str, detachStrings)) return false;
            result = str;
            return true;
        }
        const start = pos;
        while (pos < data.length && data[pos] != ',' && data[pos] != ']' &&
            data[pos] != '}') ++pos;
        const token = data[start .. pos];
        if (token == "true") result = true;
        else if (token == "false") result = false;
        else if (token == "null") result = JSONValue.init;
        else if (token.length && (token[0] == '-' || (token[0] >= '0' && token[0] <= '9')))
            result = parseJSON(token, 1);
        else return false;
        return true;
    }

    // Index fields can share immutable input. For individual messages detach
    // values so that one short id cannot pin an entire raw multi-MB thread.
    bool quoted(out string result, bool detach)
    {
        if (!take('"')) return false;
        const start = pos;
        size_t escapes;
        while (pos < data.length)
        {
            const ch = data[pos++];
            if (ch == '"')
            {
                const raw = data[start .. pos - 1];
                if (!escapes)
                    result = detach ? raw.idup : raw;
                else
                    result = unescape(raw, escapes);
                return true;
            }
            if (ch < 0x20) return false;
            if (ch == '\\')
            {
                if (pos == data.length) return false;
                ++pos;
                ++escapes;
            }
        }
        return false;
    }

    private static string unescape(string raw, size_t escapes)
    {
        import std.exception : assumeUnique;
        auto buffer = new char[raw.length - escapes];
        size_t outPos;
        for (size_t i; i < raw.length; ++i)
        {
            char ch = raw[i];
            if (ch == '\\')
            {
                ch = raw[++i];
                switch (ch)
                {
                    case '"', '\\', '/': break;
                    case 'n': ch = '\n'; break;
                    case 'r': ch = '\r'; break;
                    case 't': ch = '\t'; break;
                    case 'b': ch = '\b'; break;
                    case 'f': ch = '\f'; break;
                    default: return parseJSON('"' ~ raw ~ '"').str;
                }
            }
            buffer[outPos++] = ch;
        }
        return assumeUnique(buffer);
    }
}
