module settings_module;

import aurorahost.module_runtime : initializeModuleRuntime, releaseModuleMemory,
    RetirableModule;

mixin RetirableModule;
import aurorahost.ui_module_abi;
import aurorahost.module_ui;
mixin ModuleControls;
import opencodelite.settings;
import std.file : isDir, exists;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : baseName, isAbsolute;
import std.string : fromStringz, indexOf, split, splitLines, strip, toStringz;

private enum int ButtonMode = 0;
private enum int SettingsMode = 1;
private enum int FieldBase = 0;
private enum int FieldModel = 1;
private enum int FieldWorkspace = 2;
private enum int FieldKey = 3;
private enum int FieldProfile = 4;
private enum int FieldCount = 5;


private __gshared int mode;
private __gshared int focus;
private __gshared ModuleLineEdit editor;
private __gshared string[FieldCount] values;
private __gshared bool keySet;
private __gshared bool thinkingOn;
private __gshared bool toolsOn;
private __gshared bool allowWrites;
private __gshared bool planOn, commandsOn, keylessLocal;
private __gshared LiteSettings original;
private __gshared string feedback;
private __gshared bool clearOnSave;
private __gshared string[] recent;
private __gshared string[] profiles;

private __gshared string stateText;

private void loadForm()
{
    auto settings = loadSettings();
    values[FieldBase] = settings.baseUrl;
    values[FieldModel] = settings.model;
    values[FieldWorkspace] = settings.workspace;
    values[FieldKey] = "";
    original = settings;
    feedback = "";
    clearOnSave = false;
    keySet = settings.apiKey.length != 0;
    commandsOn = settings.commandsOn;
    keylessLocal = settings.keylessLocal;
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

private bool dirty()
{
    return values[FieldBase].strip != original.baseUrl ||
        values[FieldModel].strip != original.model ||
        values[FieldWorkspace].strip != original.workspace ||
        values[FieldKey].strip.length || clearOnSave ||
        thinkingOn != original.thinkingOn || toolsOn != original.toolsOn ||
        commandsOn != original.commandsOn || planOn != original.planOn ||
        allowWrites != original.allowWrites || keylessLocal != original.keylessLocal;
}

private void selectBase(string base, string model)
{
    values[FieldBase] = base;
    values[FieldModel] = model;
    values[FieldKey] = "";
    keySet = providerKey(original, base).length != 0;
    clearOnSave = false;
    feedback = "";
    focus = FieldBase;
    keylessLocal = isLoopback(base);
}

private void workspaceEdited()
{
    // Permission toggles refer to the current project. A different root
    // always starts with reads, even when selected via a recent folder.
    allowWrites = commandsOn = false;
}

export extern(C) void aurora_ui_module_folder_selected(const(char)* path)
{
    if (path is null || mode != SettingsMode) return;
    const selected = fromStringz(path).idup;
    if (values[FieldWorkspace] != selected) workspaceEdited();
    values[FieldWorkspace] = selected;
    focus = FieldWorkspace;
    editor.reset();
    feedback = "";
}

private void save()
{
    if (!dirty()) return;
    auto settings = loadSettings();
    const base = values[FieldBase].strip;
    const model = values[FieldModel].strip;
    const workspace = values[FieldWorkspace].strip;
    ProviderUrl url;
    if (!parseProviderUrl(base, url) || !model.length)
    {
        feedback = "Enter an HTTP(S) base URL and a model.";
        return;
    }
    if (!validApiKey(values[FieldKey].strip))
    {
        feedback = "Check the API key for spaces or line breaks.";
        return;
    }
    if (workspace.length && workspace != original.workspace &&
        (!isAbsolute(workspace) || !exists(workspace) || !isDir(workspace)))
    {
        feedback = "Choose an existing folder for the workspace.";
        return;
    }
    const key = values[FieldKey].strip;
    settings.apiKey = key.length ? key : clearOnSave ? "" : providerKey(settings, base);
    settings.baseUrl = base;
    settings.model = model;
    settings.keylessLocal = keylessLocal && isLoopback(base);
    rememberProvider(settings);
    rememberWorkspace(settings, workspace);
    settings.thinkingOn = thinkingOn;
    settings.toolsOn = toolsOn;
    settings.allowWrites = allowWrites;
    settings.commandsOn = commandsOn;
    settings.planOn = planOn;
    try saveSettings(settings);
    catch (Exception) { feedback = "Could not save settings. Try again."; return; }
    dispatch("settings-changed");
    closePopup();
}

private void saveProfile()
{
    const name = values[FieldProfile].strip;
    const base = values[FieldBase].strip;
    const model = values[FieldModel].strip;
    ProviderUrl url;
    if (!name.length || !parseProviderUrl(base, url) || !model.length ||
        name.indexOf('|') >= 0 || model.indexOf('|') >= 0)
    {
        feedback = "Enter a profile name, base URL and model.";
        return;
    }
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
    feedback = "Saved the model and URL as a profile.";
    values[FieldProfile] = "";
    dispatch("settings-changed");
}

private void drawField(CanvasApi* canvas, int x, int y, int width, int field,
    string value, bool secret)
{
    const active = focus == field;
    canvas.roundedRect(canvas.context, x, y, width, 32, 8,
        color("$canvas", 0xff0f1117),
        active ? color("$accent", 0xff4f8cff)
               : color("$border", 0xff3a3a45), 1);
    string shown = secret && value.length ? "••••••••" : value;
    if (active)
    {
        if (editor.selected())
            canvas.fillRect(canvas.context, x + 5, y + 4, width - 10, 24,
                color("$railSelection", 0xff302c4a));
        shown = editor.display(value, secret);
    }
    shown = fitText(canvas, shown, width - 16, 12, active || field == FieldWorkspace);
    if (shown.length == 0)
        shown = field == FieldKey && keySet ? "Key set — blank keeps it" :
            field == FieldWorkspace ? "Folder for read/write tools" : "";
    text(canvas, x + 8, y, width - 16, 32, shown,
        field == FieldKey && keySet && value.length == 0
            ? color("$faint", 0xff5f6878)
            : color("$text", 0xffe8ecf4), 12, ModuleAlignment.left);
    addHit(10 + field, x, y, width, 32, "", 2);
}

private void drawToggle(CanvasApi* canvas, int y, int kind, bool value,
    string label)
{
    const x = kind == 22 || kind == 24 || kind == 25 ? 226 : 18;
    const enabled = (kind != 22 && kind != 24) ||
        (!planOn && toolsOn && values[FieldWorkspace].strip.length);
    canvas.roundedRect(canvas.context, x, y + 2, 18, 18, 5,
        value && enabled ? color("$accentStrong", 0xff6555d9)
              : color("$canvas", 0xff0f1117),
        color("$border", 0xff3a3a45), 1);
    if (value && enabled)
        text(canvas, x, y + 2, 18, 18, "✓",
            color("$white", 0xffffffff), 12, ModuleAlignment.center);
    text(canvas, x + 26, y, 170, 22, label,
        enabled ? color("$text", 0xffe8ecf4) : color("$faint", 0xff9598b0),
        12, ModuleAlignment.left);
    if (enabled) addHit(kind, x, y, 194, 22);
}

private void drawButton(CanvasApi* canvas, int x, int y, int width, int height,
    int kind, string label, bool accent, string data = "")
{
    canvas.roundedRect(canvas.context, x, y, width, height, 8,
        hover.kind == kind ? color(accent ? "$accentHover" : "$buttonHover", 0xff303345)
               : accent ? color("$accentStrong", 0xff4f8cff)
               : color("$panelRaised", 0xff151b25),
        accent ? color("$accentStrong", 0xff4f8cff)
               : color("$border", 0xff3a3a45), 1);
    text(canvas, x, y, width, height, fitText(canvas, label, width - 8, 12),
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
    if (!initializeModuleRuntime()) return 1;
    host = api;
    mode = ButtonMode;
    return 0;
}

export extern(C) void aurora_ui_module_popup_reset()
{
    mode = ButtonMode;
    focus = FieldBase;
    editor.reset();
    values[] = null;
    recent = null;
    profiles = null;
    keySet = false;
    original = LiteSettings.init;
    feedback = "";
    hover = Hit.init;
    hits = null;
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
        if (mode == SettingsMode) loadForm();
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
            hover.kind == 1 ? color("$buttonHover", 0xff303345) : color("$panelRaised", 0xff151b25),
            color("$border", 0xff3a3a45), 1);
        const ink = color("$text", 0xffe8e8ec);
        const cy = height / 2;
        canvas.fillRect(canvas.context, 8, cy - 1, 21, 2, ink);
        canvas.fillRect(canvas.context, 17, cy - 10, 2, 20, ink);
        canvas.roundedRect(canvas.context, 11, cy - 7, 14, 14, 7,
            color("$panel", 0xff1c1c23), ink, 2);
        canvas.roundedRect(canvas.context, 16, cy - 2, 4, 4, 2,
            color("$accent", 0xff8b7cf6), ink, 0);
        text(canvas, 34, 0, width - 37, height, "Settings",
            ink, 13, ModuleAlignment.left);
        addHit(1, 0, 0, width, height);
        return;
    }

    canvas.roundedRect(canvas.context, 0, 0, width, height, 12,
        color("$panel", 0xff12151d), color("$border", 0xff3a3a45), 1);
    text(canvas, 18, 14, width - 36, 24, "Connection",
        color("$text", 0xffe8ecf4), 18, ModuleAlignment.left);
    text(canvas, 18, 40, width - 36, 20,
        "Choose a provider or enter an OpenAI-compatible endpoint.",
        color("$muted", 0xff8b94a7), 11, ModuleAlignment.left);

    const base = values[FieldBase].strip;
    drawButton(canvas, 18, 68, 98, 30, 2, "OpenCode", isOpenCodeBaseUrl(base));
    drawButton(canvas, 122, 68, 98, 30, 3, "OpenAI", isOpenAiBaseUrl(base));
    drawButton(canvas, 226, 68, 116, 30, 4, "CommandCode", isCommandCodeBaseUrl(base));
    drawButton(canvas, 348, 68, 74, 30, 5, "Local", isLoopback(base));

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
    const canImport = (isOpenCodeBaseUrl(base) || isCommandCodeBaseUrl(base)) && !keySet;
    drawField(canvas, 18, 298, width - (canImport ? 152 : 36), FieldKey, values[FieldKey], true);
    if (canImport)
        drawButton(canvas, width - 126, 298, 108, 32, 6, "Use Pro key", false);
    const note = feedback.length ? feedback : clearOnSave && !values[FieldKey].length ?
        "Save to clear the key for this provider." :
        isLoopback(base) && keylessLocal ? "Local server • key optional" :
        !keySet && !values[FieldKey].length ? "Add a key to send messages." :
        "The key is only used for the selected provider.";
    text(canvas, 18, 334, width - 36, 18, fitText(canvas, note, width - 36, 11),
        color("$muted", 0xffacafc3), 11, ModuleAlignment.left);

    drawToggle(canvas, 360, 20, thinkingOn, "Thinking");
    drawToggle(canvas, 386, 21, toolsOn, "Workspace tools");
    drawToggle(canvas, 412, 23, planOn, "Plan mode");
    drawToggle(canvas, 360, 22, allowWrites, "Allow edits");
    drawToggle(canvas, 386, 24, commandsOn, "Allow commands");
    if (isLoopback(base)) drawToggle(canvas, 412, 25, keylessLocal, "Allow without key");
    text(canvas, 18, 439, width - 36, 20, planOn ?
        "Plan is read-only. Turn it off to request edits or commands." :
        !toolsOn || !values[FieldWorkspace].strip.length ?
        "Choose a workspace and enable tools to request edits or commands." :
        "Each edit and command needs your approval.",
        color("$muted", 0xffacafc3), 11, ModuleAlignment.left);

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

    if (keySet || values[FieldKey].length)
        drawButton(canvas, 18, height - 42, 88, 30, 41, "Clear key", false);
    drawButton(canvas, width - 160, height - 42, 64, 30, 42, "Close", false);
    if (dirty())
    {
        text(canvas, 118, height - 42, 140, 30, "Unsaved changes",
            color("$apricot", 0xfff0b78c), 11, ModuleAlignment.left);
        drawButton(canvas, width - 88, height - 42, 70, 30, 43, "Save", true);
    }
    else
        text(canvas, width - 88, height - 42, 70, 30, "Saved",
            color("$faint", 0xff9598b0), 12, ModuleAlignment.center);
}

mixin ModuleInputHandler!handleInput;

private int handleInput(int kind, int x, int y,
    int button, int wheel, int width, int height, int key, uint modifiers)
{
    if (kind == ModuleInputKind.pointerMove)
    {
        return updateCursor(x, y);
    }
    if (mode == ButtonMode)
    {
        if ((kind == ModuleInputKind.pointerDown && button == 1) ||
            (kind == ModuleInputKind.keyDown && (key == ModuleKey.enter || key == ModuleKey.space)))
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
            focus = (focus + ((modifiers & ModuleModifier.shift) ? FieldCount - 1 : 1)) % FieldCount;
            editor.reset();
            return 1;
        }
        if (key == ModuleKey.enter)
        {
            save();
            return 1;
        }
        feedback = "";
        const before = values[focus];
        if (!editor.input(values[focus], key, modifiers)) return 0;
        if (focus == FieldWorkspace && values[focus] != before)
            workspaceEdited();
        if (focus == FieldBase && values[focus] != before)
        {
            keySet = providerKey(original, values[FieldBase].strip).length != 0;
            values[FieldKey] = "";
            clearOnSave = false;
            keylessLocal = false;
        }
        return 1;
    }
    if (kind == ModuleInputKind.pointerDown && button == 1)
    {
        foreach (hit; hits)
            if (hit.contains(x, y))
            {
                editor.reset();
                if (hit.kind >= 10 && hit.kind < 10 + FieldCount)
                    focus = hit.kind - 10;
                else if (hit.kind == 1)
                {
                    if (host !is null && host.popupOpen !is null)
                        host.popupOpen(cast(void*) host.context,
                            "@exe/settings.dll", 440, 640, "{\"mode\":1}");
                }
                else if (hit.kind >= 2 && hit.kind <= 5)
                {
                    const base = [openCodeBaseUrl, openAiBaseUrl, commandCodeBaseUrl,
                        localBaseUrl][hit.kind - 2];
                    selectBase(base, presetModel(original, base));
                }
                else if (hit.kind == 6)
                {
                    const saved = legacyProviderKey(values[FieldBase].strip);
                    if (saved.length) values[FieldKey] = saved;
                    feedback = saved.length ? "Key loaded for this provider. Save to use it."
                        : "No matching saved key found.";
                }
                else if (hit.kind == 20)
                    thinkingOn = !thinkingOn;
                else if (hit.kind == 21)
                    toolsOn = !toolsOn;
                else if (hit.kind == 22)
                    allowWrites = !allowWrites;
                else if (hit.kind == 23)
                    planOn = !planOn;
                else if (hit.kind == 24)
                    commandsOn = !commandsOn;
                else if (hit.kind == 25)
                    keylessLocal = !keylessLocal;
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
                        if (length > 0 && length < buffer.length)
                            aurora_ui_module_folder_selected(buffer.ptr);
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
                            selectBase(fields[1], fields[2]);
                        }
                    }
                }
                else if (hit.kind == 30 || hit.kind == 31)
                {
                    if (values[FieldWorkspace] != hit.data) workspaceEdited();
                    values[FieldWorkspace] = hit.data;
                }
                else if (hit.kind == 41)
                {
                    values[FieldKey] = "";
                    keySet = false;
                    clearOnSave = true;
                    feedback = "";
                }
                else if (hit.kind == 42)
                    closePopup();
                else if (hit.kind == 43)
                    save();
                return 1;
            }
    }
    return 0;
}
