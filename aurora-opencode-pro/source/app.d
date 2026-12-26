module app;

import aurora;
import auroraopencode.appicon : applicationIconPath;
import auroraopencode.appui : OpenCodeRoot, startStartupRestorePreload,
    commandLineConversationsProjectName;
import auroraopencode.core : opencodeTheme;
import auroraopencode.crashguard : installCrashHandler, runGuarded,
    runResolveCrashMode;
import auroraopencode.emergency : stopEmergencyWatchdog;
import auroraopencode.logging : logInfo, logLaunch;
import auroraopencode.sessionserver : runSessionServer;
import auroraopencode.supportlog : beginRunLifecycle, markRunCleanExit;
import auroraopencode.uipriority : promoteUiThread;
import auroraopencode.updater : runUpdateHelperMode;
import core.thread : Thread;
import core.time : msecs, MonoTime, seconds;
import std.array : join;
import std.conv : to;
import std.stdio : stderr, stdin, stdout, writeln;
import std.string : strip;
import std.utf : toUTF32;

/// An offscreen UI: the real widgets and a test driver, with no window shown.
private struct OffscreenUi
{
    GuiWindow window;
    OpenCodeRoot root;
    UiTestDriver driver;
}

private OffscreenUi openOffscreen(string title, RendererPreference renderer)
{
    WindowOptions options;
    options.title = title;
    options.width = 1200;
    options.height = 800;
    options.decorated = false;
    options.darkTitleBar = true;
    options.iconPath = applicationIconPath();
    options.renderer = renderer;
    OffscreenUi ui;
    ui.window = new GuiWindow(options, opencodeTheme());
    ui.root = new OpenCodeRoot(ui.window);
    ui.window.setRoot(ui.root);
    ui.driver = new UiTestDriver(ui.window);
    ui.driver.paint();
    ui.root.tickTree(0.02);
    ui.driver.paint();
    return ui;
}

/// Submit one prompt through the real input widget and wait for the turn to
/// finish. Returns the assistant's final text for the active conversation. With
/// `showProgress`, the live phase and output-token count are updated in place
/// on stderr while the reply streams, so a console session shows the turn
/// advancing instead of going silent until it completes.
private string submitPrompt(ref OffscreenUi ui, string message, bool verbose,
    bool showProgress = false)
{
    auto inputWidget = findById(ui.root, "oc-input");
    if (inputWidget !is null)
    {
        auto input = cast(TextArea) inputWidget;
        input.requestFocus();
        ui.root.tickTree(0.02);
        ui.driver.text(toUTF32(message));
        ui.root.tickTree(0.02);
        if (verbose) writeln("typed: ", input.textUtf8());
        ui.driver.pressKey(Key.enter);
    }
    ui.root.tickTree(0.02);
    if (verbose) printDiagnostics(ui.root, "after send");
    // A turn that calls tools can run well past two minutes; wait generously so
    // a slow reply is not cut off and reported as "no reply" while it is still
    // working. The console session is interactive, so the user can interrupt.
    const deadline = MonoTime.currTime + seconds(1800);
    auto progressAt = MonoTime.currTime;
    while (MonoTime.currTime < deadline)
    {
        ui.root.tickTree(0.03);
        Thread.sleep(30.msecs);
        ui.driver.paint();
        if (showProgress) showReplyProgress(ui.root, progressAt);
        auto sendWidget = findById(ui.root, "oc-send");
        if (sendWidget !is null)
        {
            auto button = cast(Button) sendWidget;
            // "Continue" is the settled state for a turn whose recorded work
            // remains open. Waiting only for "Send" made the console loop hang
            // after every unfinished-plan turn even though the turn had ended.
            if (button.text() == "Send" || button.text() == "Continue") break;
        }
    }
    if (showProgress) clearProgressLine();
    if (verbose) printDiagnostics(ui.root, "after done");
    return ui.root.lastAssistantContentForTesting();
}

/// Width the in-place console progress line is padded to, so a shorter update
/// overwrites a longer previous one instead of leaving its tail behind.
private enum int consoleProgressWidth = 72;

/// Draw the live reply progress on stderr as a carriage-return update: the
/// status phase plus the running output-token count, throttled so it is legible
/// rather than a per-frame flicker.
private void showReplyProgress(OpenCodeRoot root, ref MonoTime last)
{
    const now = MonoTime.currTime;
    if ((now - last).total!"msecs" < 200) return;
    last = now;
    string phase;
    if (auto status = cast(Label) findById(root, "oc-status"))
        phase = to!string(status.text());
    string line = phase.length ? phase : "working";
    const tokens = root.streamLiveTokensForTesting();
    if (tokens > 0) line ~= "  " ~ to!string(tokens) ~ " tokens";
    while (line.length < consoleProgressWidth) line ~= ' ';
    stderr.write("\r", line);
    stderr.flush();
}

/// Erase the in-place progress line so the final reply prints on a clean line.
private void clearProgressLine()
{
    string blank;
    while (blank.length < consoleProgressWidth) blank ~= ' ';
    stderr.write("\r", blank, "\r");
    stderr.flush();
}

/// Optionally save a screenshot, then tear the offscreen UI down. Returns the
/// final assistant text so one-shot callers can print it.
private string finishOffscreen(ref OffscreenUi ui, string screenshotPath)
{
    ui.driver.paint();
    if (screenshotPath.length > 0) ui.window.saveScreenshot(screenshotPath);
    const reply = ui.root.lastAssistantContentForTesting();
    ui.root.shutdownClient();
    ui.window.close();
    return reply;
}

/// Drive the real widgets without ever showing a window. Shared by the
/// `--screenshot*` and `--headless` entry points so an unattended run
/// exercises the same code as the GUI.
private string driveOffscreen(string message, string screenshotPath,
    bool verbose, RendererPreference renderer, bool consoleProject = false)
{
    auto ui = openOffscreen("Aurora OpenCode", renderer);
    // A command-line run gets its own conversation under the console project so
    // it never appends to the GUI's history.
    if (consoleProject) beginConsoleConversation(ui);
    if (message.length > 0) submitPrompt(ui, message, verbose);
    return finishOffscreen(ui, screenshotPath);
}

private int runScreenshot(string path, bool withChat, string message)
{
    driveOffscreen(withChat ? message : "", path, true,
        RendererPreference.automatic);
    return 0;
}

/// Render the app's own "System prompt" viewer for the active project and save
/// it. The dialog is the same one the Settings button opens, so the image shows
/// exactly what the next request would send, including project instructions.
private int runScreenshotPrompt(string path)
{
    import aurora.widgets.scrollbar : Scrollbar;
    import aurora.widgets.texteditor : TextArea;
    import std.string : indexOf;
    auto ui = openOffscreen("Aurora OpenCode", RendererPreference.automatic);
    const text = ui.root.systemPromptViewerTextForTesting();
    stderr.writeln("system prompt: ", text.length, " bytes");
    // The viewer follows the caret, which sits at the end of the prompt, so a
    // plain capture shows the dynamic tail. Paint once (that is what publishes
    // the scroll range), then park the scrollbar on the project rules so the
    // saved image shows the section a user is looking for.
    ui.driver.paint();
    if (auto viewer = cast(TextArea) findById(ui.root, "oc-system-prompt"))
    {
        const header = text.indexOf("# Project instructions");
        if (header >= 0)
        {
            size_t line;
            foreach (char ch; text[0 .. header])
                if (ch == '\n') ++line;
            foreach (child; viewer.children())
                if (auto bar = cast(Scrollbar) child)
                    bar.setValue(cast(int) line, true);
            ui.driver.paint();
        }
    }
    finishOffscreen(ui, path);
    return 0;
}

/// The exe links as a console-subsystem binary, so a shell launch already owns
/// the invoking cmd window and CLI output (`--headless`, usage, errors) lands
/// there. Before the first write, join the console the exe was launched from
/// when it has none too (a detached launch). When standard output is already a
/// pipe or a redirected file, leave the streams alone so callers can capture it.
private void attachCliConsole()
{
    version (Windows)
    {
        import core.stdc.stdio : freopen, stderr, stdin, stdout;
        import core.sys.windows.wincon : AllocConsole, AttachConsole,
            ATTACH_PARENT_PROCESS, GetConsoleWindow, SetConsoleOutputCP;
        import core.sys.windows.windows : FILE_TYPE_DISK, FILE_TYPE_PIPE,
            GetFileType, GetStdHandle, INVALID_HANDLE_VALUE, STD_OUTPUT_HANDLE;
        // Already attached to a console: its standard streams work as they are.
        if (GetConsoleWindow() !is null) return;
        // stdout is captured through a pipe or a file: do not replace it.
        const output = GetStdHandle(STD_OUTPUT_HANDLE);
        if (output !is null && output != INVALID_HANDLE_VALUE)
        {
            const kind = GetFileType(cast(void*) output);
            if (kind == FILE_TYPE_PIPE || kind == FILE_TYPE_DISK) return;
        }
        if (!AttachConsole(ATTACH_PARENT_PROCESS) && !AllocConsole()) return;
        freopen("CONOUT$", "w", stdout);
        freopen("CONOUT$", "w", stderr);
        freopen("CONIN$", "r", stdin);
        // Replies and prompts are UTF-8; match the console so they do not mojibake.
        SetConsoleOutputCP(65001);
    }
}

/// Kernel32, declared here so the module does not depend on the druntime
/// `wincon` version exporting it.
extern (Windows) uint GetConsoleProcessList(uint* lpdwProcessList,
    uint dwProcessCount);

/// Whether the process was started from a shell (cmd/PowerShell) rather than by
/// Explorer. The exe is a console-subsystem binary: a shell launch shares cmd's
/// console, which then waits for us, while an Explorer double-click gets a
/// console the OS creates for this process alone. The two are told apart by how
/// many processes the console serves.
private __gshared bool startedFromShell;

/// True when the console this process runs on is shared with another process,
/// i.e. it was inherited from the shell that launched us. A console the OS
/// created for a lone double-clicked process lists this process by itself, and
/// a process with no console at all lists none. The process count is the only
/// reliable signal: `GetConsoleWindow` is null for a windowless/pseudoconsole
/// host (Windows Terminal), even though the console is real and shared.
private bool launchedFromShell()
{
    version (Windows)
    {
        uint[4] pids;
        return GetConsoleProcessList(pids.ptr, 4) > 1;
    }
    else return false;
}

/// Give the interactive console session a console to read from and write to. A
/// shell launch already owns cmd's console and the shell waits for us, so the
/// session runs in that window; only a detached launch with no console falls
/// back to a fresh one. Piped or redirected stdin is a script feed, so it is
/// left untouched.
private void ensureInteractiveConsole()
{
    version (Windows)
    {
        import core.stdc.stdio : freopen, stderr, stdin, stdout;
        import core.sys.windows.wincon : AllocConsole, GetConsoleWindow,
            SetConsoleOutputCP;
        import core.sys.windows.windows : FILE_TYPE_DISK, FILE_TYPE_PIPE,
            GetFileType, GetStdHandle, INVALID_HANDLE_VALUE, STD_INPUT_HANDLE;
        const input = GetStdHandle(STD_INPUT_HANDLE);
        if (input !is null && input != INVALID_HANDLE_VALUE)
        {
            const kind = GetFileType(cast(void*) input);
            if (kind == FILE_TYPE_PIPE || kind == FILE_TYPE_DISK) return;
        }
        if (GetConsoleWindow() is null && !AllocConsole()) return;
        freopen("CONOUT$", "w", stdout);
        freopen("CONOUT$", "w", stderr);
        freopen("CONIN$", "r", stdin);
        SetConsoleOutputCP(65001);
    }
}

/// Describe the command-line modes. Printed for `--help` (and for an option
/// that is not one of them), instead of silently opening the window.
private int printUsage()
{
    writeln("Aurora OpenCode Pro");
    writeln("Usage:");
    writeln("  aurora-opencode-pro                      open the desktop window");
    writeln(`  aurora-opencode-pro "prompt"             send a prompt; keeps chatting`);
    writeln("                                           in a console, one-shot on a pipe");
    writeln("  aurora-opencode-pro -i | --interactive   chat in the console");
    writeln("  aurora-opencode-pro --headless [prompt]  one prompt; with no prompt");
    writeln("                                           reads stdin (interactive in a");
    writeln("                                           console, one batch on a pipe)");
    writeln("  aurora-opencode-pro --headless-loop      one prompt per stdin line");
    writeln("  aurora-opencode-pro --headless-loop-json settled replies as JSON lines");
    writeln("  aurora-opencode-pro --session-server     JSONL API for many sessions");
    writeln("                                           at once; see --session-server --help");
    writeln("  aurora-opencode-pro --screenshot <path>");
    writeln(`  aurora-opencode-pro --screenshot-chat <path> "prompt"`);
    writeln("  aurora-opencode-pro --screenshot-prompt <path>");
    writeln("                                           save the system message the");
    writeln("                                           next request would send");
    writeln("  aurora-opencode-pro --software-renderer  draw with the CPU; kept for");
    writeln("                                           later starts (GPU recovery)");
    writeln("  aurora-opencode-pro --renderer=<mode>    auto, software or vulkan for");
    writeln("                                           this launch only");
    return 0;
}

/// Read the whole of standard input as one prompt.
private string readAllStdin()
{
    string text;
    foreach (line; stdin.byLine())
    {
        text ~= line;
        text ~= '\n';
    }
    return text;
}

/// One-shot automation: run one prompt with no visible window and print the
/// assistant's final reply to stdout. `-` reads the prompt from stdin, so the
/// exe can be driven by a pipe. Exit code 0 means a reply was produced.
private int runHeadless(string message)
{
    if (message == "-") message = readAllStdin();
    const reply = driveOffscreen(message, "", false,
        RendererPreference.software, true);
    writeln(reply);
    stdout.flush();
    if (reply.length == 0)
    {
        stderr.writeln("aurora-opencode-pro: no reply was produced " ~
            "(check the API key/settings; see logs/errors.log)");
        return 1;
    }
    return 0;
}

/// Model used by non-GUI (cmd/console) sessions by default, and whether thinking
/// is on. Measured 2026-10-16 against this endpoint: the fast route answered in
/// ~0.87 s to first token versus ~1.60 s for `deepseek/deepseek-v4.1-flash`
/// (12 interleaved pairs, two-sided sign test p=0.0005), and reasoning off is
/// what an interactive shell wants. Only console runs use this; the GUI keeps
/// the model and thinking state saved in Settings.
private enum string consoleDefaultModel = "deepseek/deepseek-v4.1-flash-fast";
private enum bool consoleDefaultThinking = false;

/// Point a command-line session at a fresh conversation in its own project.
/// The saved history must finish restoring first, or the deferred load would
/// replace the new conversation with the last GUI one.
private void beginConsoleConversation(ref OffscreenUi ui)
{
    import std.file : getcwd;
    const deadline = MonoTime.currTime + seconds(60);
    while (ui.root.startupPendingForTesting() && MonoTime.currTime < deadline)
    {
        ui.root.tickTree(0.05);
        Thread.sleep(20.msecs);
        ui.driver.paint();
    }
    // Console sessions run the low-latency route without changing the user's
    // saved Settings, so the GUI is unaffected by a shell launch.
    ui.root.setConsoleDefaultModel(consoleDefaultModel, consoleDefaultThinking);
    ui.root.startConversationInProject(commandLineConversationsProjectName,
        getcwd());
}

/// Interactive automation: keep one offscreen UI alive and run one prompt per
/// line of stdin, printing each reply as it completes. Reusing the session
/// avoids paying the conversation-restore startup cost for every prompt;
/// `exit` or `quit` ends the loop. A prompt given on the command line
/// (`firstPrompt`) is answered first, then the session stays open.
private int runHeadlessLoop(string firstPrompt = "", bool jsonLines = false)
{
    auto ui = openOffscreen("Aurora OpenCode", RendererPreference.software);
    scope (exit)
    {
        ui.root.shutdownClient();
        ui.window.close();
    }
    // Each console run is its own conversation, filed under the command-line
    // project so it never mixes with the GUI's history.
    beginConsoleConversation(ui);
    // Replies reach the console; the turn's live progress is drawn in place on
    // stderr while it streams, so a slow reply shows it is still working.
    if (firstPrompt.length > 0)
        emitConsoleReply(ui, firstPrompt, jsonLines);
    foreach (line; stdin.byLine())
    {
        const prompt = strip(line).idup;
        if (prompt == "exit" || prompt == "quit") break;
        if (prompt.length == 0) continue;
        emitConsoleReply(ui, prompt, jsonLines);
    }
    return 0;
}

/// Run one console prompt with live progress and print the reply, or a short
/// diagnostic when the turn produced none (so a failed turn is not mistaken for
/// a hang).
private void emitConsoleReply(ref OffscreenUi ui, string prompt, bool jsonLines = false)
{
    const reply = submitPrompt(ui, prompt, false, true);
    if (jsonLines)
    {
        import std.json : JSONValue;
        JSONValue result;
        result["reply"] = reply;
        result["taskStatus"] = ui.root.taskStatusForTesting();
        result["turnStatus"] = ui.root.turnStatusForTesting();
        result["verificationStatus"] = ui.root.verificationStatusForTesting();
        result["error"] = ui.root.lastAssistantErrorForTesting();
        writeln(result.toString());
    }
    else writeln(reply);
    stdout.flush();
    if (reply.length == 0)
    {
        stderr.writeln("aurora-opencode-pro: no reply was produced " ~
            "(check the API key/settings; see logs/errors.log)");
        stderr.flush();
    }
}

private void printDiagnostics(OpenCodeRoot root, string stage)
{
    import std.stdio : writeln;
    auto statusLabel = cast(Label) findById(root, "oc-status");
    auto messagesVBox = cast(VBox) findById(root, "oc-messages");
    writeln("[", stage, "] status: ",
        statusLabel is null ? "?" : statusLabel.text());
    writeln("[", stage, "] bubbles: ",
        messagesVBox is null ? "?" : to!string(messagesVBox.children().length));
    if (messagesVBox !is null)
    {
        foreach (child; messagesVBox.children())
            writeln("[", stage, "] bubble bounds: ", child.bounds());
    }
    writeln("[", stage, "] last assistant content: ",
        root.lastAssistantContentForTesting());
}

private Widget findById(Widget widget, string requestedId)
{
    if (widget is null) return null;
    if (widget.id() == requestedId) return widget;
    foreach (child; widget.children())
    {
        auto found = findById(child, requestedId);
        if (found !is null) return found;
    }
    return null;
}

private enum string rendererPreferenceFile = "renderer.txt";

/// The renderer saved by a recovery launch. Anything else means "let Aurora
/// choose", so a broken or replaced GPU driver gets attempted again.
private RendererPreference savedRendererPreference()
{
    import auroraopencode.core : opencodeStateDirectory;
    import std.file : exists, readText;
    import std.path : buildPath;
    try
    {
        const path = buildPath(opencodeStateDirectory(), rendererPreferenceFile);
        if (!exists(path)) return RendererPreference.automatic;
        const saved = strip(readText(path));
        if (saved == "software") return RendererPreference.software;
        if (saved == "vulkan") return RendererPreference.vulkan;
    }
    catch (Exception) {}
    return RendererPreference.automatic;
}

/// `value` is "software", "vulkan", or "" to clear the saved choice.
private void saveRendererPreference(string value)
{
    import auroraopencode.core : opencodeStateDirectory;
    import std.file : exists, mkdirRecurse, remove, write;
    import std.path : buildPath;
    try
    {
        const directory = opencodeStateDirectory();
        const path = buildPath(directory, rendererPreferenceFile);
        if (value.length == 0)
        {
            if (exists(path)) remove(path);
            return;
        }
        if (!exists(directory)) mkdirRecurse(directory);
        write(path, value ~ "\n");
    }
    catch (Exception error)
        logInfo("renderer: could not save the preference: " ~ error.msg);
}

int main(string[] args)
{
    // Tool hosts dispatch before GUI, settings, restore, or crash supervision.
    import auroraopencode.tools : runFilesystemHelperMode, runNativeUtilityMode;
    const nativeCode = runNativeUtilityMode(args);
    if (nativeCode >= 0) return nativeCode;
    const filesystemCode = runFilesystemHelperMode(args);
    if (filesystemCode >= 0) return filesystemCode;
    // The rebuild agent is a detached copy of this binary (see shared/rebuild.d)
    // and is selected before anything else runs, so it never builds a window.
    import rebuild : rebuildHelperFlag, runRebuildHelperMode;
    if (args.length >= 2 && args[1] == rebuildHelperFlag)
        return runRebuildHelperMode(args);
    // A local-only rebuild flag belongs to its build process. Preserve the
    // configured publisher behavior for subsequent in-app rebuilds.
    import std.process : environment;
    if (environment.get("FORGE_PUBLISH_SKIP", "") == "1")
        environment.remove("FORGE_PUBLISH_SKIP");
    const updateCode = runUpdateHelperMode(args);
    if (updateCode >= 0) return updateCode;
    // Install before anything else so a crash during window/UI construction is
    // still recorded in <stateDir>/logs/errors.log.
    installCrashHandler();
    // `--resolve-crash` is how the crash handler asks a fresh copy of this
    // build to name a faulting address while its symbols still match.
    if (runResolveCrashMode(args)) return 0;
    const exitCode = runGuarded(() => runApp(args));
    stopEmergencyWatchdog();
    // A normal return (including closing the window) is a clean exit. Crashes
    // exit inside reportUncaught and leave session-state.json unclean so the
    // next launch reports what was running when the process died.
    if (exitCode == 0) markRunCleanExit("process exit");
    return exitCode;
}

/// The real entry point; wrapped by `main` so any uncaught Throwable is logged.
private int runApp(string[] args)
{
    promoteUiThread();
    beginRunLifecycle();
    import auroraopencode.hostreminder : registerAuroraHostReminderProfile;
    registerAuroraHostReminderProfile();
    // A console-subsystem exe already owns its console; probe once to learn
    // whether it was inherited from a shell (interactive console) or created by
    // Explorer for this process alone (desktop window).
    version (Windows)
        startedFromShell = launchedFromShell();

    // Renderer recovery is consumed before mode dispatch, so a shortcut can
    // open the desktop window with `--software-renderer` when a GPU driver
    // presents an empty window. That choice is remembered for later starts;
    // `--renderer=...` applies to this launch only.
    RendererPreference requestedRenderer = savedRendererPreference();
    bool rendererFlag;
    bool forceGui;
    if (args.length == 2)
    {
        const flag = args[1];
        if (flag == "--software-renderer" || flag == "--safe-mode")
        {
            requestedRenderer = RendererPreference.software;
            saveRendererPreference("software");
            rendererFlag = true;
        }
        else if (flag == "--renderer=software")
        {
            requestedRenderer = RendererPreference.software;
            rendererFlag = true;
        }
        else if (flag == "--renderer=vulkan")
        {
            requestedRenderer = RendererPreference.vulkan;
            rendererFlag = true;
        }
        else if (flag == "--renderer=auto")
        {
            requestedRenderer = RendererPreference.automatic;
            saveRendererPreference("");
            rendererFlag = true;
        }
        if (rendererFlag)
        {
            // A GUI launch mode, not an argument for the mode dispatcher.
            args = args[0 .. 1];
            forceGui = true;
        }
    }

    const bool hasArg = args.length >= 2;
    const string arg1 = hasArg ? args[1] : "";

    if (arg1 == "--help" || arg1 == "-h")
    {
        attachCliConsole();
        return printUsage();
    }
    if (arg1 == "--session-server")
        return runSessionServer(args[2 .. $]);
    // One interactive session, one prompt per line, until `exit`/`quit`.
    if (arg1 == "--interactive" || arg1 == "-i" || arg1 == "--headless-loop" || arg1 == "--headless-loop-json")
    {
        ensureInteractiveConsole();
        return runHeadlessLoop("", arg1 == "--headless-loop-json");
    }
    if (arg1 == "--screenshot" && args.length >= 3)
    {
        attachCliConsole();
        return runScreenshot(args[2], false, "");
    }
    if (arg1 == "--screenshot-chat" && args.length >= 4)
    {
        attachCliConsole();
        return runScreenshot(args[2], true, args[3]);
    }
    // The exact system message the next request would send, as the real viewer
    // dialog, saved to an image. Lets a rule change be inspected without asking
    // the model what it thinks its instructions are.
    if (arg1 == "--screenshot-prompt" && args.length >= 3)
    {
        attachCliConsole();
        return runScreenshotPrompt(args[2]);
    }
    if (arg1 == "--headless")
    {
        // With a prompt it is a one-shot; without one, a shell gets the
        // interactive session and a pipe is read as one batch prompt.
        if (args.length >= 3)
        {
            attachCliConsole();
            return runHeadless(join(args[2 .. $], " "));
        }
        if (startedFromShell)
        {
            ensureInteractiveConsole();
            return runHeadlessLoop();
        }
        attachCliConsole();
        return runHeadless("-");
    }
    // A bare prompt: in a shell it answers and keeps the session open, so
    // launching the exe behaves like a chat; on a pipe it is a one-shot.
    if (hasArg && arg1.length > 0 && arg1[0] != '-')
    {
        const prompt = join(args[1 .. $], " ");
        if (startedFromShell)
        {
            ensureInteractiveConsole();
            return runHeadlessLoop(prompt);
        }
        attachCliConsole();
        return runHeadless(prompt);
    }
    if (hasArg)
    {
        // An option that is not a known mode: say so rather than opening the
        // window, which looked like the command did nothing.
        attachCliConsole();
        stderr.writeln("aurora-opencode-pro: unknown option: ", arg1);
        printUsage();
        return 2;
    }
    // No arguments: launched from a shell, start the interactive console;
    // launched from Explorer (no console), open the desktop window.
    if (startedFromShell && !forceGui)
    {
        ensureInteractiveConsole();
        return runHeadlessLoop();
    }
    // Console-subsystem launch from Explorer: the OS opened a console window
    // that would sit behind the desktop window. Release it so only the window
    // remains; a shell launch never reaches this path. Harmless with no console.
    version (Windows)
    {
        import core.sys.windows.wincon : FreeConsole;
        FreeConsole();
    }

    auto startupPreload = startStartupRestorePreload();
    WindowOptions options;
    options.title = "Aurora OpenCode";
    options.width = 1200;
    options.height = 800;
    options.renderer = requestedRenderer;
    options.parallelRendererStartup = true;
    options.decorated = false;
    options.darkTitleBar = true;
    options.disableWindowTransitions = true;
    options.iconPath = applicationIconPath();
    // The custom titlebar owns window moves; keep the native pointer during
    // those drags (Aurora's synchronized drawn cursor is for compositor drags).
    options.synchronizedDragPointer = false;
    // Keep the original UI timing boundary. In automatic mode the window
    // can now present while both history and the graphics driver load.
    const startupBegan = MonoTime.currTime;
    auto window = new GuiWindow(options, opencodeTheme());
    const windowMs = (MonoTime.currTime - startupBegan).total!"msecs";
    // Record what the driver actually produced. A machine whose window is
    // black has this line (and the framebuffer size below) in errors.log,
    // which separates "Vulkan initialized" from "Vulkan presented a frame".
    logInfo("renderer: " ~ window.rendererName() ~
        (window.hardwareAccelerated() ? " (hardware)" : " (software)") ~
        "; preference " ~ (requestedRenderer == RendererPreference.software ? "software" :
            requestedRenderer == RendererPreference.vulkan ? "vulkan" : "automatic") ~
        "; window ready in " ~ to!string(windowMs) ~ " ms");
    if (window.rendererFallbackReason().length > 0)
        logInfo("renderer fallback: " ~ window.rendererFallbackReason());
    if (window.rendererPending())
    {
        window.onRendererReady = {
            logInfo("renderer: " ~ window.rendererName() ~
                (window.hardwareAccelerated() ? " (hardware)" : " (software)") ~
                "; ready in " ~ to!string((MonoTime.currTime - startupBegan).total!"msecs") ~ " ms");
            if (window.rendererFallbackReason().length)
                logInfo("renderer fallback: " ~ window.rendererFallbackReason());
        };
    }
    // Show the themed surface while the root is built. The first ready
    // tick adopts the preloaded conversation after the UI is interactive.
    if (auto native = window.nativeWindow())
    {
        native.prepareFirstFrame(opencodeTheme().windowBackground);
        native.show();
        const framebuffer = native.framebufferSize();
        logInfo("window: " ~ framebuffer.width.to!string ~ "x" ~
            framebuffer.height.to!string ~ " framebuffer, dpi " ~
            native.displayScale().dpiX.to!string);
    }
    auto root = new OpenCodeRoot(window, startupPreload);
    window.setRoot(root);
    logInfo("startup: ui built in " ~ to!string((MonoTime.currTime -
        startupBegan).total!"msecs") ~ " ms");
    logLaunch("Aurora OpenCode Pro");
    // Shut down on every exit path, not just a clean window close. An
    // uncaught `Error` unwinds straight past the code after `run()` and lands
    // in `runGuarded`, so the state was never written whenever the app died
    // mid-conversation - the reason the last message was missing after a
    // restart. `scope (exit)` runs on the error path too.
    scope (exit) root.shutdownClient();
    return window.run();
}
