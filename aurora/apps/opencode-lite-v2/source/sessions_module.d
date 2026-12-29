module sessions_module;

import aurorahost.module_runtime : initializeModuleRuntime, releaseModuleMemory,
    RetirableModule;

mixin RetirableModule;
import aurorahost.ui_module_abi;
import aurorahost.module_ui;
mixin ModuleControls;
import aurorahost.rows : RowLayout;
import opencodelite.rail;
import std.conv : to;
private alias max = moduleMax;
private alias min = moduleMin;

import opencodelite.rowmenu : RowMenu, deleteKey, renameKey;
mixin RowMenu!(2, 200);

private enum int RowHeight = 32;
private enum int HeaderHeight = 28;

private __gshared RailSource source;
private __gshared Rail rail;
private __gshared ModuleLineEdit renameEditor;
private __gshared string keyboardId;
private __gshared RowLayout layout;
private __gshared int scrollY;
private __gshared int thumbDrag = -1;
private __gshared int startX, startY;
private __gshared bool dragging, pinZone, reveal;
private __gshared string dragChat;
private __gshared string stateText;

private __gshared int popup; // 0 none, 1 rename, 2 delete, 3 undo
private __gshared string renameId;
private __gshared string renameText;
private __gshared string deleteId;

private bool reloadStore()
{
    try
    {
        const previous = rail.search;
        const selected = rail.activeId;
        if (!source.poll(rail)) return false;
        if (rail.search != previous) scrollY = 0;
        if (selected.length && rail.activeId != selected) reveal = true;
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
        layout.append(rowHeight(row));
        if (!row.header && row.id == keyboardId) found = true;
    }
    if (!found) keyboardId = "";
}

private int maxScroll(int height)
{
    return max(0, layout.totalHeight() - height);
}

private int rowHeight(ref Row row)
{
    return row.header ? HeaderHeight : row.preview.length ? 52 : RowHeight;
}

private void drawRow(CanvasApi* canvas, ref Row row, int y, int width)
{
    const muted = color("$muted", 0xff9a9aa5);
    const accent = color("$accent", 0xff8b7cf6);
    if (row.header)
    {
        int w, h;
        measure(canvas, row.title, 13, 0, 0, 0, w, h);
        text(canvas, 14, y, width - 24, HeaderHeight, row.title,
            muted, 13, ModuleAlignment.left);
        if (width > w + 32)
            canvas.fillRect(canvas.context, 24 + w, y + HeaderHeight / 2,
                width - w - 30, 1, color("$border", 0xff33333d));
        return;
    }
    const selected = row.selected;
    const pointed = ((hover.kind == 1 || hover.kind == 10) && hover.data == row.id);
    const keyboard = keyboardId == row.id;
    const height = rowHeight(row);
    if (pointed || keyboard || selected)
    {
        const bg = selected ? color("$railSelection", 0xff2b2b36) :
            color("$surfaceHover", 0xff26262f);
        canvas.roundedRect(canvas.context, 2, y + 1, width - 4,
            height - 2, 6, bg, keyboard ? accent : bg, 1);
        if (selected)
            canvas.fillRect(canvas.context, 2, y + 1, 3, height - 2, accent);
    }
    const titleColor = row.archived ? muted : color("$text", 0xffe8e8ec);
    const action = pointed || keyboard;
    const suffix = action ? "···" : row.marker.length ? row.marker : row.time;
    const right = suffix.length ? (row.marker.length && !action ? min(72, width / 3) : 44) : 0;
    const linked = row.id.length > 4 && row.id[0 .. 4] == "pro/";
    if (linked)
        canvas.roundedRect(canvas.context, 5, y + 14, 4, 4, 2, muted, muted, 0);
    const titleWidth = max(1, width - 24 - right);
    text(canvas, 14, y, titleWidth, RowHeight, fitText(canvas, row.title, titleWidth, 13),
        titleColor, 13, ModuleAlignment.left);
    if (row.preview.length)
        text(canvas, 14, y + 27, width - 26, 20,
            fitText(canvas, row.preview, width - 26, 12), muted, 12, ModuleAlignment.left);
    addHit(1, 0, y, width, height, row.id);
    if (right)
    {
        text(canvas, width - right - 6, y, right, RowHeight,
            fitText(canvas, suffix, right, 12), muted, action ? 16 : 12, ModuleAlignment.center);
        if (action) addHit(10, width - right - 6, y, right + 6, RowHeight, row.id);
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
    const actionWidth = min(100, (popupWidth - 36) / 2);
    const secondX = x + 22 + actionWidth;
    const secondWidth = min(90, actionWidth);
    canvas.roundedRect(canvas.context, x, y, popupWidth, popupHeight, 12,
        color("$panel", 0xff12151d), color("$border", 0xff3a3a45), 1);
    if (popup == 1)
    {
        text(canvas, x + 14, y + 12, popupWidth - 28, 22,
            "Rename session", color("$text", 0xffe8ecf4), popupWidth < 212 ? 14 : 16,
            ModuleAlignment.left);
        canvas.roundedRect(canvas.context, x + 14, y + 44, popupWidth - 28,
            34, 8, color("$canvas", 0xff0f1117),
            color("$accent", 0xff4f8cff), 1);
        text(canvas, x + 22, y + 44, popupWidth - 44, 34,
            fitText(canvas, renameEditor.display(renameText), popupWidth - 44, 13, true),
            color("$text", 0xffe8ecf4), 13,
            ModuleAlignment.left);
        addHit(9, x + 14, y + 44, popupWidth - 28, 34, "", 2);
        canvas.roundedRect(canvas.context, x + 14, y + 94, actionWidth, 32, 8,
            color("$accentStrong", 0xff4f8cff),
            color("$accentStrong", 0xff4f8cff), 1);
        text(canvas, x + 14, y + 94, actionWidth, 32, "Rename",
            color("$white", 0xffffffff), 13, ModuleAlignment.center);
        addHit(3, x + 14, y + 94, actionWidth, 32);
        text(canvas, secondX, y + 94, secondWidth, 32, "Cancel",
            color("$muted", 0xff8b94a7), 13, ModuleAlignment.center);
        addHit(4, secondX, y + 94, secondWidth, 32);
    }
    else if (popup == 2)
    {
        text(canvas, x + 14, y + 14, popupWidth - 28, 24,
            "Delete this session?", color("$text", 0xffe8ecf4), popupWidth < 212 ? 14 : 16,
            ModuleAlignment.left);
        text(canvas, x + 14, y + 42, popupWidth - 28, 40,
            "Remove the local transcript?",
            color("$muted", 0xff8b94a7), 12, ModuleAlignment.left, 1);
        canvas.roundedRect(canvas.context, x + 14, y + 94, actionWidth, 32, 8,
            color("$danger", 0xffe87e7e), color("$danger", 0xffe87e7e), 1);
        text(canvas, x + 14, y + 94, actionWidth, 32, "Delete",
            color("$white", 0xffffffff), 13, ModuleAlignment.center);
        addHit(5, x + 14, y + 94, actionWidth, 32);
        text(canvas, secondX, y + 94, secondWidth, 32, "Cancel",
            color("$muted", 0xff8b94a7), 13, ModuleAlignment.center);
        addHit(6, secondX, y + 94, secondWidth, 32);
    }
    else
    {
        text(canvas, x + 14, y + 14, popupWidth - 28, 24,
            "Session deleted", color("$text", 0xffe8ecf4), 14,
            ModuleAlignment.left);
        text(canvas, x + 14, y + 42, popupWidth - 28, 40,
            "Undo restores the transcript.", color("$muted", 0xff8b94a7),
            12, ModuleAlignment.left, 1);
        canvas.roundedRect(canvas.context, x + 14, y + 94, actionWidth, 32, 8,
            color("$accentStrong", 0xff4f8cff),
            color("$accentStrong", 0xff4f8cff), 1);
        text(canvas, x + 14, y + 94, actionWidth, 32, "Undo",
            color("$white", 0xffffffff), 13, ModuleAlignment.center);
        addHit(7, x + 14, y + 94, actionWidth, 32);
        text(canvas, secondX, y + 94, secondWidth, 32, "Dismiss",
            color("$muted", 0xff8b94a7), 13, ModuleAlignment.center);
        addHit(8, secondX, y + 94, secondWidth, 32);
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
    menu = null;
    menuOpen = false;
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
    if (reveal)
    {
        foreach (i, ref row; rail.rows)
            if (row.selected)
            {
                const top = layout.top(i);
                if (top < scrollY || top + rowHeight(row) > scrollY + height)
                    scrollY = max(0, top - HeaderHeight);
                break;
            }
        reveal = false;
    }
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
        drawRow(canvas, rail.rows[index], top, width - (maximum ? 7 : 0));
    }
    if (layout.totalHeight() == 0 && !source.pending)
        text(canvas, 12, 12, width - 24, 22, "No conversations",
            color("$muted", 0xff8b94a7), 12, ModuleAlignment.left);
    if (maximum)
    {
        const thumb = thumbDrag >= 0 ? color("$muted", 0xff9a9aa5) : 0xff51565f;
        canvas.roundedRect(canvas.context, width - 8, thumbTop(height), 8, thumbHeight(height),
            2, thumb, thumb, 0);
    }
    if (pinZone) canvas.fillRect(canvas.context, 0, 0, width, 3, color("$accent", 0xff8b7cf6));
    drawMenu(canvas, width, height);
    drawPopup(canvas, width, height);
}

private void openMenu(int x, int y, string id, bool moving = false)
{
    menu = null;
    foreach (ref row; rail.rows)
    {
        if (row.id != id || row.header) continue;
        if (id.length > 4 && id[0 .. 4] == "pro/")
        {
            menu ~= MenuEntry("Open a Lite copy", "session-select:" ~ id);
            menu ~= MenuEntry("Copy Pro chat ID", "", id[4 .. $]);
            menu ~= MenuEntry("Hide Pro chats", "project-linked");
        }
        else if (moving)
        {
            menu ~= MenuEntry("‹  Move to project", "back:" ~ id);
            foreach (ref project; rail.destinations)
                if (project.path != row.workspace)
                    menu ~= MenuEntry(project.name, "session-move:" ~ project.id ~ ":" ~ id);
        }
        else
        {
            menu ~= MenuEntry(row.pinned ? "Unpin session" : "Pin session", "pin:" ~ id);
            menu ~= MenuEntry(row.archived ? "Unarchive session" : "Archive session", "archive:" ~ id);
            menu ~= MenuEntry("Duplicate session", "duplicate:" ~ id);
            menu ~= MenuEntry("Rename session", "rename:" ~ id);
            menu ~= MenuEntry("Delete session", "delete:" ~ id);
            if (row.workspace.length) menu ~= MenuEntry("Open folder", "session-folder:" ~ id);
            if (rail.destinations.length > 1) menu ~= MenuEntry("Move to project  ›", "move:" ~ id);
            if (!row.selected) menu ~= MenuEntry("Attach to draft", "session-reference:" ~ id);
            menu ~= MenuEntry("Copy chat ID", "", id);
        }
        break;
    }
    showMenu(x, y);
}

private bool updateRail(RailAction operation, string id, string name = "")
{
    if (!source.edit(operation, id, name, rail)) return false;
    refreshRows();
    dispatch("session-changed");
    return true;
}

private void menuAction(string value)
{
    if (value == "project-linked" || (value.length > 8 && value[0 .. 8] == "session-"))
    {
        dispatch(value);
        return;
    }
    size_t split;
    while (split < value.length && value[split] != ':') ++split;
    if (split == value.length) return;
    const id = value[split + 1 .. $];
    switch (value[0 .. split])
    {
        case "move": openMenu(menuX, menuY, id, true); break;
        case "back": openMenu(menuX, menuY, id); break;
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

private int thumbHeight(int height)
{
    return min(height, max(28, height * height / max(1, layout.totalHeight())));
}

private int thumbTop(int height)
{
    return cast(int)(cast(long)scrollY * (height - thumbHeight(height)) / max(1, maxScroll(height)));
}

private string dragAction(string verb, int x, int y)
{
    return verb ~ ":" ~ to!string(x) ~ ":" ~ to!string(y);
}

private bool dragInput(int kind, int x, int y, int button, int width, int height, int key)
{
    if (kind == ModuleInputKind.pointerDown && button == 1 && x >= width - 9 &&
        maxScroll(height) > 0 && !menuOpen && !popup)
    {
        const top = thumbTop(height);
        if (y < top || y >= top + thumbHeight(height))
            scrollY += (y < top ? -1 : 1) * (height - RowHeight);
        else thumbDrag = y - top;
        return true;
    }
    if (thumbDrag >= 0)
    {
        if (kind == ModuleInputKind.pointerUp) thumbDrag = -1;
        else if (kind == ModuleInputKind.pointerMove)
            scrollY = cast(int)(cast(long)maxScroll(height) * (y - thumbDrag) /
                max(1, height - thumbHeight(height)));
        return true;
    }
    if (!dragChat.length) return false;
    if (kind == ModuleInputKind.pointerMove)
    {
        if (!dragging && (x - startX > 5 || startX - x > 5 || y - startY > 5 || startY - y > 5))
            dragging = true;
        if (dragging)
        {
            pinZone = x >= 0 && x < width && y >= 0 && y < HeaderHeight;
            dispatch(dragAction("chat-over", x, y));
            return true;
        }
    }
    if (kind == ModuleInputKind.keyDown && key == ModuleKey.escape)
    {
        dragChat = "";
        dragging = pinZone = false;
        dispatch("chat-drop:0:0:");
        return true;
    }
    if (kind != ModuleInputKind.pointerUp) return false;
    const id = dragChat;
    const moved = dragging;
    dragChat = "";
    dragging = pinZone = false;
    if (!moved)
    {
        if (x >= 0 && x < width && y >= 0 && y < height)
            dispatch("session-select:" ~ id);
    }
    else if (x < 0 || x >= width || y < 0 || y >= height)
        dispatch(dragAction("chat-drop", x, y) ~ ":" ~ id);
    else
    {
        dispatch("chat-drop:0:0:");
        foreach (ref row; rail.rows)
            if (row.id == id)
            {
                if (y < HeaderHeight && !row.pinned || y >= HeaderHeight + RowHeight && row.pinned)
                    updateRail(RailAction.pin, id);
                break;
            }
    }
    return true;
}

mixin ModuleInputHandler!handleInput;

private int handleInput(int kind, int x, int y,
    int button, int wheel, int width, int height, int key, uint modifiers)
{
    if (dragInput(kind, x, y, button, width, height, key)) return 1;
    if (kind == ModuleInputKind.pointerMove)
    {
        const wasKeyboard = menuOpen && menuKeys;
        menuKeys = false;
        return updateCursor(x, y) || wasKeyboard ? 1 : 0;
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
    if (menuOpen) return menuInput(kind, x, y, button, wheel, key);
    if (kind == ModuleInputKind.wheel)
    {
        scrollY -= wheel * RowHeight;
        return 1;
    }
    if (kind == ModuleInputKind.keyDown)
    {
        if (key == deleteKey || key == renameKey)
        {
            const id = keyboardId.length ? keyboardId : rail.activeId;
            foreach (ref row; rail.rows)
                if (row.id == id && !row.header && !(id.length > 4 && id[0 .. 4] == "pro/"))
                {
                    menuAction((key == deleteKey ? "delete:" : "rename:") ~ id);
                    break;
                }
            return 1;
        }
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
                scrollY = min(top, max(scrollY, top + rowHeight(rail.rows[index]) - height));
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
                dragChat = hit.data;
                startX = x;
                startY = y;
                dragging = pinZone = false;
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
