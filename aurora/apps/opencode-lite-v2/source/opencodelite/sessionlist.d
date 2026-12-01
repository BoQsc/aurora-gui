module opencodelite.sessionlist;

import aurora : Point, Rect, Size, Widget;
import aurora.icons : IconKind;
import aurora.layout : VBox;
import aurora.types : Insets;
import aurora.widgets.button : Button;
import aurora.widgets.contextmenu : ContextMenuItem, showContextMenu;
import aurora.widgets.label : Label;
import aurora.widgets.listview : ListItem, ListView;
import aurora.widgets.popup : PopupOverlay, PopupPlacement, showPopup;
import aurora.widgets.texteditor : TextField;
import aurorahost.component : ComponentContext, ComponentFactory;
import opencodelite.store : LiteSession, SessionStore, activeSessionId,
    loadStore, makeSession, saveStore, sessionPreview, sessionTitle,
    sessionsPath;
import std.conv : to;
import std.datetime : SysTime;
import std.file : exists, timeLastModified;
import std.json : JSONValue;
import std.string : indexOf, lastIndexOf, strip, toLower;

private string shortTime(string value)
{
    if (value.length == 0)
        return "";
    const space = lastIndexOf(value, ' ');
    auto text = space >= 0 ? value[space + 1 .. $] : value;
    const dot = indexOf(text, '.');
    if (dot > 0)
        text = text[0 .. dot];
    return text.length > 5 ? text[0 .. 5] : text;
}

/// First line of the session that actually contains the query, so a search row
/// points at the matching text instead of the unrelated latest message.
private string matchSnippet(const ref LiteSession session, string needle)
{
    foreach (message; session.messages)
    {
        const haystack = message.content.toLower;
        const at = haystack.indexOf(needle);
        if (at < 0)
            continue;
        size_t start = at;
        while (start > 0 && message.content[start - 1] != '\n')
            --start;
        size_t end = at;
        while (end < message.content.length && message.content[end] != '\n')
            ++end;
        auto line = message.content[start .. end].strip;
        if (line.length == 0)
            continue;
        if (line.length > 72)
            line = line[0 .. 72] ~ "…";
        return (message.role == "user" ? "You: " : "") ~ line;
    }
    return "";
}

/// Live session rail. The controller writes sessions.json; this widget renders
/// it and dispatches stable session actions back to the controller.
final class SessionListView : ListView
{
    private ComponentContext _context;
    private string _path;
    private SysTime _stamp;
    private string[] _ids;

    this(ComponentContext context)
    {
        _context = context;
        setActivateOnSingleClick(true);
        setRowHeight(58);
        setShowBorder(false);
        onActivated = delegate(int index)
        {
            if (index >= 0 && index < cast(int) _ids.length)
                _context.dispatchAction("session-select:" ~ _ids[cast(size_t) index]);
        };
        onContextMenuRequested = delegate(int index, Point at)
        {
            if (index < 0 || index >= cast(int) _ids.length)
                return;
            const id = _ids[cast(size_t) index];
            bool pinned;
            bool archived;
            foreach (session; loadStore().sessions)
                if (session.id == id)
                {
                    pinned = session.pinned;
                    archived = session.archived;
                }
            showContextMenu(this, at, [
                ContextMenuItem.command(pinned ? "Unpin session"
                    : "Pin session", delegate() { togglePin(id); }),
                ContextMenuItem.command(archived ? "Unarchive session"
                    : "Archive session", delegate() { toggleArchive(id); }),
                ContextMenuItem.command("Duplicate session",
                    delegate() { duplicateSession(id); }),
                ContextMenuItem.command("Rename session",
                    delegate() { openRename(id); }),
                ContextMenuItem.command("Delete session",
                    delegate() { openDelete(id); })
            ]);
        };
        reload(true);
    }

    private void duplicateSession(string id)
    {
        auto store = loadStore();
        const index = sessionIndex(store, id);
        if (index < 0)
            return;
        const source = store.sessions[cast(size_t) index];
        auto duplicate = makeFreshSession();
        duplicate.name = sessionTitle(source) ~ " copy";
        duplicate.messages = source.messages.dup;
        duplicate.draft = source.draft;
        duplicate.model = source.model;
        duplicate.thinkingOn = source.thinkingOn;
        duplicate.thinkingSet = source.thinkingSet;
        duplicate.providerHistory = source.providerHistory;
        store.sessions ~= duplicate;
        store.activeId = duplicate.id;
        saveStore(store);
        _context.dispatchAction("session-changed");
    }

    private void togglePin(string id)
    {
        auto store = loadStore();
        foreach (ref session; store.sessions)
            if (session.id == id)
            {
                session.pinned = !session.pinned;
                break;
            }
        saveStore(store);
        _context.dispatchAction("session-changed");
    }

    private void toggleArchive(string id)
    {
        auto store = loadStore();
        foreach (ref session; store.sessions)
            if (session.id == id)
            {
                session.archived = !session.archived;
                break;
            }
        saveStore(store);
        _context.dispatchAction("session-changed");
    }

    private void reload(bool force = false)
    {
        if (!force)
        {
            try
            {
                if (_stamp != SysTime.init &&
                    timeLastModified(_path) == _stamp)
                    return;
            }
            catch (Exception)
            {
            }
        }
        _path = sessionsPathForRead();
        try
        {
            if (exists(_path))
                _stamp = timeLastModified(_path);
        }
        catch (Exception)
        {
            _stamp = SysTime.init;
        }
        auto store = loadStore();
        _ids.length = 0;
        ListItem[] items;
        int selected = -1;
        const search = store.search.strip;
        if (search.length > 0)
        {
            const needle = search.toLower;
            LiteSession[] matches;
            foreach (session; store.sessions)
            {
                bool found = sessionTitle(session).toLower.indexOf(needle) >= 0;
                if (!found)
                    foreach (message; session.messages)
                        if (message.content.toLower.indexOf(needle) >= 0)
                        {
                            found = true;
                            break;
                        }
                if (found)
                    matches ~= session;
            }
            int pinnedCount;
            int archivedCount;
            foreach (session; store.sessions)
            {
                if (session.pinned)
                    ++pinnedCount;
                if (session.archived)
                    ++archivedCount;
            }
            const recentCount = cast(int) store.sessions.length -
                pinnedCount - archivedCount;
            const context = to!string(store.sessions.length) ~ " total  ·  " ~
                to!string(pinnedCount) ~ " pinned  ·  " ~
                to!string(recentCount) ~ " recent  ·  " ~
                to!string(archivedCount) ~ " archived";
            _ids ~= "";
            items ~= ListItem("Search results  (" ~ to!string(matches.length) ~ ")",
                IconKind.none, context);
            if (matches.length == 0)
            {
                _ids ~= "";
                items ~= ListItem("No conversations match", IconKind.none,
                    "Try another term or clear search");
            }
            else
                foreach (session; matches)
                {
                    _ids ~= session.id;
                    auto preview = sessionPreview(session);
                    const snippet = matchSnippet(session, needle);
                    if (snippet.length > 0)
                        preview = snippet;
                    if (session.archived)
                        preview ~= "  ·  Archived";
                    const stamp = shortTime(session.updatedAt);
                    if (stamp.length > 0)
                        preview ~= "  ·  " ~ stamp;
                    items ~= ListItem(sessionTitle(session), IconKind.none, preview);
                    if (session.id == activeSessionId(store))
                        selected = cast(int) items.length - 1;
                }
            setItems(items);
            setSelectedIndex(items.length == 0 ? -1 : selected, false, false);
            return;
        }
        LiteSession[] pinned;
        LiteSession[] recent;
        LiteSession[] archived;
        foreach (session; store.sessions)
        {
            if (session.archived)
                archived ~= session;
            else if (session.pinned)
                pinned ~= session;
            else
                recent ~= session;
        }
        void addSection(string title, LiteSession[] sessions,
            bool showHeader = true)
        {
            if (sessions.length == 0)
                return;
            if (showHeader)
            {
                _ids ~= "";
                items ~= ListItem(title ~ "  (" ~
                    to!string(sessions.length) ~ ")", IconKind.none, "");
            }
            foreach (session; sessions)
            {
                _ids ~= session.id;
                auto preview = sessionPreview(session);
                const stamp = shortTime(session.updatedAt);
                if (stamp.length > 0)
                    preview ~= "  ·  " ~ stamp;
                items ~= ListItem(sessionTitle(session), IconKind.none,
                    preview);
                if (session.id == activeSessionId(store))
                    selected = cast(int) items.length - 1;
            }
        }
        addSection("Pinned", pinned);
        addSection("Recent", recent, pinned.length > 0 || archived.length > 0);
        addSection("Archived", archived);
        setItems(items);
        setSelectedIndex(items.length == 0 ? -1 : selected, false, false);
    }

    protected override void onTick(double deltaSeconds)
    {
        reload();
    }

    private void openRename(string id)
    {
        auto store = loadStore();
        auto panel = new VBox(8, Insets(14));
        panel.layoutHints().preferredWidth = 340;
        panel.layoutHints().preferredHeight = 150;
        auto title = panel.add(new Label("Rename session"));
        title.setScale(2);
        auto field = panel.add(new TextField());
        field.layoutHints().preferredHeight = 34;
        foreach (session; store.sessions)
            if (session.id == id)
                field.setText(session.name);
        auto actions = panel.add(new Button("Rename"));
        auto cancel = panel.add(new Button("Cancel"));
        PopupOverlay popup;
        cancel.onClick = delegate()
        {
            if (popup !is null) popup.dismiss();
        };
        actions.onClick = delegate()
        {
            const name = field.textUtf8().strip;
            if (name.length == 0)
                return;
            foreach (ref session; store.sessions)
                if (session.id == id)
                {
                    session.name = name;
                    break;
                }
            saveStore(store);
            if (popup !is null) popup.dismiss();
            _context.dispatchAction("session-changed");
        };
        popup = showPopup(this, Rect(0, 0, 1, 1), panel,
            PopupPlacement.centered, Size(360, 180));
    }

    private void openDelete(string id)
    {
        auto store = loadStore();
        auto panel = new VBox(8, Insets(14));
        panel.layoutHints().preferredWidth = 340;
        panel.layoutHints().preferredHeight = 140;
        auto title = panel.add(new Label("Delete this session?"));
        title.setScale(2);
        auto hint = panel.add(new Label(
            "The transcript is removed from this device."));
        hint.setScale(1);
        auto remove = panel.add(new Button("Delete"));
        remove.setAccent(true);
        auto cancel = panel.add(new Button("Cancel"));
        PopupOverlay popup;
        cancel.onClick = delegate()
        {
            if (popup !is null) popup.dismiss();
        };
        remove.onClick = delegate()
        {
            SessionStore next;
            next.activeId = store.activeId;
            foreach (session; store.sessions)
                if (session.id != id)
                    next.sessions ~= session;
            if (next.sessions.length == 0)
            {
                auto fresh = makeFreshSession();
                next.sessions ~= fresh;
                next.activeId = fresh.id;
            }
            else if (sessionIndex(next, next.activeId) < 0)
                next.activeId = next.sessions[0].id;
            saveStore(next);
            if (popup !is null) popup.dismiss();
            _context.dispatchAction("session-changed");
            showUndo(store);
        };
        popup = showPopup(this, Rect(0, 0, 1, 1), panel,
            PopupPlacement.centered, Size(360, 170));
    }

    private void showUndo(SessionStore previous)
    {
        auto panel = new VBox(8, Insets(14));
        panel.layoutHints().preferredWidth = 340;
        panel.layoutHints().preferredHeight = 150;
        auto title = panel.add(new Label("Session deleted"));
        title.setScale(1);
        auto hint = panel.add(new Label(
            "Undo restores the transcript."));
        hint.setScale(1);
        auto undo = panel.add(new Button("Undo"));
        undo.setAccent(true);
        auto close = panel.add(new Button("Dismiss"));
        PopupOverlay popup;
        close.onClick = delegate()
        {
            if (popup !is null)
                popup.dismiss();
        };
        undo.onClick = delegate()
        {
            saveStore(previous);
            if (popup !is null)
                popup.dismiss();
            _context.dispatchAction("session-changed");
        };
        popup = showPopup(this, Rect(0, 0, 1, 1), panel,
            PopupPlacement.centered, Size(360, 190));
    }

    private static int sessionIndex(ref SessionStore store, string id)
    {
        foreach (index, session; store.sessions)
            if (session.id == id)
                return cast(int) index;
        return -1;
    }

    private static string sessionsPathForRead() { return sessionsPath(); }
}

private LiteSession makeFreshSession()
{
    return makeSession();
}

ComponentFactory sessionListFactory()
{
    return delegate(ComponentContext context, JSONValue props)
    {
        return new SessionListView(context);
    };
}
