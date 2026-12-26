module opencodelite.transcript;

public import opencodelite.messages : LiteMessage;

/// The view needs only the selected transcript, never the full session store.
interface TranscriptSource
{
    bool read(out string selected, out LiteMessage[] messages);
    bool refreshWorkspace(ref string note, bool force = false);
    bool pending() const;
    void finish();
}

/// Keep storage, filesystem and JSON imports inside the compiled functions.
/// Recompiling the view requires only the signatures and message records.
TranscriptSource openTranscript()
{
    import aurorahost.file_watch : FileWatch;
    import opencodelite.settings : defaultSettingsPath, loadSettings;
    import opencodelite.store : SessionStore, sessionIndex;
    import opencodelite.store_watch : StoreWatch;
    import std.datetime : SysTime;
    import std.file : exists;
    import std.string : strip;

    final class Reader : TranscriptSource
    {
        private StoreWatch store;
        private FileWatch settings;
        private string path;

        this() { path = defaultSettingsPath(); }

        override bool read(out string selected, out LiteMessage[] messages)
        {
            SessionStore next;
            if (!store.read(next)) return false;
            selected = next.activeId;
            const index = sessionIndex(next, selected);
            if (index >= 0) messages = next.sessions[cast(size_t) index].messages;
            return true;
        }

        override bool refreshWorkspace(ref string note, bool force)
        {
            SysTime stamp;
            const changed = settings.changed(path, stamp, 250);
            if (!force && !changed) return false;
            const workspace = loadSettings().workspace.strip;
            note = workspace.length && exists(workspace)
                ? "Review a workspace file" : "Choose a workspace";
            if (changed) settings.accept(stamp);
            return true;
        }

        override bool pending() const { return store.pending; }
        override void finish() { store.finish(); }
    }

    return new Reader();
}

string saveView(string activeId, int scrollY, bool follow, string[] expanded)
{
    import std.json : JSONValue;
    JSONValue document;
    document["scroll"] = JSONValue(scrollY);
    document["follow"] = JSONValue(follow);
    document["active"] = JSONValue(activeId);
    JSONValue[] items;
    foreach (id; expanded)
        items ~= JSONValue(id);
    document["expanded"] = JSONValue(items);
    return document.toString();
}

bool loadView(string saved, string activeId, ref int scrollY, ref bool follow,
    ref string[] expanded)
{
    import std.json : JSONType, parseJSON;
    const document = parseJSON(saved);
    // A DLL swap can straddle a selection change. The store owns selection.
    if (auto value = "active" in document.object)
        if (value.type == JSONType.string && value.str != activeId)
            return false;
    if (auto value = "scroll" in document.object)
        if (value.type == JSONType.integer)
            scrollY = cast(int) value.integer;
    if (auto value = "follow" in document.object)
        if (value.type == JSONType.true_ || value.type == JSONType.false_)
            follow = value.boolean;
    expanded = null;
    if (auto value = "expanded" in document.object)
        if (value.type == JSONType.array)
            foreach (item; value.array)
                if (item.type == JSONType.string)
                    expanded ~= item.str;
    return true;
}

string shortStamp(string value)
{
    import std.string : lastIndexOf;
    const space = value.lastIndexOf(' ');
    const token = space >= 0 && space + 1 < value.length ? value[space + 1 .. $] : value;
    return token.length >= 5 && token[2] == ':' ? token[0 .. 5] : token;
}
