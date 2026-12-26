module hostlite;

import aurorahost.runtime : runHostWindow;
import aurorahost.scene : createWindow, loadScene, NodeRegistry, SceneWindow;
import aurora : Event, GuiWindow, Key;
import aurorahost.console : errLine;
import aurorahost.controller_supervisor : ControllerSupervisor;
import aurorahost.single_instance : HostInstance, activateWindow;
import aurorahost.lifecycle : HostRunJournal;
import opencodelite.controller : LiteController;
import opencodelite.pluginloader : LitePlugin;
import opencodelite.registryview : RegistryLiteView;
import opencodelite.settings : LiteSettings, loadSettings;
import opencodelite.widgets : universalWidgetFactory;
import opencodelite.messageview : messageListFactory;
import opencodelite.settings_modal : settingsButtonFactory;
import opencodelite.sessionlist : sessionListFactory;
import opencodelite.commandpalette : commandPaletteFactory;
import std.conv : to;
import std.file : exists, mkdirRecurse, readText, thisExePath, write;
import std.path : buildPath, dirName;
import std.process : environment;
import std.json : JSONType, parseJSON;
import std.string : indexOf;
import core.sys.windows.windef : RECT;
import core.sys.windows.winuser : GetDC, GetSystemMetrics, ReleaseDC,
    SM_CXSCREEN, SM_CYSCREEN, SPI_GETWORKAREA, SystemParametersInfoW;
import core.sys.windows.wingdi : GetDeviceCaps, LOGPIXELSX;


private enum EmbeddedScene = import("lite.scene.json");

private string stateDirectory()
{
    auto overrideDir = environment.get("AURORA_LITE_STATE_DIR", "");
    if (overrideDir.length > 0)
        return overrideDir;
    auto root = environment.get("LOCALAPPDATA", "");
    if (root.length == 0) root = ".";
    const directory = buildPath(root, "AuroraOpenCodeLiteV2");
    if (!exists(directory)) mkdirRecurse(directory);
    return directory;
}

private string windowStatePath()
{
    const directory = stateDirectory();
    if (!exists(directory)) mkdirRecurse(directory);
    return buildPath(directory, "window.json");
}

private int systemDpi()
{
    auto dc = GetDC(null);
    if (dc !is null)
    {
        const value = GetDeviceCaps(dc, LOGPIXELSX);
        ReleaseDC(null, dc);
        if (value > 0)
            return value;
    }
    return 96;
}

/// Primary-monitor work area in Aurora logical units (96 DPI).
private bool logicalWorkArea(out int width, out int height)
{
    RECT work;
    if (SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0) == 0)
    {
        const screenWidth = GetSystemMetrics(SM_CXSCREEN);
        const screenHeight = GetSystemMetrics(SM_CYSCREEN);
        if (screenWidth <= 0 || screenHeight <= 0)
            return false;
        work = RECT(0, 0, screenWidth, screenHeight);
    }
    const pixelWidth = work.right - work.left;
    const pixelHeight = work.bottom - work.top;
    if (pixelWidth <= 0 || pixelHeight <= 0)
        return false;
    const dpi = systemDpi();
    const scale = dpi > 0 ? cast(double) dpi / 96.0 : 1.0;
    width = cast(int) (pixelWidth / scale);
    height = cast(int) (pixelHeight / scale);
    return width > 0 && height > 0;
}

private enum int WindowEdgeMargin = 40;

private void restoreWindowState(ref SceneWindow sceneWindow)
{
    const path = windowStatePath();
    if (!exists(path)) return;
    const designedWidth = sceneWindow.width;
    const designedHeight = sceneWindow.height;
    try
    {
        const state = parseJSON(readText(path));
        if (auto value = "width" in state.object)
            if ((*value).type == JSONType.integer)
                sceneWindow.width = cast(int) (*value).integer;
        if (auto value = "height" in state.object)
            if ((*value).type == JSONType.integer)
                sceneWindow.height = cast(int) (*value).integer;
        const minimumWidth = sceneWindow.minWidth > 0
            ? sceneWindow.minWidth : 800;
        const minimumHeight = sceneWindow.minHeight > 0
            ? sceneWindow.minHeight : 600;
        if (sceneWindow.width < minimumWidth)
            sceneWindow.width = designedWidth >= minimumWidth
                ? designedWidth : minimumWidth;
        if (sceneWindow.height < minimumHeight)
            sceneWindow.height = designedHeight >= minimumHeight
                ? designedHeight : minimumHeight;
        if (sceneWindow.width > 10000) sceneWindow.width = 10000;
        if (sceneWindow.height > 10000) sceneWindow.height = 10000;
        // Saved sizes are logical client units, so compare them with the
        // DPI-aware logical work area (not raw physical screen pixels). A
        // maximized size persisted as a normal size otherwise becomes a
        // full-work-area window on scaled displays and hides its resize edges.
        int workWidth, workHeight;
        if (logicalWorkArea(workWidth, workHeight))
        {
            if (sceneWindow.width > workWidth - WindowEdgeMargin)
                sceneWindow.width = designedWidth;
            if (sceneWindow.height > workHeight - WindowEdgeMargin)
                sceneWindow.height = designedHeight;
        }
    }
    catch (Exception)
    {
    }
}

private void saveWindowState(GuiWindow window)
{
    const size = window.logicalClientSize();
    int savedWidth = size.width;
    int savedHeight = size.height;
    int workWidth, workHeight;
    if (logicalWorkArea(workWidth, workHeight) &&
        (savedWidth > workWidth - WindowEdgeMargin ||
         savedHeight > workHeight - WindowEdgeMargin))
    {
        // Do not persist a maximized/full-work-area size as the normal size.
        const designed = window.designedClientSize();
        savedWidth = designed.width;
        savedHeight = designed.height;
    }
    write(windowStatePath(), "{\"width\":" ~ to!string(savedWidth) ~
        ",\"height\":" ~ to!string(savedHeight) ~ "}\n");
}

private string embeddedScenePath()
{
    const directory = stateDirectory();
    if (!exists(directory))
        mkdirRecurse(directory);
    const path = buildPath(directory, "lite.scene.json");
    const bootstrapPath = buildPath(directory, "lite.scene.bootstrap.json");
    const previousPath = buildPath(directory, "lite.scene.previous.json");
    string local;
    bool hasLocal;
    try
    {
        if (exists(path))
        {
            local = readText(path);
            hasLocal = true;
        }
    }
    catch (Exception)
    {
        hasLocal = false;
    }
    bool refresh;
    if (!hasLocal)
        refresh = true;
    else if (local == EmbeddedScene)
        refresh = false;
    else
    {
        // The scene file is live-editable, so only replace it when it is an
        // untouched copy of an earlier embedded default. Existing installs
        // predate the bootstrap marker; those legacy defaults (raw hex colors
        // and no design tokens) must be upgraded so app updates are visible.
        bool bootstrapMatches;
        try
        {
            bootstrapMatches = exists(bootstrapPath) &&
                readText(bootstrapPath) == local;
        }
        catch (Exception)
        {
            bootstrapMatches = false;
        }
        const legacyDefault = local.indexOf("\"design\"") < 0 ||
            local.indexOf("\"background\": \"#") >= 0 ||
            local.indexOf("\"write-toggle\"") < 0;
        if (bootstrapMatches || (!exists(bootstrapPath) && legacyDefault))
            refresh = true;
    }
    if (refresh)
    {
        try
        {
            if (hasLocal && local != EmbeddedScene && !exists(previousPath))
                write(previousPath, local);
        }
        catch (Exception)
        {
        }
        write(path, EmbeddedScene);
    }
    try
    {
        if (!exists(bootstrapPath) || readText(bootstrapPath) != EmbeddedScene)
            write(bootstrapPath, EmbeddedScene);
    }
    catch (Exception)
    {
    }
    return path;
}

int main(string[] args)
{
    string scenePath;
    bool watch = true;
    bool externalController;
    ushort listenPort;
    ushort controlPort;
    string pluginPath;
    bool pluginDisabled;
    bool embeddedController;
    bool singleInstance = true;
    bool allowDuplicateInstance;
    string instanceGroup;
    bool noActivate;
    ushort controllerPort = 8792;
    bool startMinimized;
    string stateDir;
    bool allowTermination;
    bool allowInjectedInput;
    for (size_t index = 1; index < args.length; ++index)
    {
        if (args[index] == "--scene" && index + 1 < args.length)
        {
            scenePath = args[index + 1];
            ++index;
        }
        else if (args[index] == "--external-controller")
            externalController = true;
        else if (args[index] == "--listen" && index + 1 < args.length)
        {
            listenPort = to!ushort(args[index + 1]);
            externalController = true;
            ++index;
        }
        else if (args[index] == "--control-port" && index + 1 < args.length)
        {
            controlPort = to!ushort(args[index + 1]);
            ++index;
        }
        else if (args[index] == "--plugin" && index + 1 < args.length)
        {
            pluginPath = args[index + 1];
            ++index;
        }
        else if (args[index] == "--no-plugin")
            pluginDisabled = true;
        else if (args[index] == "--embedded-controller")
            embeddedController = true;
        else if (args[index] == "--no-single-instance")
            singleInstance = false;
        else if (args[index] == "--allow-duplicate-instance")
            allowDuplicateInstance = true;
        else if (args[index] == "--instance-group" && index + 1 < args.length)
        {
            instanceGroup = args[index + 1];
            ++index;
        }
        else if (args[index] == "--no-activate")
            noActivate = true;
        else if (args[index] == "--controller-port" && index + 1 < args.length)
        {
            controllerPort = to!ushort(args[index + 1]);
            ++index;
        }
        else if (args[index] == "--start-minimized")
            startMinimized = true;
        else if (args[index] == "--state-dir" && index + 1 < args.length)
        {
            stateDir = args[index + 1];
            ++index;
        }
        else if (args[index] == "--headless")
        {
            startMinimized = true;
            noActivate = true;
        }
        else if (args[index] == "--allow-termination")
            allowTermination = true;
        else if (args[index] == "--allow-injected-input")
            allowInjectedInput = true;
    }
    if (stateDir.length > 0)
        environment["AURORA_LITE_STATE_DIR"] = stateDir;
    if (controlPort != 0)
        controllerPort = controlPort;
    if (scenePath.length == 0)
        scenePath = embeddedScenePath();
    const journalAppId = "AuroraOpenCodeLiteV2" ~
        (instanceGroup.length > 0 ? "-" ~ instanceGroup : "");
    // The production window rejects external force-kill; tests and isolated
    // groups are disposable, and the flags mark an intentional disposable run.
    const allowForcedTermination = allowTermination || !singleInstance ||
        allowDuplicateInstance || instanceGroup.length > 0;

    try
    {
        auto scene = loadScene(scenePath);
        restoreWindowState(scene.window);
        HostInstance instance;
        if (singleInstance)
        {
            const instanceKey = "AuroraOpenCodeLiteV2|" ~ scene.window.title ~
                (instanceGroup.length > 0 ? "|" ~ instanceGroup : "");
            if (allowDuplicateInstance)
                instance.release(); // Explicitly intentional multi-instance run.
            else
            if (!instance.acquire(instanceKey))
            {
                if (!activateWindow(scene.window.title))
                    errLine("hostlite: existing instance has no visible window");
                return 0;
            }
        }
        HostRunJournal journal;
        journal.begin(journalAppId);
        if (journal.previousUnclean)
            errLine("hostlite: previous run ended without an intentional close");
        auto registry = new NodeRegistry();
        registry.components.register("opencode.universal", universalWidgetFactory());
        registry.components.register("opencode.messages", messageListFactory());
        registry.components.register("opencode.settings", settingsButtonFactory());
        registry.components.register("opencode.sessions", sessionListFactory());
        registry.components.register("opencode.commands", commandPaletteFactory());
        const settings = loadSettings();
        auto window = createWindow(scene, registry, startMinimized, false,
            noActivate);
        window.globalKeyHandler = delegate(ref Event event)
        {
            if (!event.control() || event.alt() || event.shift())
                return false;
            if (event.key == Key.k)
                return registry.activate("commands-button");
            if (event.key == Key.p)
                return registry.activate("commands-button");
            if (event.key == Key.n)
                return registry.activate("new-session");
            if (event.key == Key.comma)
                return registry.activate("settings-button");
            return false;
        };
        if (scene.window.minWidth > 0 || scene.window.minHeight > 0)
            window.setMinimumSize(scene.window.minWidth, scene.window.minHeight);
        const controllerExe = buildPath(dirName(thisExePath()),
            "aurora-opencode-lite-v2-controller.exe");
        // Production default: isolate the controller in its own process so a
        // native fault in a network worker cannot take down the host window.
        // In-process plugins remain an explicit `--plugin` live-dev opt-in.
        if (!externalController && !embeddedController && pluginPath.length == 0 &&
            !pluginDisabled && exists(controllerExe))
        {
            auto supervisor = new ControllerSupervisor(controllerExe,
                controllerPort, 10, 500,
                delegate(string text) { errLine("hostlite: " ~ text); });
            supervisor.start();
            const result = runHostWindow(window, registry, true, scenePath,
                watch, controllerPort, allowForcedTermination,
                allowInjectedInput);
            saveWindowState(window);
            journal.close("window closed");
            return result;
        }
        if (externalController)
        {
            const result = runHostWindow(window, registry, true, scenePath,
                watch, listenPort, allowForcedTermination,
                allowInjectedInput);
            saveWindowState(window);
            journal.close("window closed");
            return result;
        }
        if (pluginPath.length == 0 && !pluginDisabled)
        {
            auto bundled = buildPath(dirName(thisExePath()),
                "opencode-lite-v2-controller.dll");
            if (exists(bundled))
                pluginPath = bundled;
        }
        if (pluginPath.length != 0)
        {
            try
            {
                errLine(
                    "hostlite: loading in-process plugin (not process-isolated): " ~
                    pluginPath);
                auto plugin = new LitePlugin(registry, pluginPath);
                scope (exit) plugin.dispose();
                errLine("hostlite: plugin initialized");
                const result = runHostWindow(window, registry, false,
                    scenePath, watch, controlPort, allowForcedTermination,
                    allowInjectedInput);
                saveWindowState(window);
                errLine("hostlite: plugin host loop returned " ~
                    to!string(result));
                journal.close("window closed");
                return result;
            }
            catch (Exception error)
            {
                // A broken optional plugin must not prevent the embedded
                // controller from starting.
                errLine("hostlite: plugin fallback: " ~ error.msg);
            }
        }
        auto controller = new LiteController(
            new RegistryLiteView(registry), settings);
        registry.onAction = &controller.handleAction;
        registry.onService = &controller.service;
        registry.onAfterApply = &controller.refreshView;
        controller.refreshView();
        const result = runHostWindow(window, registry, false, scenePath, watch,
            controlPort, allowForcedTermination, allowInjectedInput);
        saveWindowState(window);
        journal.close("window closed");
        return result;
    }
    catch (Exception error)
    {
        HostRunJournal.recordFailure(journalAppId, error.msg);
        errLine("hostlite: " ~ error.msg);
        return 1;
    }
}
