module opencodelite.rail;

struct Row
{
    bool header;
    string id;
    string title;
    string preview;
    bool selected;
    bool archived;
    bool pinned;
    string name;
}

struct Rail
{
    Row[] rows;
    string activeId;
    string search;
}

enum RailAction { pin, archive, duplicate, rename, remove, undo }

interface RailSource
{
    bool poll(ref Rail current);
    bool pending() const;
    bool edit(RailAction action, string id, string name, ref Rail current);
    void finish();
}

/// The paint module only imports signatures and compact rows. Store decoding,
/// search and undo data stay in the separately compiled support object.
RailSource openRail()
{
    import aurorahost.background : FileSnapshot;
    import opencodelite.store : LiteSession, SessionStore, loadStore,
        makeSession, saveStore, sessionIndex, sessionPreview, sessionsPath, sessionTitle;
    import std.conv : to;
    import std.string : indexOf, lastIndexOf, strip, toLower;

    static string shortTime(string value)
    {
        const space = value.lastIndexOf(' ');
        const token = space >= 0 && space + 1 < value.length
            ? value[space + 1 .. $] : value;
        if (token.length >= 5 && token[2] == ':')
            return token[0 .. 5];
        return token;
    }

    static void buildRows(ref SessionStore store, out Row[] rows)
    {
        const needle = store.search.strip.toLower;
        size_t[] matches, pinned, recent, archived;
        foreach (index, ref session; store.sessions)
        {
            if (needle.length)
            {
                bool found = sessionTitle(session).toLower.indexOf(needle) >= 0;
                if (!found)
                    foreach (ref message; session.messages)
                        if (message.content.toLower.indexOf(needle) >= 0)
                        {
                            found = true;
                            break;
                        }
                if (found) matches ~= index;
            }
            else if (session.archived) archived ~= index;
            else if (session.pinned) pinned ~= index;
            else recent ~= index;
        }

        void section(string title, size_t[] indices, bool header)
        {
            if (header)
                rows ~= Row(true, "", title ~ "  (" ~ to!string(indices.length) ~ ")");
            foreach (index; indices)
            {
                auto session = store.sessions[index];
                auto preview = sessionPreview(session);
                const stamp = shortTime(session.updatedAt);
                if (stamp.length) preview ~= "  ·  " ~ stamp;
                if (needle.length && session.archived) preview ~= "  ·  Archived";
                rows ~= Row(false, session.id, sessionTitle(session), preview,
                    session.id == store.activeId, session.archived, session.pinned, session.name);
            }
        }

        if (needle.length)
        {
            section("Search results", matches, true);
            if (!matches.length) rows ~= Row(true, "", "No conversations match");
            return;
        }
        if (pinned.length) section("Pinned", pinned, true);
        if (recent.length) section("Recent", recent, pinned.length || archived.length);
        if (archived.length) section("Archived", archived, true);
    }

    static Rail summarize(ref SessionStore store)
    {
        Rail result;
        result.activeId = store.activeId;
        result.search = store.search;
        buildRows(store, result.rows);
        return result;
    }

    static Rail readRail()
    {
        auto store = loadStore(true);
        return summarize(store);
    }

    final class Reader : RailSource
    {
        private FileSnapshot!Rail watch;
        private LiteSession deleted;
        private string path;

        this() { path = sessionsPath(); }
        override bool pending() const { return watch.pending; }
        override void finish() { watch.finish(); }
        override bool poll(ref Rail current)
        {
            return watch.poll(path, &readRail, current, 50);
        }

        override bool edit(RailAction action, string id, string name, ref Rail current)
        {
            auto next = loadStore(true);
            const index = sessionIndex(next, id);
            if (action != RailAction.undo && index < 0) return false;
            LiteSession removed;
            final switch (action)
            {
                case RailAction.pin:
                    next.sessions[index].pinned = !next.sessions[index].pinned;
                    break;
                case RailAction.archive:
                    next.sessions[index].archived = !next.sessions[index].archived;
                    break;
                case RailAction.duplicate:
                    const source = next.sessions[index];
                    auto duplicate = makeSession(sessionTitle(source) ~ " copy");
                    duplicate.messages = source.messages.dup;
                    duplicate.draft = source.draft;
                    duplicate.model = source.model;
                    duplicate.thinkingOn = source.thinkingOn;
                    duplicate.thinkingSet = source.thinkingSet;
                    duplicate.providerHistory = source.providerHistory;
                    next.sessions ~= duplicate;
                    next.activeId = duplicate.id;
                    break;
                case RailAction.rename:
                    name = name.strip;
                    if (!name.length) return false;
                    next.sessions[index].name = name;
                    break;
                case RailAction.remove:
                    removed = next.sessions[index];
                    next.sessions = next.sessions[0 .. index] ~ next.sessions[index + 1 .. $];
                    if (!next.sessions.length) next.sessions ~= makeSession();
                    if (sessionIndex(next, next.activeId) < 0)
                        next.activeId = next.sessions[0].id;
                    break;
                case RailAction.undo:
                    if (!deleted.id.length || sessionIndex(next, deleted.id) >= 0)
                        return false;
                    next.sessions ~= deleted;
                    break;
            }
            saveStore(next);
            if (action == RailAction.remove || action == RailAction.undo)
                deleted = removed;
            current = summarize(next);
            return true;
        }
    }

    return new Reader();
}

string saveScroll(int scroll)
{
    import std.json : JSONValue;
    JSONValue document;
    document["scroll"] = JSONValue(scroll);
    return document.toString();
}

void restoreScroll(string state, ref int scroll)
{
    import std.json : JSONType, parseJSON;
    const document = parseJSON(state);
    if (auto value = "scroll" in document.object)
        if (value.type == JSONType.integer)
            scroll = cast(int) value.integer;
}
