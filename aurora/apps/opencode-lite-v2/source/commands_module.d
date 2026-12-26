module commands_module;

import aurorahost.module_runtime : initializeModuleRuntime, releaseModuleMemory,
    RetirableModule;

mixin RetirableModule;
import aurorahost.ui_module_abi;
import aurorahost.module_ui;
mixin ModuleControls;
import std.conv : to;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : fromStringz, indexOf, strip, toLower, toStringz;

private enum int ButtonMode = 0;
private enum int PaletteMode = 1;
private enum int RowHeight = 28;


private immutable string[] labels = [
    "New chat",
    "Focus message composer",
    "Focus session search",
    "Import conversation...",
    "Export transcript",
    "Connection settings",
    "Set or change workspace",
    "Copy workspace path",
    "Open workspace folder",
    "Test connection",
    "Refresh models",
    "Copy transcript",
    "Toggle Thinking",
    "Toggle Tools",
    "Toggle Writes",
    "Toggle Commands",
    "Toggle Plan",
    "Retry last prompt",
    "Stop response",
    "Clear search",
    "Clear empty chats",
    "Clear all conversations",
    "Help",
    "About Aurora OpenCode Lite",
];

private immutable string[] actions = [
    "session-new",
    "focus-composer",
    "focus-search",
    "import",
    "export",
    "settings-open",
    "settings-open",
    "copy-workspace",
    "open-workspace",
    "test-connection",
    "refresh-models",
    "copy-transcript",
    "toggle-thinking",
    "toggle-tools",
    "toggle-writes",
    "toggle-commands",
    "toggle-plan",
    "retry",
    "stop",
    "clear-search",
    "clear-empty-chats",
    "clear-all-chats",
    "help",
    "about",
];

private __gshared int mode;
private __gshared string query;
private __gshared ListCursor selection;
private __gshared ModuleLineEdit searchEditor;
private __gshared string stateText;


private int visibleCount()
{
    const needle = query.strip.toLower;
    int count;
    foreach (label; labels)
        if (needle.length == 0 || label.toLower.indexOf(needle) >= 0)
            ++count;
    return count;
}

private int actionIndex(int visible) 
{
    const needle = query.strip.toLower;
    int seen;
    foreach (index, label; labels)
    {
        if (needle.length > 0 && label.toLower.indexOf(needle) < 0)
            continue;
        if (seen == visible)
            return cast(int) index;
        ++seen;
    }
    return -1;
}

private void activate(int visible)
{
    const index = actionIndex(visible);
    if (index < 0)
        return;
    dispatch(actions[cast(size_t) index]);
    closePopup();
}

export extern(C) int aurora_ui_module_version()
{
    return ModuleAbiVersion;
}

export extern(C) int aurora_ui_module_init(const(HostApi)* api)
{
    if (!initializeModuleRuntime()) return 1;
    host = api;
    mode = ButtonMode;
    return 0;
}

export extern(C) void aurora_ui_module_popup_reset()
{
    query = null;
    stateText = null;
    searchEditor.reset();
    selection = ListCursor.init;
    hover = Hit.init;
    hits = null;
    mode = ButtonMode;
}

export extern(C) void aurora_ui_module_shutdown()
{
    aurora_ui_module_popup_reset();
    host = null;
    releaseModuleMemory();
}

export extern(C) const(char)* aurora_ui_module_state()
{
    JSONValue document;
    document["mode"] = JSONValue(mode);
    document["query"] = JSONValue(query);
    document["selected"] = JSONValue(selection.current);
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
        if (auto value = "mode" in document.object)
            if (value.type == JSONType.integer)
                mode = cast(int) value.integer;
        if (auto value = "query" in document.object)
            if (value.type == JSONType.string)
                query = value.str;
        if (auto value = "selected" in document.object)
            if (value.type == JSONType.integer)
                selection.current = cast(int) value.integer;
    }
    catch (Exception)
    {
    }
}

export extern(C) int aurora_ui_module_tick(double delta)
{
    return 0;
}

export extern(C) void aurora_ui_module_paint(const(CanvasApi)* api,
    int width, int height)
{
    if (api is null || width <= 0 || height <= 0)
        return;
    auto canvas = cast(CanvasApi*) api;
    hits = null;
    if (mode == ButtonMode)
    {
        const hot = hover.kind == 1;
        canvas.roundedRect(canvas.context, 0, 0, width, height, 8,
            hot ? color("$buttonHover", 0xff263447)
                : color("$panelRaised", 0xff151b25),
            color("$border", 0xff3a3a45), 1);
        text(canvas, 8, 0, width - 16, height, "Commands",
            color("$text", 0xffe8ecf4), 12, ModuleAlignment.center);
        addHit(1, 0, 0, width, height);
        return;
    }

    canvas.roundedRect(canvas.context, 0, 0, width, height, 8,
        color("$panel", 0xff12151d), color("$border", 0xff3a3a45), 1);
    canvas.roundedRect(canvas.context, 10, 10, width - 20, 34, 8,
        color("$canvas", 0xff0f1117), color("$accent", 0xff4f8cff), 1);
    addHit(3, 10, 10, width - 20, 34, "", 2);
    if (query.length == 0)
        text(canvas, 18, 10, width - 36, 34, "Search commands",
            color("$faint", 0xff5f6878), 13, ModuleAlignment.left);
    else
        text(canvas, 18, 10, width - 36, 34,
            fitText(canvas, searchEditor.display(query), width - 36, 13, true),
            color("$text", 0xffe8ecf4), 13, ModuleAlignment.left);

    const needle = query.strip.toLower;
    const page = (height - 60) / RowHeight;
    const count = visibleCount();
    selection.reveal(count, page);
    int visible;
    int y = 52;
    foreach (index, label; labels)
    {
        if (needle.length > 0 && label.toLower.indexOf(needle) < 0)
            continue;
        if (visible < selection.first)
        {
            ++visible;
            continue;
        }
        if (visible == selection.current)
        {
            canvas.roundedRect(canvas.context, 10, y, width - 20, RowHeight, 6,
                color("$railSelection", 0xff223650),
                color("$railSelection", 0xff223650), 1);
            canvas.fillRect(canvas.context, 10, y, 3, RowHeight,
                color("$accent", 0xff4f8cff));
        }
        if (visible == selection.current)
            text(canvas, width - 92, y, 72, RowHeight, "Enter",
                color("$accent", 0xffb1a3ff), 11, ModuleAlignment.right);
        text(canvas, 18, y, width - 36, RowHeight, label,
            color("$text", 0xffe8ecf4), 13, ModuleAlignment.left);
        addHit(2, 10, y, width - 20, RowHeight, to!string(visible));
        ++visible;
        y += RowHeight;
        if (y + RowHeight > height - 8)
            break;
    }
    if (count > page && page > 0)
    {
        const track = page * RowHeight;
        canvas.fillRect(canvas.context, width - 7, 52 + track * selection.first / count,
            3, track * page / count, color("$muted", 0xffacafc3));
    }
    if (visible == 0)
        text(canvas, 18, 56, width - 36, 24, "No commands match",
            color("$muted", 0xff8b94a7), 12, ModuleAlignment.left);
}

mixin ModuleInputHandler!handleInput;

private int handleInput(int kind, int x, int y,
    int button, int wheel, int width, int height, int key, uint modifiers)
{
    if (kind == ModuleInputKind.pointerMove)
    {
        const changed = updateCursor(x, y);
        if (mode == PaletteMode && hover.kind == 2 && changed)
            selection.current = to!int(hover.data);
        return changed;
    }
    if (mode == ButtonMode)
    {
        if (((kind == ModuleInputKind.pointerDown && button == 1) ||
            (kind == ModuleInputKind.keyDown &&
                (key == ModuleKey.enter || key == ModuleKey.space))) &&
            host !is null && host.popupOpen !is null)
            return host.popupOpen(cast(void*) host.context,
                "@exe/commands.dll", 380, 340, "{\"mode\":1}") != 0 ? 1 : 0;
        return 0;
    }
    const count = visibleCount();
    const page = (height - 60) / RowHeight;
    if (kind == ModuleInputKind.wheel)
    {
        selection.current += wheel * 3;
        selection.reveal(count, page);
        hover = Hit.init;
        return 1;
    }
    if (kind == ModuleInputKind.keyDown)
    {
        if (key == ModuleKey.escape)
            closePopup();
        else if (key == ModuleKey.enter)
            activate(selection.current);
        else if (!selection.navigate(key, count, page))
        {
            if (!searchEditor.input(query, key, modifiers)) return 0;
            selection = ListCursor.init;
        }
        return 1;
    }
    if (kind == ModuleInputKind.pointerDown && button == 1)
    {
        foreach (hit; hits)
            if (hit.kind == 2 && hit.contains(x, y))
            {
                activate(to!int(hit.data));
                return 1;
            }
    }
    return 0;
}
