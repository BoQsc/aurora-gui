module sessions_module;

import aurorahost.ui_module_abi;
import opencodelite.store : LiteSession, SessionStore, activeSessionId,
    loadStore, makeSession, saveStore, sessionIndex, sessionPreview,
    sessionTitle, sessionsPath;
import std.algorithm : canFind, max;
import std.conv : to;
import std.datetime : SysTime;
import std.file : exists, timeLastModified;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : fromStringz, indexOf, lastIndexOf, splitLines, startsWith,
    strip, toLower, toStringz;

private struct Row
{
    bool header;
    string id;
    string title;
    string preview;
    bool selected;
    bool archived;
}

private struct Hit
{
    int kind; // 1 row, 2 menu, 3 rename, 4 rename cancel, 5 delete,
              // 6 delete cancel, 7 undo, 8 dismiss
    int x, y, width, height;
    string data;
}

private struct MenuEntry
{
    string label;
    string action;
}

private enum int RowHeight = 58;
private enum int HeaderHeight = 24;

private __gshared const(HostApi)* host;
private __gshared SessionStore store;
private __gshared SessionStore undoStore;
private __gshared SysTime storeStamp;
private __gshared int scrollY;
private __gshared string stateText;
private __gshared Row[] rows;
private __gshared Hit[] hits;
private __gshared MenuEntry[] menu;
private __gshared bool menuOpen;
private __gshared int menuX;
private __gshared int menuY;
private __gshared int popup; // 0 none, 1 rename, 2 delete, 3 undo
private __gshared string renameId;
private __gshared string renameText;
private __gshared string deleteId;
private __gshared bool initialized;

private uint color(string name, uint fallback)
{
    if (host !is null && host.color !is null)
    {
        const value = host.color(cast(void*) host.context, name.ptr);
        if (value != 0)
            return value;
    }
    return fallback;
}

private void dispatch(string action)
{
    if (host !is null && host.dispatch !is null && action.length > 0)
        host.dispatch(cast(void*) host.context, toStringz(action));
}

private void log(string message)
{
    if (host !is null && host.log !is null)
        host.log(cast(void*) host.context, toStringz(message));
}

private void text(CanvasApi* canvas, int x, int y, int width, int height,
    string value, uint argb, int pixelSize, ModuleAlignment alignment)
{
    if (canvas is null || canvas.text is null || value.length == 0)
        return;
    canvas.text(canvas.context, x, y, width, height, toStringz(value), argb,
        pixelSize, cast(int) alignment, 0, 0);
}

private string shortTime(string value)
{
    const space = value.lastIndexOf(' ');
    const token = space >= 0 && space + 1 < value.length
        ? value[space + 1 .. $] : value;
    if (token.length >= 5 && token[2] == ':')
        return token[0 .. 5];
    return token;
}

private void addHit(int kind, int x, int y, int width, int height,
    string data = "")
{
    if (width > 0 && height > 0)
        hits ~= Hit(kind, x, y, width, height, data);
}

private bool contains(const Hit hit, int x, int y)
{
    return x >= hit.x && y >= hit.y && x < hit.x + hit.width &&
        y < hit.y + hit.height;
}

private void requestCursor(int kind)
{
    if (host !is null && host.setCursor !is null)
        host.setCursor(cast(void*) host.context, kind);
}

private void updateCursor(int x, int y)
{
    foreach (hit; hits)
        if (hit.kind == 9 && contains(hit, x, y))
        {
            requestCursor(2);
            return;
        }
    foreach (hit; hits)
        if (contains(hit, x, y))
        {
            requestCursor(1);
            return;
        }
    requestCursor(0);
}

private bool reloadStore(bool force = false)
{
    const path = sessionsPath();
    if (!exists(path))
        return false;
    SysTime stamp;
    try
        stamp = timeLastModified(path);
    catch (Exception)
        return false;
    if (!force && stamp == storeStamp)
        return false;
    storeStamp = stamp;
    try
    {
        store = loadStore();
        return true;
    }
    catch (Exception error)
    {
        log("session rail reload failed: " ~ error.msg);
        return false;
    }
}

private void buildRows()
{
    rows = null;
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
        Row header;
        header.header = true;
        header.title = "Search results  (" ~ to!string(matches.length) ~ ")";
        rows ~= header;
        if (matches.length == 0)
        {
            Row empty;
            empty.header = true;
            empty.title = "No conversations match";
            rows ~= empty;
            return;
        }
        foreach (session; matches)
        {
            Row row;
            row.id = session.id;
            row.title = sessionTitle(session);
            row.preview = sessionPreview(session);
            const stamp = shortTime(session.updatedAt);
            if (stamp.length > 0)
                row.preview ~= "  ·  " ~ stamp;
            if (session.archived)
                row.preview ~= "  ·  Archived";
            row.selected = session.id == store.activeId;
            row.archived = session.archived;
            rows ~= row;
        }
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

    void addSection(string title, LiteSession[] sessions, bool showHeader)
    {
        if (sessions.length == 0)
            return;
        if (showHeader)
        {
            Row header;
            header.header = true;
            header.title = title ~ "  (" ~ to!string(sessions.length) ~ ")";
            rows ~= header;
        }
        foreach (session; sessions)
        {
            Row row;
            row.id = session.id;
            row.title = sessionTitle(session);
            row.preview = sessionPreview(session);
            const stamp = shortTime(session.updatedAt);
            if (stamp.length > 0)
                row.preview ~= "  ·  " ~ stamp;
            row.selected = session.id == store.activeId;
            row.archived = session.archived;
            rows ~= row;
        }
    }

    addSection("Pinned", pinned, true);
    addSection("Recent", recent, pinned.length > 0 || archived.length > 0);
    addSection("Archived", archived, true);
}

private int totalHeight()
{
    int height;
    foreach (row; rows)
        height += row.header ? HeaderHeight : RowHeight;
    return height;
}

private int maxScroll(int height)
{
    return max(0, totalHeight() - height);
}

private void drawRow(CanvasApi* canvas, Row row, int y, int width)
{
    if (row.header)
    {
        text(canvas, 10, y, width - 20, HeaderHeight, row.title,
            color("$faint", 0xff5f6878), 11, ModuleAlignment.left);
        return;
    }
    if (row.selected)
    {
        canvas.roundedRect(canvas.context, 4, y + 3, width - 8,
            RowHeight - 6, 8, color("$railSelection", 0xff223a5e),
            color("$railSelection", 0xff223a5e), 1);
        canvas.fillRect(canvas.context, 4, y + 8, 3, RowHeight - 16,
            color("$accent", 0xff4f8cff));
    }
    const titleColor = row.archived ? color("$faint", 0xff5f6878)
        : color("$text", 0xffe8ecf4);
    text(canvas, 16, y + 7, width - 32, 20, row.title, titleColor, 13,
        ModuleAlignment.left);
    text(canvas, 16, y + 28, width - 32, 20, row.preview,
        color("$muted", 0xff8b94a7), 11, ModuleAlignment.left);
    addHit(1, 0, y, width, RowHeight, row.id);
}

private void drawMenu(CanvasApi* canvas, int width, int height)
{
    if (!menuOpen)
        return;
    const itemHeight = 26;
    const menuWidth = 200;
    const menuHeight = cast(int) menu.length * itemHeight + 8;
    int x = menuX;
    int y = menuY;
    if (x + menuWidth > width)
        x = max(0, width - menuWidth);
    if (y + menuHeight > height)
        y = max(0, height - menuHeight);
    canvas.roundedRect(canvas.context, x, y, menuWidth, menuHeight, 10,
        color("$panelRaised", 0xff151b25), color("$border", 0xff3a3a45), 1);
    foreach (index, entry; menu)
    {
        const itemY = y + 4 + cast(int) index * itemHeight;
        text(canvas, x + 12, itemY, menuWidth - 24, itemHeight, entry.label,
            color("$text", 0xffe8ecf4), 13, ModuleAlignment.left);
        addHit(2, x + 4, itemY, menuWidth - 8, itemHeight, entry.action);
    }
}

private void drawPopup(CanvasApi* canvas, int width, int height)
{
    if (popup == 0)
        return;
    const popupWidth = 340;
    const popupHeight = popup == 1 ? 150 : 140;
    const x = (width - popupWidth) / 2;
    const y = (height - popupHeight) / 2;
    canvas.roundedRect(canvas.context, x, y, popupWidth, popupHeight, 12,
        color("$panel", 0xff12151d), color("$border", 0xff3a3a45), 1);
    if (popup == 1)
    {
        text(canvas, x + 14, y + 12, popupWidth - 28, 22,
            "Rename session", color("$text", 0xffe8ecf4), 16,
            ModuleAlignment.left);
        canvas.roundedRect(canvas.context, x + 14, y + 44, popupWidth - 28,
            34, 8, color("$canvas", 0xff0f1117),
            color("$accent", 0xff4f8cff), 1);
        text(canvas, x + 22, y + 44, popupWidth - 44, 34,
            renameText ~ "|", color("$text", 0xffe8ecf4), 13,
            ModuleAlignment.left);
        addHit(9, x + 14, y + 44, popupWidth - 28, 34);
        canvas.roundedRect(canvas.context, x + 14, y + 94, 100, 32, 8,
            color("$accentStrong", 0xff4f8cff),
            color("$accentStrong", 0xff4f8cff), 1);
        text(canvas, x + 14, y + 94, 100, 32, "Rename",
            color("$white", 0xffffffff), 13, ModuleAlignment.center);
        addHit(3, x + 14, y + 94, 100, 32);
        text(canvas, x + 124, y + 94, 90, 32, "Cancel",
            color("$muted", 0xff8b94a7), 13, ModuleAlignment.center);
        addHit(4, x + 124, y + 94, 90, 32);
    }
    else if (popup == 2)
    {
        text(canvas, x + 14, y + 14, popupWidth - 28, 24,
            "Delete this session?", color("$text", 0xffe8ecf4), 16,
            ModuleAlignment.left);
        text(canvas, x + 14, y + 42, popupWidth - 28, 40,
            "The transcript is removed from this device.",
            color("$muted", 0xff8b94a7), 12, ModuleAlignment.left);
        canvas.roundedRect(canvas.context, x + 14, y + 94, 100, 32, 8,
            color("$danger", 0xffe87e7e), color("$danger", 0xffe87e7e), 1);
        text(canvas, x + 14, y + 94, 100, 32, "Delete",
            color("$white", 0xffffffff), 13, ModuleAlignment.center);
        addHit(5, x + 14, y + 94, 100, 32);
        text(canvas, x + 124, y + 94, 90, 32, "Cancel",
            color("$muted", 0xff8b94a7), 13, ModuleAlignment.center);
        addHit(6, x + 124, y + 94, 90, 32);
    }
    else
    {
        text(canvas, x + 14, y + 14, popupWidth - 28, 24,
            "Session deleted", color("$text", 0xffe8ecf4), 14,
            ModuleAlignment.left);
        text(canvas, x + 14, y + 42, popupWidth - 28, 40,
            "Undo restores the transcript.", color("$muted", 0xff8b94a7),
            12, ModuleAlignment.left);
        canvas.roundedRect(canvas.context, x + 14, y + 94, 90, 32, 8,
            color("$accentStrong", 0xff4f8cff),
            color("$accentStrong", 0xff4f8cff), 1);
        text(canvas, x + 14, y + 94, 90, 32, "Undo",
            color("$white", 0xffffffff), 13, ModuleAlignment.center);
        addHit(7, x + 14, y + 94, 90, 32);
        text(canvas, x + 114, y + 94, 90, 32, "Dismiss",
            color("$muted", 0xff8b94a7), 13, ModuleAlignment.center);
        addHit(8, x + 114, y + 94, 90, 32);
    }
}

export extern(C) int aurora_ui_module_version()
{
    return ModuleAbiVersion;
}

export extern(C) int aurora_ui_module_init(const(HostApi)* api)
{
    host = api;
    reloadStore(true);
    initialized = true;
    return 0;
}

export extern(C) void aurora_ui_module_shutdown()
{
}

export extern(C) const(char)* aurora_ui_module_state()
{
    JSONValue document;
    document["scroll"] = JSONValue(scrollY);
    stateText = document.toString();
    return toStringz(stateText);
}

export extern(C) void aurora_ui_module_restore(const(char)* state)
{
    if (state is null)
        return;
    try
    {
        const document = parseJSON(fromStringz(state).idup);
        if (auto value = "scroll" in document.object)
            if (value.type == JSONType.integer)
                scrollY = cast(int) value.integer;
    }
    catch (Exception error)
    {
        log("session state restore failed: " ~ error.msg);
    }
}

export extern(C) int aurora_ui_module_tick(double delta)
{
    return reloadStore(false) ? 1 : 0;
}

export extern(C) void aurora_ui_module_paint(const(CanvasApi)* api,
    int width, int height)
{
    if (api is null || width <= 0 || height <= 0)
        return;
    auto canvas = cast(CanvasApi*) api;
    if (!initialized)
        reloadStore(true);
    buildRows();
    const maximum = maxScroll(height);
    if (scrollY < 0)
        scrollY = 0;
    if (scrollY > maximum)
        scrollY = maximum;
    hits = null;
    canvas.fillRect(canvas.context, 0, 0, width, height,
        color("$panel", 0xff12151d));
    int y = 0;
    foreach (row; rows)
    {
        const top = y - scrollY;
        if (top + (row.header ? HeaderHeight : RowHeight) > 0 && top < height)
            drawRow(canvas, row, top, width);
        y += row.header ? HeaderHeight : RowHeight;
    }
    if (totalHeight() == 0)
        text(canvas, 12, 12, width - 24, 22, "No conversations",
            color("$muted", 0xff8b94a7), 12, ModuleAlignment.left);
    drawMenu(canvas, width, height);
    drawPopup(canvas, width, height);
}

private void openMenu(int x, int y, string id)
{
    bool pinned;
    bool archived;
    foreach (session; store.sessions)
        if (session.id == id)
        {
            pinned = session.pinned;
            archived = session.archived;
        }
    menu = null;
    menu ~= MenuEntry(pinned ? "Unpin session" : "Pin session",
        "pin:" ~ id);
    menu ~= MenuEntry(archived ? "Unarchive session" : "Archive session",
        "archive:" ~ id);
    menu ~= MenuEntry("Duplicate session", "duplicate:" ~ id);
    menu ~= MenuEntry("Rename session", "rename:" ~ id);
    menu ~= MenuEntry("Delete session", "delete:" ~ id);
    menuOpen = true;
    menuX = x;
    menuY = y;
}

private void saveAndRefresh(ref SessionStore next)
{
    store = next;
    saveStore(store);
    dispatch("session-changed");
}

private void action(string value)
{
    if (value.startsWith("pin:"))
    {
        auto next = loadStore();
        const id = value["pin:".length .. $];
        foreach (ref session; next.sessions)
            if (session.id == id)
                session.pinned = !session.pinned;
        saveAndRefresh(next);
    }
    else if (value.startsWith("archive:"))
    {
        auto next = loadStore();
        const id = value["archive:".length .. $];
        foreach (ref session; next.sessions)
            if (session.id == id)
                session.archived = !session.archived;
        saveAndRefresh(next);
    }
    else if (value.startsWith("duplicate:"))
    {
        auto next = loadStore();
        const id = value["duplicate:".length .. $];
        const index = sessionIndex(next, id);
        if (index >= 0)
        {
            const source = next.sessions[cast(size_t) index];
            auto duplicate = makeSession(sessionTitle(source) ~ " copy");
            duplicate.messages = source.messages.dup;
            duplicate.draft = source.draft;
            duplicate.model = source.model;
            duplicate.thinkingOn = source.thinkingOn;
            duplicate.thinkingSet = source.thinkingSet;
            duplicate.providerHistory = source.providerHistory;
            next.sessions ~= duplicate;
            next.activeId = duplicate.id;
            saveAndRefresh(next);
        }
    }
    else if (value.startsWith("rename:"))
    {
        renameId = value["rename:".length .. $];
        renameText = "";
        foreach (session; store.sessions)
            if (session.id == renameId)
                renameText = session.name;
        popup = 1;
        menuOpen = false;
    }
    else if (value.startsWith("delete:"))
    {
        deleteId = value["delete:".length .. $];
        popup = 2;
        menuOpen = false;
    }
}

private void commitRename()
{
    const name = renameText.strip;
    if (name.length == 0)
    {
        popup = 0;
        return;
    }
    auto next = loadStore();
    foreach (ref session; next.sessions)
        if (session.id == renameId)
        {
            session.name = name;
            break;
        }
    saveAndRefresh(next);
    popup = 0;
}

private void commitDelete()
{
    auto previous = loadStore();
    SessionStore next;
    next.activeId = previous.activeId;
    foreach (session; previous.sessions)
        if (session.id != deleteId)
            next.sessions ~= session;
    if (next.sessions.length == 0)
    {
        auto fresh = makeSession();
        next.sessions ~= fresh;
        next.activeId = fresh.id;
    }
    else if (sessionIndex(next, next.activeId) < 0)
        next.activeId = next.sessions[0].id;
    undoStore = previous;
    saveAndRefresh(next);
    popup = 3;
}

private char keyChar(int key, uint modifiers)
{
    if (key >= 26 && key <= 51)
    {
        char value = cast(char) ('a' + key - 26);
        if (modifiers & ModuleModifier.shift)
            value = cast(char) (value - 'a' + 'A');
        return value;
    }
    if (key >= 16 && key <= 25)
    {
        if (modifiers & ModuleModifier.shift)
        {
            const shifted = ")!@#$%^&*("[key - 16];
            return shifted;
        }
        return cast(char) ('0' + key - 16);
    }
    if (key == ModuleKey.space)
        return ' ';
    if (key == 64) // minus
        return '-';
    if (key == 73) // period
        return '.';
    return 0;
}

export extern(C) int aurora_ui_module_input(int kind, int x, int y,
    int button, int wheel, int width, int height, int key, uint modifiers)
{
    if (kind == ModuleInputKind.pointerMove)
    {
        updateCursor(x, y);
        return 0;
    }
    if (popup != 0)
    {
        if (kind == ModuleInputKind.keyDown && popup == 1)
        {
            if (key == ModuleKey.enter)
                commitRename();
            else if (key == ModuleKey.escape)
                popup = 0;
            else if (key == ModuleKey.backspace)
            {
                if (renameText.length > 0)
                    renameText = renameText[0 .. $ - 1];
            }
            else
            {
                const character = keyChar(key, modifiers);
                if (character != 0)
                    renameText ~= character;
            }
            return 1;
        }
        if (kind == ModuleInputKind.pointerDown && button == 1)
        {
            foreach (hit; hits)
                if (contains(hit, x, y))
                {
                    if (hit.kind == 3)
                        commitRename();
                    else if (hit.kind == 4)
                        popup = 0;
                    else if (hit.kind == 5)
                        commitDelete();
                    else if (hit.kind == 6)
                        popup = 0;
                    else if (hit.kind == 7 && undoStore.sessions.length > 0)
                    {
                        store = undoStore;
                        saveStore(store);
                        dispatch("session-changed");
                        popup = 0;
                    }
                    else if (hit.kind == 8)
                        popup = 0;
                    return 1;
                }
        }
        return 0;
    }
    if (menuOpen)
    {
        if (kind == ModuleInputKind.pointerDown && button == 1)
        {
            foreach (hit; hits)
                if (hit.kind == 2 && contains(hit, x, y))
                {
                    menuOpen = false;
                    action(hit.data);
                    return 1;
                }
            menuOpen = false;
            return 1;
        }
        menuOpen = false;
        return 0;
    }
    if (kind == ModuleInputKind.wheel)
    {
        scrollY += wheel * 40;
        return 1;
    }
    if (kind == ModuleInputKind.keyDown)
    {
        switch (key)
        {
            case ModuleKey.pageUp:
                scrollY -= max(120, height * 3 / 4);
                return 1;
            case ModuleKey.pageDown:
                scrollY += max(120, height * 3 / 4);
                return 1;
            case ModuleKey.home:
                scrollY = 0;
                return 1;
            case ModuleKey.end:
                scrollY = totalHeight();
                return 1;
            default:
                return 0;
        }
    }
    if (kind == ModuleInputKind.pointerDown && button == 1)
    {
        foreach (hit; hits)
            if (hit.kind == 1 && contains(hit, x, y))
            {
                dispatch("session-select:" ~ hit.data);
                return 1;
            }
    }
    if (kind == ModuleInputKind.pointerDown && button == 3)
    {
        foreach (hit; hits)
            if (hit.kind == 1 && contains(hit, x, y))
            {
                openMenu(x, y, hit.data);
                return 1;
            }
    }
    return 0;
}
