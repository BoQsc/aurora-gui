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
    string time, stamp, marker;
    string workspace;
}

struct Destination
{
    string id, name, path;
}

struct Rail
{
    Row[] rows;
    string activeId;
    string search;
    Destination[] destinations;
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
    import opencodelite.store : LiteSession, SessionStore, StoreView, loadStore,
        duplicateChat, includesChat, removeChat, saveStore, searchSnippet, sessionIndex,
        sessionsPath, sessionTitle;
    import opencodelite.projects : projectsPath, readProjects;
    import std.conv : to;
    import std.path : baseName;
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
        import std.datetime : Clock, Date, days;
        import opencodelite.store : stampKey, dayLabel;
        import std.algorithm.sorting : sort;
        const now = cast(Date) Clock.currTime();
        const today = now.toISOExtString();
        const yesterday = (now - days(1)).toISOExtString();
        const needle = store.search.strip;
        Row[] items;
        const active = sessionIndex(store, store.activeId);
        const workspace = active >= 0 ? store.sessions[active].workspace : "";
        foreach (index, ref session; store.sessions)
        {
            if (!includesChat(store, session)) continue;
            auto preview = needle.length ? searchSnippet(session, needle) : "";
            if (needle.length && !preview.length) continue;
            string marker;
            if (session.archived && needle.length) marker = "Archive";
            else if (session.workspace.length && session.workspace.toLower != workspace.toLower)
                marker = baseName(session.workspace);
            else if (session.draft.strip.length) marker = "Draft";
            items ~= Row(false, session.id, sessionTitle(session), preview,
                session.id == store.activeId, session.archived, session.pinned, session.name,
                shortTime(session.updatedAt), stampKey(session.updatedAt), marker, session.workspace);
        }
        import opencodelite.links : railTitles;
        foreach (link; railTitles(store))
            items ~= Row(false, "pro/" ~ link.id, link.title, "", false, false, false,
                "", shortTime(link.stamp), stampKey(link.stamp));
        items.sort!((a,b) => a.pinned != b.pinned ? a.pinned : a.stamp > b.stamp);
        string previous;
        foreach (ref row; items)
        {
            const label = needle.length ? "Search results" :
                store.archiveView ? "Archived" :
                row.pinned ? "Pinned" : dayLabel(row.stamp, today, yesterday);
            if (label != previous)
            {
                rows ~= Row(true, "", label);
                previous = label;
            }
            rows ~= row;
        }
        if (!items.length && needle.length) rows ~= Row(true, "", "No conversations match");
        else if (!items.length && store.archiveView) rows ~= Row(true, "", "No archived chats");
    }

    static Rail summarize(ref SessionStore store)
    {
        Rail result;
        result.activeId = store.activeId;
        result.search = store.search;
        buildRows(store, result.rows);
        try
        {
            foreach (ref project; readProjects(projectsPath()).items)
                result.destinations ~= Destination(project.id, project.name, project.path);
        }
        catch (Exception) { } // Local chats remain usable while the list is unavailable.
        return result;
    }

    static Rail readRail()
    {
        auto store = loadStore(true, StoreView.rail);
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
                    auto duplicate = duplicateChat(next.sessions[index]);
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
                    removeChat(next, index);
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
