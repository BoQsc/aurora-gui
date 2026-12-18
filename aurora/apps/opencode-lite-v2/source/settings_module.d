module settings_module;

import aurorahost.ui_module_abi;
import opencodelite.settings : LiteSettings, loadSettings, openAiBaseUrl,
    openAiModel, openCodeBaseUrl, openCodeModel, isOpenAiBaseUrl,
    isOpenCodeBaseUrl, saveSettings;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : baseName;
import std.string : fromStringz, split, splitLines, strip, toStringz;

private enum int ButtonMode = 0;
private enum int SettingsMode = 1;
private enum int FieldBase = 0;
private enum int FieldModel = 1;
private enum int FieldWorkspace = 2;
private enum int FieldKey = 3;
private enum int FieldProfile = 4;
private enum int FieldCount = 5;

private struct Hit
{
    int kind;
    int x, y, width, height;
    string data;
}

private __gshared const(HostApi)* host;
private __gshared int mode;
private __gshared int focus;
private __gshared string[FieldCount] values;
private __gshared bool keySet;
private __gshared bool thinkingOn;
private __gshared bool toolsOn;
private __gshared bool allowWrites;
private __gshared bool planOn;
private __gshared string[] recent;
private __gshared string[] profiles;

private __gshared string stateText;
private __gshared Hit[] hits;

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
        if (contains(hit, x, y))
        {
            if (hit.kind >= 10 && hit.kind < 10 + FieldCount)
                requestCursor(2);
            else
                requestCursor(1);
            return;
        }
    requestCursor(0);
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

private void loadForm()
{
    auto settings = loadSettings();
    values[FieldBase] = settings.baseUrl;
    values[FieldModel] = settings.model;
    values[FieldWorkspace] = settings.workspace;
    values[FieldKey] = "";
    keySet = settings.apiKey.length > 0;
    if (isOpenCodeBaseUrl(settings.baseUrl))
        keySet = settings.openCodeKey.length > 0;
    else if (isOpenAiBaseUrl(settings.baseUrl))
        keySet = settings.openAiKey.length > 0;
    thinkingOn = settings.thinkingOn;
    toolsOn = settings.toolsOn;
    allowWrites = settings.allowWrites;
    planOn = settings.planOn;
    recent = null;
    foreach (line; settings.recentWorkspaces.splitLines)
    {
        const path = line.strip;
        if (path.length > 0)
            recent ~= path;
    }
    profiles = null;
    foreach (line; settings.providerProfiles.splitLines)
    {
        const fields = line.split("|");
        if (fields.length >= 3)
            profiles ~= line;
    }
    values[FieldProfile] = "";
}

private void save()
{
    auto settings = loadSettings();
    settings.baseUrl = values[FieldBase].strip;
    settings.model = values[FieldModel].strip;
    settings.workspace = values[FieldWorkspace].strip;
    if (values[FieldKey].strip.length > 0)
    {
        settings.apiKey = values[FieldKey].strip;
        if (isOpenCodeBaseUrl(settings.baseUrl))
            settings.openCodeKey = values[FieldKey].strip;
        else if (isOpenAiBaseUrl(settings.baseUrl))
            settings.openAiKey = values[FieldKey].strip;
    }
    settings.thinkingOn = thinkingOn;
    settings.toolsOn = toolsOn;
    settings.allowWrites = allowWrites;
    settings.planOn = planOn;
    saveSettings(settings);
    dispatch("settings-changed");
    closePopup();
}

private void clearKey()
{
    auto settings = loadSettings();
    settings.apiKey = "";
    settings.openCodeKey = "";
    settings.openAiKey = "";
    saveSettings(settings);
    keySet = false;
    values[FieldKey] = "";
    dispatch("settings-changed");
}

private void saveProfile()
{
    const name = values[FieldProfile].strip;
    const base = values[FieldBase].strip;
    const model = values[FieldModel].strip;
    if (name.length == 0 || base.length == 0 || model.length == 0)
        return;
    auto settings = loadSettings();
    string[] lines;
    lines ~= name ~ "|" ~ base ~ "|" ~ model;
    foreach (line; settings.providerProfiles.splitLines)
    {
        const fields = line.split("|");
        if (fields.length >= 3 && fields[0] != name)
            lines ~= line;
    }
    string combined;
    foreach (index, line; lines)
    {
        if (index > 0)
            combined ~= "\n";
        combined ~= line;
    }
    settings.providerProfiles = combined;
    saveSettings(settings);
    profiles = lines;
    values[FieldProfile] = "";
    dispatch("settings-changed");
}

private char keyChar(int key, uint modifiers)
{
    const shift = (modifiers & ModuleModifier.shift) != 0;
    if (key >= 26 && key <= 51)
    {
        char value = cast(char) ('a' + key - 26);
        return shift ? cast(char) (value - 'a' + 'A') : value;
    }
    if (key >= 16 && key <= 25)
        return cast(char) ('0' + key - 16);
    switch (key)
    {
        case ModuleKey.space: return ' ';
        case 64: return shift ? '_' : '-';
        case 65: return shift ? '+' : '=';
        case 66: return shift ? '{' : '[';
        case 67: return shift ? '}' : ']';
        case 68: return shift ? '|' : '\\';
        case 69: return shift ? ':' : ';';
        case 70: return shift ? '"' : '\'';
        case 71: return shift ? '~' : '`';
        case 72: return shift ? '<' : ',';
        case 73: return shift ? '>' : '.';
        case 74: return shift ? '?' : '/';
        default: return 0;
    }
}

private void drawField(CanvasApi* canvas, int x, int y, int width, int field,
    string value, bool secret)
{
    const active = focus == field;
    canvas.roundedRect(canvas.context, x, y, width, 32, 8,
        color("$canvas", 0xff0f1117),
        active ? color("$accent", 0xff4f8cff)
               : color("$border", 0xff3a3a45), 1);
    string shown = value;
    if (secret)
    {
        shown = "";
        foreach (_; 0 .. value.length)
            shown ~= "•";
    }
    if (active)
        shown ~= "|";
    if (shown.length == 0)
        shown = field == FieldKey && keySet ? "Key set — blank keeps it" :
            field == FieldWorkspace ? "Folder for read/write tools" : "";
    text(canvas, x + 8, y, width - 16, 32, shown,
        field == FieldKey && keySet && value.length == 0
            ? color("$faint", 0xff5f6878)
            : color("$text", 0xffe8ecf4), 12, ModuleAlignment.left);
    addHit(10 + field, x, y, width, 32);
}

private void drawToggle(CanvasApi* canvas, int y, int kind, bool value,
    string label)
{
    const x = 18;
    canvas.roundedRect(canvas.context, x, y + 2, 18, 18, 5,
        value ? color("$accent", 0xff4f8cff)
              : color("$canvas", 0xff0f1117),
        color("$border", 0xff3a3a45), 1);
    if (value)
        text(canvas, x, y + 2, 18, 18, "✓",
            color("$white", 0xffffffff), 12, ModuleAlignment.center);
    text(canvas, x + 28, y, 240, 22, label,
        color("$text", 0xffe8ecf4), 12, ModuleAlignment.left);
    addHit(kind, x, y, 280, 22);
}

private void drawButton(CanvasApi* canvas, int x, int y, int width, int height,
    int kind, string label, bool accent, string data = "")
{
    canvas.roundedRect(canvas.context, x, y, width, height, 8,
        accent ? color("$accentStrong", 0xff4f8cff)
               : color("$panelRaised", 0xff151b25),
        accent ? color("$accentStrong", 0xff4f8cff)
               : color("$border", 0xff3a3a45), 1);
    text(canvas, x, y, width, height, label,
        accent ? color("$white", 0xffffffff)
               : color("$text", 0xffe8ecf4),
        12, ModuleAlignment.center);
    addHit(kind, x, y, width, height, data);
}

export extern(C) int aurora_ui_module_version()
{
    return ModuleAbiVersion;
}

export extern(C) int aurora_ui_module_init(const(HostApi)* api)
{
    host = api;
    mode = ButtonMode;
    loadForm();
    return 0;
}

export extern(C) void aurora_ui_module_shutdown()
{
}

export extern(C) const(char)* aurora_ui_module_state()
{
    JSONValue document;
    document["mode"] = JSONValue(mode);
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
        canvas.roundedRect(canvas.context, 0, 0, width, height, 8,
            color("$panelRaised", 0xff151b25),
            color("$border", 0xff3a3a45), 1);
        text(canvas, 8, 0, width - 16, height, "Settings",
            color("$text", 0xffe8ecf4), 12, ModuleAlignment.center);
        addHit(1, 0, 0, width, height);
        return;
    }

    canvas.roundedRect(canvas.context, 0, 0, width, height, 12,
        color("$panel", 0xff12151d), color("$border", 0xff3a3a45), 1);
    text(canvas, 18, 14, width - 36, 24, "Connection",
        color("$text", 0xffe8ecf4), 18, ModuleAlignment.left);
    text(canvas, 18, 40, width - 36, 20,
        "Use any OpenAI-compatible endpoint. The key stays local.",
        color("$muted", 0xff8b94a7), 11, ModuleAlignment.left);

    drawButton(canvas, 18, 68, 96, 30, 2, "OpenCode", false);
    drawButton(canvas, 122, 68, 96, 30, 3, "OpenAI", false);

    text(canvas, 18, 106, width - 36, 18, "Base URL",
        color("$muted", 0xff8b94a7), 11, ModuleAlignment.left);
    drawField(canvas, 18, 124, width - 36, FieldBase, values[FieldBase],
        false);
    text(canvas, 18, 164, width - 36, 18, "Model",
        color("$muted", 0xff8b94a7), 11, ModuleAlignment.left);
    drawField(canvas, 18, 182, width - 36, FieldModel, values[FieldModel],
        false);
    text(canvas, 18, 222, width - 36, 18, "Workspace",
        color("$muted", 0xff8b94a7), 11, ModuleAlignment.left);
    drawField(canvas, 18, 240, width - 112, FieldWorkspace,
        values[FieldWorkspace], false);
    drawButton(canvas, width - 88, 240, 70, 32, 60, "Browse", false);
    text(canvas, 18, 280, width - 36, 18, "API key",
        color("$muted", 0xff8b94a7), 11, ModuleAlignment.left);
    drawField(canvas, 18, 298, width - 36, FieldKey, values[FieldKey], true);
    if (!keySet)
        text(canvas, 18, 334, width - 36, 18,
            "No API key — enter one to connect",
            color("$faint", 0xff5f6878), 11, ModuleAlignment.left);

    drawToggle(canvas, 360, 20, thinkingOn, "Thinking");
    drawToggle(canvas, 386, 21, toolsOn, "Workspace tools");
    drawToggle(canvas, 412, 22, allowWrites, "Allow writes");
    drawToggle(canvas, 438, 23, planOn, "Plan mode");

    text(canvas, 18, 468, width - 36, 16, "Provider profile",
        color("$faint", 0xff5f6878), 10, ModuleAlignment.left);
    drawField(canvas, 18, 486, width - 150, FieldProfile,
        values[FieldProfile], false);
    drawButton(canvas, width - 124, 486, 106, 30, 51, "Save profile", false);
    foreach (index, line; profiles)
    {
        if (index >= 2)
            break;
        const fields = line.split("|");
        if (fields.length < 3)
            continue;
        drawButton(canvas, 18 + cast(int) index * 124, 522, 116, 24,
            52 + cast(int) index, fields[0], false);
    }

    int recentY = 552;
    if (recent.length > 0)
        text(canvas, 18, recentY, width - 36, 16, "Recent workspaces",
            color("$faint", 0xff5f6878), 10, ModuleAlignment.left);
    foreach (index, path; recent)
    {
        if (index >= 2)
            break;
        drawButton(canvas, 18 + cast(int) index * 120, recentY + 18, 112, 24,
            30 + cast(int) index, baseName(path), false, path);
    }

    drawButton(canvas, 18, height - 42, 88, 30, 41, "Clear key", false);
    drawButton(canvas, width - 160, height - 42, 64, 30, 42, "Close", false);
    drawButton(canvas, width - 88, height - 42, 70, 30, 43, "Save", true);
}

export extern(C) int aurora_ui_module_input(int kind, int x, int y,
    int button, int wheel, int width, int height, int key, uint modifiers)
{
    if (kind == ModuleInputKind.pointerMove)
    {
        updateCursor(x, y);
        return 0;
    }
    if (mode == ButtonMode)
    {
        if (kind == ModuleInputKind.pointerDown && button == 1)
        {
            if (host !is null && host.popupOpen !is null)
            {
                loadForm();
                focus = FieldBase;
                return host.popupOpen(cast(void*) host.context,
                    "@exe/settings.dll", 440, 640, "{\"mode\":1}") != 0 ? 1 : 0;
            }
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
        if (key == ModuleKey.tab)
        {
            focus = (focus + 1) % FieldCount;
            return 1;
        }
        if (key == ModuleKey.enter)
        {
            save();
            return 1;
        }
        const field = focus;
        if (key == ModuleKey.backspace)
        {
            if (values[field].length > 0)
                values[field] = values[field][0 .. $ - 1];
            return 1;
        }
        const character = keyChar(key, modifiers);
        if (character != 0)
        {
            values[field] ~= character;
            return 1;
        }
        return 0;
    }
    if (kind == ModuleInputKind.pointerDown && button == 1)
    {
        foreach (hit; hits)
            if (contains(hit, x, y))
            {
                if (hit.kind >= 10 && hit.kind < 10 + FieldCount)
                    focus = hit.kind - 10;
                else if (hit.kind == 1)
                {
                    if (host !is null && host.popupOpen !is null)
                        host.popupOpen(cast(void*) host.context,
                            "@exe/settings.dll", 440, 640, "{\"mode\":1}");
                }
                else if (hit.kind == 2)
                {
                    values[FieldBase] = openCodeBaseUrl;
                    values[FieldModel] = openCodeModel;
                    keySet = loadSettings().openCodeKey.length > 0;
                    focus = FieldBase;
                }
                else if (hit.kind == 3)
                {
                    values[FieldBase] = openAiBaseUrl;
                    values[FieldModel] = openAiModel;
                    keySet = loadSettings().openAiKey.length > 0;
                    focus = FieldBase;
                }
                else if (hit.kind == 20)
                    thinkingOn = !thinkingOn;
                else if (hit.kind == 21)
                    toolsOn = !toolsOn;
                else if (hit.kind == 22)
                    allowWrites = !allowWrites;
                else if (hit.kind == 23)
                    planOn = !planOn;
                else if (hit.kind == 51)
                    saveProfile();
                else if (hit.kind == 60)
                {
                    if (host !is null && host.chooseFolder !is null)
                    {
                        char[4096] buffer;
                        const length = host.chooseFolder(cast(void*) host.context,
                            toStringz(values[FieldWorkspace]), buffer.ptr,
                            cast(int) buffer.length);
                        if (length > 0)
                            values[FieldWorkspace] =
                                buffer[0 .. cast(size_t) length].idup;
                    }
                }
                else if (hit.kind == 52 || hit.kind == 53)
                {
                    const index = hit.kind - 52;
                    if (index < profiles.length)
                    {
                        const fields = profiles[cast(size_t) index].split("|");
                        if (fields.length >= 3)
                        {
                            values[FieldBase] = fields[1];
                            values[FieldModel] = fields[2];
                            focus = FieldBase;
                        }
                    }
                }
                else if (hit.kind == 30 || hit.kind == 31)
                    values[FieldWorkspace] = hit.data;
                else if (hit.kind == 41)
                    clearKey();
                else if (hit.kind == 42)
                    closePopup();
                else if (hit.kind == 43)
                    save();
                return 1;
            }
    }
    return 0;
}
