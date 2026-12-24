module commands_module;

import aurorahost.ui_module_abi;
import std.conv : to;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : fromStringz, indexOf, strip, toLower, toStringz;

private enum int ButtonMode = 0;
private enum int PaletteMode = 1;
private enum int RowHeight = 28;

private struct Hit
{
    int kind; // 1 button, 2 row
    int x, y, width, height;
    string data;
}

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

private __gshared const(HostApi)* host;
private __gshared int mode;
private __gshared string query;
private __gshared int selected;
private __gshared string stateText;
private __gshared Hit[] hits;
private __gshared bool hovered;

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

private void text(CanvasApi* canvas, int x, int y, int width, int height,
    string value, uint argb, int pixelSize, ModuleAlignment alignment)
{
    if (canvas is null || canvas.text is null || value.length == 0)
        return;
    canvas.text(canvas.context, x, y, width, height, toStringz(value), argb,
        pixelSize, cast(int) alignment, 0, 0);
}

private void addHit(int kind, int x, int y, int width, int height,
    string data = "")
{
    if (width > 0 && height > 0)
        hits ~= Hit(kind, x, y, width, height, data);
}

private void requestCursor(int kind)
{
    if (host !is null && host.setCursor !is null)
        host.setCursor(cast(void*) host.context, kind);
}

private void updateCursor(int x, int y)
{
    hovered = false;
    foreach (hit; hits)
        if (contains(hit, x, y))
        {
            if (hit.kind == 1 || hit.kind == 2)
                hovered = true;
            requestCursor(hit.kind == 3 ? 2 : 1);
            return;
        }
    requestCursor(0);
}

private bool contains(const Hit hit, int x, int y)
{
    return x >= hit.x && y >= hit.y && x < hit.x + hit.width &&
        y < hit.y + hit.height;
}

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

private void dispatch(string action)
{
    if (host !is null && host.dispatch !is null)
        host.dispatch(cast(void*) host.context, toStringz(action));
}

private void closePopup()
{
    if (host !is null && host.popupClose !is null)
        host.popupClose(cast(void*) host.context);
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
        return cast(char) ('0' + key - 16);
    if (key == ModuleKey.space)
        return ' ';
    if (key == 64)
        return '-';
    if (key == 73)
        return '.';
    return 0;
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
    host = api;
    mode = ButtonMode;
    return 0;
}

export extern(C) void aurora_ui_module_shutdown()
{
}

export extern(C) const(char)* aurora_ui_module_state()
{
    JSONValue document;
    document["mode"] = JSONValue(mode);
    document["query"] = JSONValue(query);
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
        const hot = hovered;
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
    addHit(3, 10, 10, width - 20, 34);
    if (query.length == 0)
        text(canvas, 18, 10, width - 36, 34, "Search commands",
            color("$faint", 0xff5f6878), 13, ModuleAlignment.left);
    else
        text(canvas, 18, 10, width - 36, 34, query,
            color("$text", 0xffe8ecf4), 13, ModuleAlignment.left);

    const needle = query.strip.toLower;
    int visible;
    int y = 52;
    foreach (index, label; labels)
    {
        if (needle.length > 0 && label.toLower.indexOf(needle) < 0)
            continue;
        if (visible == selected)
        {
            canvas.roundedRect(canvas.context, 10, y, width - 20, RowHeight, 6,
                color("$railSelection", 0xff223650),
                color("$railSelection", 0xff223650), 1);
            canvas.fillRect(canvas.context, 10, y, 3, RowHeight,
                color("$accent", 0xff4f8cff));
        }
        text(canvas, 18, y, width - 36, RowHeight, label,
            color("$text", 0xffe8ecf4), 13, ModuleAlignment.left);
        addHit(2, 10, y, width - 20, RowHeight, to!string(visible));
        ++visible;
        y += RowHeight;
        if (y + RowHeight > height - 8)
            break;
    }
    if (visible == 0)
        text(canvas, 18, 56, width - 36, 24, "No commands match",
            color("$muted", 0xff8b94a7), 12, ModuleAlignment.left);
}

export extern(C) int aurora_ui_module_input(int kind, int x, int y,
    int button, int wheel, int width, int height, int key, uint modifiers)
{
    if (mode == ButtonMode)
    {
        if (kind == ModuleInputKind.pointerMove)
        {
            updateCursor(x, y);
            return 0;
        }
        if (kind == ModuleInputKind.pointerDown && button == 1)
        {
            if (host !is null && host.popupOpen !is null)
                return host.popupOpen(cast(void*) host.context,
                    "@exe/commands.dll", 380, 340, "{\"mode\":1}") != 0 ? 1 : 0;
        }
    if (kind == ModuleInputKind.pointerMove)
    {
        updateCursor(x, y);
        return 0;
    }
        return 0;
    }
    if (kind == ModuleInputKind.keyDown)
    {
        if (key == ModuleKey.escape)
        {
            closePopup();
            return 1;
        }
        if (key == ModuleKey.enter)
        {
            activate(selected);
            return 1;
        }
        if (key == ModuleKey.up)
        {
            if (selected > 0)
                --selected;
            return 1;
        }
        if (key == ModuleKey.down)
        {
            if (selected + 1 < visibleCount())
                ++selected;
            return 1;
        }
        if (key == ModuleKey.backspace)
        {
            if (query.length > 0)
                query = query[0 .. $ - 1];
            selected = 0;
            return 1;
        }
        const character = keyChar(key, modifiers);
        if (character != 0)
        {
            query ~= character;
            selected = 0;
            return 1;
        }
    }
    if (kind == ModuleInputKind.pointerDown && button == 1)
    {
        foreach (hit; hits)
            if (hit.kind == 2 && contains(hit, x, y))
            {
                activate(to!int(hit.data));
                return 1;
            }
    }
    return 0;
}
