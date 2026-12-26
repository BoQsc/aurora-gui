module auroraopencode.snapshotjson;

import auroraopencode.core : PlanHistoryEntry, TaskStep, ensurePlanStepIds,
    nestedPlansFromJson;
import std.json : JSONValue, JSONType, parseJSON;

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

/// Extract the large, append-only plan histories directly into their final
/// records. On success the remaining index metadata has no planHistory key.
/// A different schema, field order or encoding uses the ordinary full reader.
public JSONValue readIndexMetadata(string data, out PlanHistoryEntry[][] histories)
{
    SnapshotReader reader = SnapshotReader(data, false);
    JSONValue result;
    if (reader.value(result, 0, Node.index) && reader.pos == data.length)
    {
        histories = reader.histories;
        return result;
    }
    return parseSnapshotJson(data);
}

private enum Node { ordinary, index, sessions, session }

private struct SnapshotReader
{
    string data;
    bool detachStrings;
    size_t pos;
    PlanHistoryEntry[][] histories;

    bool take(char ch)
    {
        if (pos == data.length || data[pos] != ch) return false;
        ++pos;
        return true;
    }

    bool value(out JSONValue result, uint depth, Node node = Node.ordinary)
    {
        if (pos == data.length || depth > 64) return false;
        if (take('{'))
        {
            result = JSONValue.emptyObject;
            if (take('}')) return true;
            bool sawHistory;
            do
            {
                string key;
                JSONValue field;
                if (!quoted(key, false) || !take(':')) return false;
                if (node == Node.session && key == "planHistory")
                {
                    if (sawHistory || !readHistory(histories[$ - 1])) return false;
                    sawHistory = true;
                    continue;
                }
                const list = node == Node.index && key == "sessions";
                if (list && key in result.object) return false;
                if (!value(field, depth + 1, list ? Node.sessions : Node.ordinary)) return false;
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
                    if (node == Node.sessions) histories ~= PlanHistoryEntry[].init;
                    if (!value(item, depth + 1,
                        node == Node.sessions ? Node.session : Node.ordinary)) return false;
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

    private bool literal(string token)
    {
        if (token.length > data.length - pos || data[pos .. pos + token.length] != token)
            return false;
        pos += token.length;
        return true;
    }

    // Only the canonical compact form emitted by planHistoryToJson and
    // taskStepsToJson qualifies. In particular older step aliases, non-string
    // evidence and unrecognized statuses still go through the shared codec.
    private bool readHistory(out PlanHistoryEntry[] entries)
    {
        if (!take('[')) return false;
        if (take(']')) return true;
        do
        {
            PlanHistoryEntry entry;
            JSONValue at, nested;
            if (!literal(`{"at":`) || !value(at, 4) || at.type != JSONType.integer ||
                !literal(`,"explanation":`) || !quoted(entry.explanation, false) ||
                !literal(`,"nestedPlans":`) || !value(nested, 4) || nested.type != JSONType.array ||
                !literal(`,"objective":`) || !quoted(entry.objective, false) ||
                !literal(`,"source":`) || !quoted(entry.source, false) ||
                !literal(`,"status":`) || !quoted(entry.status, false) ||
                !literal(`,"steps":`) || !readSteps(entry.steps) || !take('}')) return false;
            entry.at = at.integer;
            ensurePlanStepIds(entry.steps, entry.objective);
            if (nested.array.length)
                entry.nestedPlans = nestedPlansFromJson(nested, entry.steps);
            if (entry.steps.length || entry.nestedPlans.length || entry.objective.length)
                entries ~= entry;
        } while (take(','));
        return take(']');
    }

    private bool readSteps(out TaskStep[] steps)
    {
        if (!take('[')) return false;
        if (take(']')) return true;
        do
        {
            TaskStep step;
            if (!literal(`{"blocker":`) || !quoted(step.blocker, false) ||
                !literal(`,"done":`) || !quoted(step.done, false) ||
                !literal(`,"evidence":[`)) return false;
            if (!take(']'))
            {
                do
                {
                    string item;
                    if (!quoted(item, false)) return false;
                    step.evidence ~= item;
                } while (take(','));
                if (!take(']')) return false;
            }
            if (!literal(`,"id":`) || !quoted(step.id, false) ||
                !literal(`,"kind":`) || !quoted(step.kind, false) ||
                !literal(`,"status":`) || !quoted(step.status, false) ||
                !literal(`,"text":`) || !quoted(step.text, false) || !take('}') ||
                !step.text.length || (step.status != "pending" && step.status != "in_progress" &&
                    step.status != "completed")) return false;
            steps ~= step;
        } while (take(','));
        return take(']');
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
