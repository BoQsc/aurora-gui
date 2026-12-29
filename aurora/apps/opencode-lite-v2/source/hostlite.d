module hostlite;

import aurorahost.runtime : runHostWindow;
import aurorahost.scene : createWindow, loadScene, NodeRegistry, SceneWindow;
import aurorahost.host_editor : EditorTextStyle, HostTextEditor;
import aurora.color : Color;
import aurora : Event, GuiWindow, Key;
import aurorahost.console : errLine;
import aurorahost.controller_supervisor : ControllerSupervisor;
import aurorahost.single_instance : HostInstance, activateWindow;
import aurorahost.lifecycle : HostRunJournal;
import opencodelite.controller : LiteController;
import opencodelite.attachments : maxAttachments, saveScreenshot;
import opencodelite.clipboardimage : clipboardPng;
import opencodelite.pluginloader : LitePlugin;
import opencodelite.registryview : RegistryLiteView;
import opencodelite.settings : LiteSettings, loadSettings;
import opencodelite.widgets : universalWidgetFactory;
import opencodelite.messageview : messageListFactory;
import opencodelite.settings_modal : settingsButtonFactory;
import opencodelite.sessionlist : sessionListFactory;
import opencodelite.projectrail : projectRailFactory, chatDividerFactory, configureChatDrags;
import opencodelite.chrome : compactControlFactory, configureChrome;
import opencodelite.commandpalette : commandPaletteFactory;
import std.conv : to;
import std.file : exists, mkdirRecurse, readText, thisExePath, write;
import std.path : buildPath, dirName;
import std.process : environment;
import std.json : JSONType, parseJSON;
import std.string : replace;
import core.sys.windows.windef : RECT;
import core.sys.windows.winuser : GetDC, GetSystemMetrics, ReleaseDC,
    SM_CXSCREEN, SM_CYSCREEN, SPI_GETWORKAREA, SystemParametersInfoW;
import core.sys.windows.wingdi : GetDeviceCaps, LOGPIXELSX;


private enum EmbeddedScene = import("lite.scene.json");

private void highlightReview(HostTextEditor editor)
{
    const text = editor.textView();
    EditorTextStyle[] styles;
    size_t start;
    bool patch;
    foreach (i; 0 .. text.length + 1)
    {
        if (i < text.length && text[i] != '\n') continue;
        const line = text[start .. i];
        if (line.length >= 2 && line[0 .. 2] == "@@"d) patch = true;
        if (line.length >= 4 && line[0 .. 4] == "*** "d)
        {
            patch = true;
            styles ~= EditorTextStyle(start, i, Color.rgb(182, 170, 255));
        }
        else if (patch && line.length && (line[0] == '+' || line[0] == '-'))
        {
            const added = line[0] == '+';
            styles ~= EditorTextStyle(start, i,
                added ? Color.rgb(131, 224, 188) : Color.rgb(251, 156, 169),
                added ? Color.rgb(24, 50, 45) : Color.rgb(55, 33, 45), true, true);
        }
        start = i + 1;
    }
    editor.setTextStyles(styles);
}

// Scene reload rebinds editor event handlers. Reattach the app's visual
// behavior to both retained editors and replacements before refreshing text.
private void configureEditors(NodeRegistry registry)
{
    configureChrome(&registry.widget);
    configureChatDrags(&registry.widget);
    if (auto composer = cast(HostTextEditor) registry.widget("lite-input"))
    {
        composer.setWordWrap(true);
        composer.setShowBorder(false);
        composer.setPadding(6);
        composer.onPathsDropped = delegate(string[] paths)
        {
            foreach (i, path; paths)
            {
                if (i == maxAttachments)
                {
                    registry.dispatchAction("lite-input", "attach-error:Up to six attachments per message.");
                    break;
                }
                registry.dispatchAction("lite-input", "attach-path:" ~ path);
            }
        };
    }
    if (auto review = cast(HostTextEditor) registry.widget("approval-text"))
    {
        review.setWordWrap(true);
        review.startAtTop = true;
        auto notify = review.onChanged;
        review.onChanged = delegate()
        {
            highlightReview(review);
            if (notify !is null) notify();
        };
        highlightReview(review);
    }
}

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

// Pre-bootstrap releases left no version marker. Match only shipped scene
// images so a local redesign is never mistaken for a stock installation.
private bool shippedScene(string local)
{
    import std.digest : toHexString;
    import std.digest.sha : sha256Of;

    immutable string[] known = [
        "C88A1E053949A75A7B6A2F8FD899D7C20DD5470EA0739B673C2AE72765208A86", // 92764ba17
        "82E28C645D8C14C2D2E64A776877E0726C652EB3629B90C04B47BA9784E39039", // b638f87da
        "F01A29018D36285FDCE94C96FED8FF4CF1ABFFF941800F1F8AD453BD1091DD29", // 9145515ad
        "B7C0E2D773AB8790A5F5B0D123A8C000E9962CDFFB278AFDEA03354FA7CAD9CA", // 5933259de
        "34A64F194F645AF3A048749D1A3DA6F98D055B517A8D264D3C5C056467F9442D", // 402a7b679
        "2853F0C9CDB3D24B8BF87A114D5556F1A9F2AF4A8C34633A4DCDBDAB73C21031", // b28ce3c68
        "27328E744667418E766ECE559239B8FFB963FDF53DB4517FED366E79447226F9", // a85ea1b04
        "ED62AD316E07F431F7415F356C0B45C782AA826AF87E71892B1C98E1DBF6FD29", // 2b4f8b2a6
        "61066809D9014702D28293AB078B32A09BD47AA138B948E85388D8A57DB1AE3A", // 0d3802893
        "612C3482AB0ECE6C2E75A6C081981C5E3444D6FCCBC9ACE664D08801ADE67F45", // 0ac908f3f
        "1EB4C9F37B409F78C75931EBC05E5BA2A693712CA9E32F9B5C16EDF5F2B18787", // 76044e336
        "ABEE1B28092095C813DB28564C496B423F514C8873E8D7C2C2D02F25B0802615", // 2f8b6fa6b
        "071732861905BDA5A556D65E973BD2057F311FF9F3BB0D65928CC86DEB748F08", // 9145cd10b
    ];
    const hash = toHexString(sha256Of(local.replace("\r\n", "\n")));
    foreach (image; known)
        if (image == hash) return true;
    return false;
}

private string embeddedScenePath()
{
    const directory = stateDirectory();
    if (!exists(directory))
        mkdirRecurse(directory);
    const path = buildPath(directory, "lite.scene.json");
    const bootstrapPath = buildPath(directory, "lite.scene.bootstrap.json");
    const previousPath = buildPath(directory, "lite.scene.previous.json");
    const hasLocal = exists(path);
    const local = hasLocal ? readText(path) : "";
    bool refresh;
    if (!hasLocal)
        refresh = true;
    else if (local == EmbeddedScene)
        refresh = false;
    else
    {
        // User-editable copies must survive delivery of new defaults.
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
        if (bootstrapMatches || shippedScene(local))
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
        registry.components.register("opencode.projects", projectRailFactory(&registry.widget));
        registry.components.register("opencode.divider", chatDividerFactory(&registry.widget));
        registry.components.register("opencode.control", compactControlFactory());
        const settings = loadSettings();
        auto window = createWindow(scene, registry, startMinimized, false,
            noActivate, true);
        configureEditors(registry);
        registry.onAfterApply = delegate() { configureEditors(registry); };
        window.globalKeyHandler = delegate(ref Event event)
        {
            if (event.alt() || event.shift() || event.repeat ||
                window.root().topmostPopupSurface() !is null)
                return false;
            if (!event.control())
            {
                if (event.key == Key.f1)
                {
                    registry.dispatchAction("commands-button", "help");
                    return true;
                }
                if (event.key != Key.escape) return false;
                auto closeReview = registry.widget("review-close");
                if (closeReview !is null && closeReview.visible())
                    registry.dispatchAction("review-close", "close-review");
                else if (registry.widget("lite-search") is window.focusedWidget())
                {
                    registry.dispatchAction("lite-search", "clear-search");
                    registry.activate("lite-input");
                }
                else if (registry.text("lite-send") == "Stop")
                    registry.dispatchAction("lite-send", "stop");
                else return false;
                return true;
            }
            if (event.key >= Key.digit1 && event.key <= Key.digit9)
            {
                registry.dispatchAction("projects-panel", "project-number:" ~
                    to!string(cast(int)event.key - cast(int)Key.digit1));
                return true;
            }
            switch (event.key)
            {
                case Key.k:
                case Key.p: return registry.activate("commands-button");
                case Key.n: return registry.activate("new-session");
                case Key.comma: return registry.activate("settings-button");
                case Key.f: registry.dispatchAction("lite-search", "focus-search"); return true;
                case Key.b: registry.dispatchAction("sidebar-toggle", "toggle-sidebar"); return true;
                case Key.l: registry.dispatchAction("lite-input", "focus-composer"); return true;
                case Key.o: registry.dispatchAction("attach-file", "attach"); return true;
                case Key.v:
                    if (event.synthetic || registry.widget("lite-input") is null ||
                        window.focusedWidget() !is registry.widget("lite-input"))
                        return false;
                    try
                    {
                        auto png = clipboardPng();
                        if (!png.length) return false;
                        registry.dispatchAction("lite-input", "attach-image:" ~ saveScreenshot(png));
                    }
                    catch (Exception problem)
                        registry.dispatchAction("lite-input", "attach-error:" ~ problem.msg);
                    return true;
                default: return false;
            }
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
                auto refresh = registry.onAfterApply;
                registry.onAfterApply = delegate()
                {
                    configureEditors(registry);
                    if (refresh !is null) refresh();
                };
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
        registry.onAfterApply = delegate()
        {
            configureEditors(registry);
            controller.refreshView();
        };
        controller.refreshView();
        const result = runHostWindow(window, registry, false, scenePath, watch,
            controlPort, allowForcedTermination, allowInjectedInput);
        controller.prepareClose();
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
