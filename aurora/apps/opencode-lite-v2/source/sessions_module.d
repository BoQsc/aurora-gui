module sessions_module;

import aurorahost.module_runtime : initializeModuleRuntime, releaseModuleMemory,
    RetirableModule;

mixin RetirableModule;
import aurorahost.ui_module_abi;
import aurorahost.module_ui;
mixin ModuleControls;
import aurorahost.rows : RowLayout;
import opencodelite.rail;
private alias max = moduleMax;
private alias min = moduleMin;

private struct MenuEntry
{
    string label;
    string action;
}

private enum int RowHeight = 58;
private enum int HeaderHeight = 24;

private __gshared RailSource source;
private __gshared Rail rail;
private __gshared ModuleLineEdit renameEditor;
private __gshared string keyboardId;
private __gshared RowLayout layout;
private __gshared int scrollY;
private __gshared string stateText;

private __gshared MenuEntry[] menu;
private __gshared bool menuOpen;
private __gshared int menuX;
private __gshared int menuY;
private __gshared int popup; // 0 none, 1 rename, 2 delete, 3 undo
private __gshared string renameId;
private __gshared string renameText;
private __gshared string deleteId;

private bool reloadStore()
{
    try
    {
        const previous = rail.search;
        if (!source.poll(rail)) return false;
        if (rail.search != previous) scrollY = 0;
        refreshRows();
        return true;
    }
    catch (Exception error)
    {
        log("session rail reload failed: " ~ error.msg);
        return false;
    }
}

private void refreshRows()
{
    bool found;
    layout.invalidateFrom();
    foreach (ref row; rail.rows)
    {
        layout.append(row.header ? HeaderHeight : RowHeight);
        if (!row.header && row.id == keyboardId) found = true;
    }
    if (!found) keyboardId = "";
}

private int maxScroll(int height)
{
    return max(0, layout.totalHeight() - height);
}

private void drawRow(CanvasApi* canvas, Row row, int y, int width)
{
    if (row.header)
    {
        text(canvas, 10, y, width - 20, HeaderHeight, row.title,
            color("$faint", 0xff5f6878), 11, ModuleAlignment.left);
        return;
    }
    const selected = row.selected;
    const pointed = ((hover.kind == 1 || hover.kind == 10) && hover.data == row.id);
    const keyboard = keyboardId == row.id;
    if (pointed || keyboard || selected)
    {
        const bg = selected ? color("$railSelection", 0xff302c4a) :
            color("$surfaceHover", 0xff282b3c);
        canvas.roundedRect(canvas.context, 1, y + 3, width - 2,
            RowHeight - 6, 9, bg, keyboard ? color("$accent", 0xffb1a3ff) : bg, 1);
        if (selected)
            canvas.roundedRect(canvas.context, 2, y + 14, 3, RowHeight - 28, 1,
                color("$accent", 0xffb1a3ff), color("$accent", 0xffb1a3ff), 1);
    }
    const titleColor = row.archived ? color("$faint", 0xff5f6878)
        : color("$text", 0xffe8ecf4);
    text(canvas, 13, y + 7, width - 44, 20,
        fitText(canvas, row.title, width - 44, 13), titleColor, 13,
        ModuleAlignment.left);
    text(canvas, 13, y + 28, width - 26, 20,
        fitText(canvas, row.preview, width - 26, 11),
        color("$muted", 0xff8b94a7), 11, ModuleAlignment.left);
    addHit(1, 0, y, width, RowHeight, row.id);
    if (selected || pointed || keyboard)
    {
        text(canvas, width - 31, y + 5, 28, 20, "···",
            color("$muted", 0xffacafc3), 15, ModuleAlignment.center);
        addHit(10, width - 32, y + 3, 32, 28, row.id);
    }
}

private void drawMenu(CanvasApi* canvas, int width, int height)
{
    if (!menuOpen)
        return;
    hits = null;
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
        if (hover.kind == 2 && hover.data == entry.action)
            canvas.fillRect(canvas.context, x + 4, itemY, menuWidth - 8,
                itemHeight, color("$buttonHover", 0xff303345));
        text(canvas, x + 12, itemY, menuWidth - 24, itemHeight, entry.label,
            color("$text", 0xffe8ecf4), 13, ModuleAlignment.left);
        addHit(2, x + 4, itemY, menuWidth - 8, itemHeight, entry.action);
    }
}

private void drawPopup(CanvasApi* canvas, int width, int height)
{
    if (popup == 0)
        return;
    hits = null;
    const popupWidth = min(340, width - 4);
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
            fitText(canvas, renameEditor.display(renameText), popupWidth - 44, 13, true),
            color("$text", 0xffe8ecf4), 13,
            ModuleAlignment.left);
        addHit(9, x + 14, y + 44, popupWidth - 28, 34, "", 2);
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
            "Remove the local transcript?",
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
    if (!initializeModuleRuntime())
        return 1;
    host = api;
    source = openRail();
    reloadStore();
    return 0;
}

export extern(C) void aurora_ui_module_shutdown()
{
    if (source !is null) source.finish();
    source = null;
    rail = Rail.init;
    layout = RowLayout.init;
    hover = Hit.init;
    hits = null;
    host = null;
    releaseModuleMemory();
}

export extern(C) const(char)* aurora_ui_module_state()
{
    stateText = saveScroll(scrollY);
    return moduleCString(stateText);
}

export extern(C) void aurora_ui_module_restore(const(char)* state)
{
    if (state is null)
        return;
    try
    {
        restoreScroll(moduleString(state), scrollY);
    }
    catch (Exception error)
    {
        log("session state restore failed: " ~ error.msg);
    }
}

export extern(C) int aurora_ui_module_tick(double delta)
{
    return reloadStore() ? 1 : 0;
}

export extern(C) void aurora_ui_module_paint(const(CanvasApi)* api,
    int width, int height)
{
    if (api is null || width <= 0 || height <= 0)
        return;
    auto canvas = cast(CanvasApi*) api;
    const maximum = maxScroll(height);
    if (scrollY < 0)
        scrollY = 0;
    if (scrollY > maximum)
        scrollY = maximum;
    hits = null;
    canvas.fillRect(canvas.context, 0, 0, width, height,
        color("$rail", 0xff171820));
    foreach (index; layout.firstVisible(scrollY) .. rail.rows.length)
    {
        const top = layout.top(index) - scrollY;
        if (top >= height)
            break;
        drawRow(canvas, rail.rows[index], top, width);
    }
    if (layout.totalHeight() == 0 && !source.pending)
        text(canvas, 12, 12, width - 24, 22, "No conversations",
            color("$muted", 0xff8b94a7), 12, ModuleAlignment.left);
    drawMenu(canvas, width, height);
    drawPopup(canvas, width, height);
}

private void openMenu(int x, int y, string id)
{
    bool pinned;
    bool archived;
    foreach (session; rail.rows)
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

private bool updateRail(RailAction operation, string id, string name = "")
{
    if (!source.edit(operation, id, name, rail)) return false;
    refreshRows();
    dispatch("session-changed");
    return true;
}

private void action(string value)
{
    size_t split;
    while (split < value.length && value[split] != ':') ++split;
    if (split == value.length) return;
    const id = value[split + 1 .. $];
    switch (value[0 .. split])
    {
        case "pin": updateRail(RailAction.pin, id); break;
        case "archive": updateRail(RailAction.archive, id); break;
        case "duplicate": updateRail(RailAction.duplicate, id); break;
        case "rename":
            renameId = id;
            renameEditor.reset();
            renameText = "";
            foreach (ref row; rail.rows)
                if (row.id == id) renameText = row.name;
            popup = 1;
            break;
        case "delete":
            deleteId = id;
            popup = 2;
            break;
        default: break;
    }
}

private void commitRename()
{
    updateRail(RailAction.rename, renameId, renameText);
    popup = 0;
}

private void commitDelete()
{
    popup = updateRail(RailAction.remove, deleteId) ? 3 : 0;
}

mixin ModuleInputHandler!handleInput;

private int handleInput(int kind, int x, int y,
    int button, int wheel, int width, int height, int key, uint modifiers)
{
    if (kind == ModuleInputKind.pointerMove)
    {
        return updateCursor(x, y);
    }
    if (popup != 0)
    {
        if (kind == ModuleInputKind.keyDown && key == ModuleKey.escape)
        {
            popup = 0;
            return 1;
        }
        if (kind == ModuleInputKind.keyDown && popup == 1)
        {
            if (key == ModuleKey.enter)
                commitRename();
            else
                renameEditor.input(renameText, key, modifiers);
            return 1;
        }
        if (kind == ModuleInputKind.pointerDown && button == 1)
        {
            foreach (hit; hits)
                if (hit.contains(x, y))
                {
                    if (hit.kind == 3)
                        commitRename();
                    else if (hit.kind == 4)
                        popup = 0;
                    else if (hit.kind == 5)
                        commitDelete();
                    else if (hit.kind == 6)
                        popup = 0;
                    else if (hit.kind == 7)
                    {
                        updateRail(RailAction.undo, "");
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
                if (hit.kind == 2 && hit.contains(x, y))
                {
                    menuOpen = false;
                    action(hit.data);
                    return 1;
                }
            menuOpen = false;
            return 1;
        }
        if (kind == ModuleInputKind.pointerDown ||
            (kind == ModuleInputKind.keyDown && key == ModuleKey.escape))
        {
            menuOpen = false;
            return 1;
        }
        return 0;
    }
    if (kind == ModuleInputKind.wheel)
    {
        scrollY += wheel * 40;
        return 1;
    }
    if (kind == ModuleInputKind.keyDown)
    {
        if (key == ModuleKey.down || key == ModuleKey.up || key == ModuleKey.enter)
        {
            int index = -1;
            foreach (i, ref row; rail.rows)
                if (!row.header && row.id == (keyboardId.length ? keyboardId : rail.activeId))
                    index = cast(int) i;
            if (key == ModuleKey.enter)
            {
                if (index >= 0) dispatch("session-select:" ~ rail.rows[index].id);
                keyboardId = "";
                return 1;
            }
            const step = key == ModuleKey.up ? -1 : 1;
            if (index < 0 && step < 0) index = cast(int) rail.rows.length;
            do index += step;
            while (index >= 0 && index < rail.rows.length && rail.rows[index].header);
            if (index >= 0 && index < rail.rows.length)
            {
                keyboardId = rail.rows[index].id;
                const top = layout.top(index);
                scrollY = min(top, max(scrollY, top + RowHeight - height));
            }
            return 1;
        }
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
                scrollY = layout.totalHeight();
                return 1;
            default:
                return 0;
        }
    }
    if (kind == ModuleInputKind.pointerDown && button == 1)
    {
        keyboardId = "";
        foreach_reverse (hit; hits)
            if (hit.contains(x, y))
            {
                if (hit.kind == 10)
                {
                    openMenu(x, y, hit.data);
                    return 1;
                }
                dispatch("session-select:" ~ hit.data);
                return 1;
            }
    }
    if (kind == ModuleInputKind.pointerDown && button == 3)
    {
        foreach (hit; hits)
            if (hit.kind == 1 && hit.contains(x, y))
            {
                openMenu(x, y, hit.data);
                return 1;
            }
    }
    return 0;
}
