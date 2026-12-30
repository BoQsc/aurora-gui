module auroraopencode.tools;

import auroraopencode.planmode : planBlocksTool, planModeRefusal;
import auroraopencode.toolstate : ToolState;
import auroraopencode.inputcontract : requestInputSchema;
import auroraopencode.verificationrecipe : verificationToolDefinition;
import auroraopencode.taskstate : taskToolDefinition;
import auroraopencode.core : imageAttachmentToJson, imageAttachmentFromJson;
import auroraopencode.imagecontext : retireImagesArgumentsError;
import auroraopencode.imagenormalization : ImageCrop;
import auroraopencode.verification : VerificationEvidence, verificationCheck,
    WorkspaceCommandEffect, workspaceCommandEffect;
import auroraopencode.filetransfer : transferFiles;
import auroraopencode.download : downloadFile, checksumFile, validSha256;
import auroraopencode.searchprogress : SearchProgress, SearchReporter,
    encodeSearchProgress, decodeSearchProgress, searchProgressText;
import auroraopencode.searchscope : discoverProjectScopes, generatedSearchDirectory, narrowsSearchInclude;
import auroraopencode.readprogress : ReadProgress, encodeReadProgress, decodeReadProgress, readProgressText;

import auroraopencode.core : ChatImageAttachment, OpenCodeToolCall,
    OpenCodeToolDef, ensureStateDirectory, opencodeStateDirectory;
import auroraopencode.atomicfile : writeFileAtomically;
import auroraopencode.attachments : attachmentImageForData,
    attachmentImageKindForBytes, attachmentImageMaxBytes, attachmentImageInputMaxBytes, attachmentImageForInlineData;
// experimental: websearch - delete with source/auroraopencode/websearch.d
import auroraopencode.websearch : experimentalWebSearchExecute,
    experimentalWebSearchTools;
// optional YouTube transcript tool (Settings toggle in appui.d/core.d)
import auroraopencode.youtubetranscript : youtubeTranscriptExecute,
    youtubeTranscriptTools;
// optional YouTube video download tool (Settings toggle in appui.d/core.d)
import auroraopencode.youtubedownload : youtubeDownloadExecute,
    youtubeDownloadTools;
// experimental: computer use - delete with source/auroraopencode/computeruse.d
import auroraopencode.computeruse : experimentalComputerUseExecute,
    experimentalComputerUseTools, screenCaptureTools, screenCaptureExecute, ComputerUseContext;
// experimental: orchestrator - delete with source/auroraopencode/orchestrator.d
import auroraopencode.orchestrator : experimentalOrchestratorExecute,
    experimentalOrchestratorTools;
// Aurora's own source package detection, so the `run` tool never recompiles the
// running app's executable instead of using the in-app `rebuild` flow.
import rebuild : isAuroraProject, isRebuildWorkspace, findBuildDirectory;
import std.file : dirEntries, exists, isFile, isDir, isSymlink, SpanMode, read,
    readText, write, mkdirRecurse, fileCopy = copy, remove, rename,
    rmdir, rmdirRecurse, tempDir, getSize,
    timeLastModified;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : baseName, buildNormalizedPath, buildPath, dirName, expandTilde,
    extension, isAbsolute;
import std.process : Pid, Pipe, pipe, waitTimeout, kill, wait, spawnProcess,
    Config;
version (Windows)
{
    import core.sys.windows.windows : HANDLE, DWORD, BOOL, UINT, ULONG_PTR,
        LONG, WCHAR;
    import core.sys.windows.shellapi : ShellExecuteW;
}
import std.regex : Regex, matchFirst, regex;
import std.stdio : File, stdin, stdout, stderr;
import std.string : indexOf, lastIndexOf, replace, strip, toLower;
import std.utf : toUTF8, toUTF16z, validate;
import std.conv : to;
import std.exception : collectException;
import core.time : seconds, Duration, MonoTime, msecs, hours;
import std.datetime.stopwatch : StopWatch, AutoStart;
import std.datetime : Clock;
import std.algorithm : canFind, sort, map, filter, startsWith;
import std.array : appender, array;
import std.range : take;
import std.typecons : Tuple;
import core.sync.mutex : Mutex;
import core.sync.condition : Condition;
import auroraopencode.nativetooldefs : archiveToolDefinition, dataToolDefinition, environmentToolDefinition, nativeOperationReadOnly;
import core.thread : Thread;
import auroraopencode.uipriority : demoteBackgroundThread;
import auroraopencode.workerbudget : WorkerBudget;
import auroraopencode.developerpolicy : DeveloperToolPolicy, sourceEditBlocked, sourceRebuildBlocked, syncCapturedSource;
import auroraopencode.checkout : checkoutIdentity, CheckoutLease;
import auroraopencode.shellcommands : logShellCommand;

public __gshared string delegate() developerSourceDirectoryHandler;
public __gshared string delegate(string, string[], bool) developerSourceEditCheckHandler;
private string _toolDeveloperSource;
private bool _toolDeveloperSourcePinned;
public struct DeveloperToolSourceContext { string path; bool pinned; }
public DeveloperToolSourceContext installDeveloperToolSource(string path)
{
    auto previous = DeveloperToolSourceContext(_toolDeveloperSource, _toolDeveloperSourcePinned);
    _toolDeveloperSource = path;
    _toolDeveloperSourcePinned = true;
    return previous;
}
public void restoreDeveloperToolSource(DeveloperToolSourceContext previous)
{
    _toolDeveloperSource = previous.path;
    _toolDeveloperSourcePinned = previous.pinned;
}
public string developerToolSourceDirectory()
{
    if (_toolDeveloperSourcePinned) return _toolDeveloperSource;
    return developerSourceDirectoryHandler is null ? "" : developerSourceDirectoryHandler();
}

private __gshared WorkerBudget _filesystemHosts;
shared static this() { _filesystemHosts = new WorkerBudget(4); }
public enum filesystemHelperFlag = "--aurora-filesystem-tool";
/// Set in the environment of a process spawned as a filesystem tool host. An
/// image that implements `filesystemHelperFlag` handles it in main and never
/// reads this marker; an image that does not re-runs its own program, so the
/// marker is what stops that repeat from spawning another copy.
public enum filesystemHostMarker = "AURORA_FILESYSTEM_HOST_SPAWN";

/// The same native tools are available to local Aurora maintenance scripts,
/// before loading settings, credentials, history or any desktop UI.
public int runNativeUtilityMode(string[] args)
{
    if (args.length < 2 || args[1] != "--aurora-native-tool") return -1;
    try
    {
        import std.file : getcwd;
        if ((args.length != 4 && args.length != 5) ||
            (args[2] != "archive" && args[2] != "data" && args[2] != "environment"))
            throw new Exception("Usage: --aurora-native-tool <archive|data|environment> <request.json> [workspace]");
        if (getSize(args[3]) > 1024 * 1024) throw new Exception("Native request exceeds 1 MiB.");
        const workspace = args.length == 5 ? args[4] : getcwd();
        const result = executeTool(OpenCodeToolCall("native-cli", args[2], readText(args[3])), workspace);
        JSONValue response;
        response["failed"] = result.failed;
        try response["result"] = parseJSON(result.output);
        catch (Exception) response["error"] = result.output;
        stdout.writeln(response.toString()); stdout.flush();
        return result.failed ? 1 : 0;
    }
    catch (Exception error)
    {
        JSONValue response;
        response["failed"] = true; response["error"] = error.msg;
        stdout.writeln(response.toString()); stdout.flush();
        return 1;
    }
}

private bool filesystemTool(string name)
{
    return name == "read" || name == "glob" || name == "grep" ||
        name == "view_image" || name == "dshell";
}

/// Tools that never change a checkout: file inspection and pure network I/O.
///
/// These must not take the exclusive cross-process checkout lock. A Windows
/// named mutex has no shared mode, so letting an observer take it made two
/// inspections (in different conversations, or in a desktop and a command-line
/// session) wait for each other and then fail with "Source checkout is still in
/// use" after the 45 s wait, even though neither one writes anything. The
/// in-process workspace lease and the workspace mutation lock still keep this
/// process's writers from overlapping an observer, and an observation that races
/// another process's rewrite is re-runnable.
private bool checkoutObserver(string name, string arguments = "")
{
    return nativeOperationReadOnly(name, arguments) || filesystemTool(name) || name == "calculate" || name == "checksum" ||
        name == "webfetch" || name == "websearch" || name == "youtube_transcript";
}

/// This mode runs before GUI construction or settings restore. The host has
/// no mutation tools, provider credentials, or conversation state.
public int runFilesystemHelperMode(string[] args)
{
    if (args.length < 2 || args[1] != filesystemHelperFlag) return -1;
    if (args.length != 3) return 2;
    ToolExecution result;
    try
    {
        auto request = parseJSON(readText(args[2]));
        import auroraopencode.core : setOpencodeStateDirectoryForTesting;
        setOpencodeStateDirectoryForTesting(request["stateDirectory"].str);
        OpenCodeToolCall call;
        call.name = request["name"].str;
        call.arguments = request["arguments"].str;
        if (!filesystemTool(call.name)) return 2;
        ToolOutputObserver progress;
        if (auto path = "progressPath" in request.object)
        {
            const progressPath = path.str;
            progress = (string text) {
                try
                {
                    write(progressPath ~ ".tmp", text);
                    rename(progressPath ~ ".tmp", progressPath);
                }
                catch (Exception) {} // progress must never fail the tool
            };
        }
        result = dispatchTool(call, request["workspace"].str, null, progress);
    }
    catch (Throwable error)
    {
        result.failed = true;
        result.output = "Error: filesystem tool failed: " ~ error.msg;
    }
    JSONValue response;
    response["output"] = result.output;
    response["failed"] = result.failed;
    response["images"] = JSONValue.emptyArray;
    foreach (image; result.images)
    {
        response["images"].array ~= imageAttachmentToJson(image);
    }
    stdout.write(response.toString());
    stdout.flush();
    return 0;
}

/// Host deadline for one filesystem call. A `dshell sleep`/`wait` consumes its
/// own duration, so its deadline adds a full startup/shutdown margin instead of
/// the old flat 3 s allowance: a 100 s pause became a 103 s deadline whose host
/// could not always start, sleep and report inside the remaining margin, so a
/// pause that had actually elapsed was reported as a timeout.
public long filesystemToolTimeout(string name, string arguments, string workspace = "")
{
    long timeoutMs = name == "glob" || name == "grep" ? 10_000 : 30_000;
    try
    {
        const args = parseJSON(arguments);
        if (args.type == JSONType.object)
        {
            if (auto timeout = "timeout" in args.object)
                if (timeout.type == JSONType.integer)
                    timeoutMs = timeout.integer < 100 ? 100 :
                        timeout.integer > 600_000 ? 600_000 : timeout.integer;
            if (name == "grep" && jsonString(args, "scope") != "contents" &&
                !narrowsSearchInclude(jsonString(args, "include")))
            {
                const requestedPath = jsonString(args, "path");
                const root = requestedPath.length ? resolveToolPath(requestedPath, workspace) : workspace;
                if (workspace.length && comparableSearchPath(root) == comparableSearchPath(workspace) &&
                    timeoutMs > 10_000)
                    timeoutMs = 10_000;
            }
            if (name == "dshell")
                if (auto secondsArg = "seconds" in args.object)
                    if (secondsArg.type == JSONType.integer || secondsArg.type == JSONType.float_ ||
                        secondsArg.type == JSONType.string)
                    {
                        const pause = secondsArg.type == JSONType.integer ?
                            cast(double) secondsArg.integer : secondsArg.type == JSONType.float_ ?
                            secondsArg.floating : to!double(secondsArg.str);
                        if (pause > 0)
                        {
                            const capped = pause > 300 ? 300 : pause;
                            timeoutMs = cast(long) (capped * 1000.0) + 30_000;
                        }
                    }
        }
    }
    catch (Exception) {}
    if (name == "grep") timeoutMs += 5000;
    if (name == "read" && timeoutMs > 30_000) timeoutMs = 30_000;
    return timeoutMs;
}

/// One host process attempt. `hostFault` means the host never delivered a
/// result (spawn failure, crash or missing response), so replaying the same
/// filesystem call cannot repeat a completed effect.
private struct FilesystemHostOutcome
{
    ToolExecution result;
    bool hostFault;
}

private ToolExecution runFilesystemTool(const ref OpenCodeToolCall call,
    string workspace, ToolCancellation cancellation, ToolOutputObserver observer)
{
    import std.file : thisExePath;
    import std.process : environment;
    if (!_filesystemHosts.acquire())
        return ToolExecution(call.name, "Error: filesystem tool hosts are at capacity; retry after running calls settle.", true);
    scope (exit) _filesystemHosts.release();
    // A filesystem tool host is spawned as this image, or as the fixture named
    // by AURORA_FILESYSTEM_HOST. Production handles the helper flag in main
    // before any tool runs. An image that does not handle it re-runs its own
    // program instead, and every generation would spawn the next one without
    // limit. The spawn marker stops that at the first repeat: one clear error
    // on the image that cannot host, instead of an unbounded process chain.
    const configuredHost = environment.get("AURORA_FILESYSTEM_HOST");
    if (!configuredHost.length && environment.get(filesystemHostMarker) == "1")
        return ToolExecution(call.name,
            "Error: this program cannot host filesystem tools. Set AURORA_FILESYSTEM_HOST " ~
            "to an executable that implements " ~ filesystemHelperFlag ~
            " instead of re-spawning this image.", true);
    const timeoutMs = filesystemToolTimeout(call.name, call.arguments, workspace);
    if (cancellation !is null && cancellation.cancelled())
        return ToolExecution(call.name, "Stopped: filesystem tool cancelled before it started.", true);
    // Prepare the request once. A resumed directory scan must keep the same
    // cursor across a host retry; re-creating it would restart the scan.
    string arguments = call.arguments;
    string scanCursor;
    try
    {
        if (call.name == "dshell")
        {
            auto fields = parseJSON(arguments);
            if (fields.type == JSONType.object)
                if (auto command = "command" in fields.object)
                    if (command.type == JSONType.string &&
                        (command.str == "list" || command.str == "ls" || command.str == "dir"))
                    {
                        if (auto cursor = "cursor" in fields.object)
                            scanCursor = cursor.str;
                        if (scanCursor.length == 0)
                        {
                            scanCursor = startDirectoryScan(fields, workspace);
                            fields["cursor"] = scanCursor;
                        }
                        arguments = fields.toString();
                    }
        }
    }
    catch (Exception error)
        return ToolExecution(call.name, "Error: filesystem tool arguments are invalid: " ~ error.msg, true);
    FilesystemHostOutcome outcome;
    const retryStarted=MonoTime.currTime;
    const retryDeadline=retryStarted+timeoutMs.msecs;
    int attempt;
    while(MonoTime.currTime<retryDeadline)
    {
        const remaining=(retryDeadline-MonoTime.currTime).total!"msecs";
        if(remaining<=0)break;
        outcome = runFilesystemHost(call, workspace, cancellation, observer,
            configuredHost, remaining, arguments, scanCursor, attempt++);
        if (!outcome.hostFault) return outcome.result;
        import auroraopencode.lifecyclediagnostics : logAgentLifecycle;
        JSONValue diagnostic;
        diagnostic["toolCallId"]=call.id;diagnostic["tool"]=call.name;
        diagnostic["attempt"]=attempt;diagnostic["failed"]=true;
        diagnostic["elapsedMs"]=(MonoTime.currTime-retryStarted).total!"msecs";
        diagnostic["errorCategory"]="filesystem_host_failure";
        collectException(logAgentLifecycle("",0,"filesystem-host-retry",diagnostic));
        if (cancellation !is null && cancellation.cancelled()) break;
        const delay= (retryDeadline-MonoTime.currTime).total!"msecs";
        if(delay<=0)break;
        Thread.sleep((delay<120?delay:120).msecs);
    }
    return outcome.result;
}

private FilesystemHostOutcome runFilesystemHost(const ref OpenCodeToolCall call,
    string workspace, ToolCancellation cancellation, ToolOutputObserver observer,
    string configuredHost, long timeoutMs, string arguments, string scanCursor, int attempt)
{
    import std.file : thisExePath;
    import std.process : environment;
    FilesystemHostOutcome outcome;
    const started = MonoTime.currTime;
    // Short filenames avoid a potentially blocking write to a child stdin pipe.
    // Control files are application state, not the program's TEMP/workspace
    // inventory. Keeping them in task TEMP sent agents chasing our own IPC.
    string spool;
    try { spool=buildPath(opencodeStateDirectory(),"filesystem-host"); mkdirRecurse(spool); }
    catch (Exception)
    { spool=buildPath(tempDir(),"aurora-filesystem-host"); mkdirRecurse(spool); }
    const requestPath = buildPath(spool,
        "aurora-filesystem-" ~ to!string(started.ticks) ~ "-" ~ to!string(attempt) ~ ".json");
    const outputPath = requestPath ~ ".out";
    const progressPath = requestPath ~ ".progress";
    File input, output;
    Pid pid;
    bool running;
    SearchProgress searchProgress;
    ReadProgress readProgress;
    bool searchCall;
    scope (exit)
    {
        if (running) killProcessTree(pid);
        if (input.isOpen) collectException(input.close());
        if (output.isOpen) collectException(output.close());
        collectException(remove(requestPath));
        collectException(remove(outputPath));
        collectException(remove(progressPath));
        collectException(remove(progressPath ~ ".tmp"));
    }
    try
    {
        JSONValue request;
        request["name"] = call.name;
        request["progressPath"] = progressPath;
        request["arguments"] = arguments;
        JSONValue searchArgs;
        try searchArgs = parseJSON(arguments);
        catch (Exception error)
            return FilesystemHostOutcome(ToolExecution(call.name,
                "Error: filesystem tool arguments are invalid: " ~ error.msg, true), false);
        if (call.name == "read")
        {
            readProgress.phase = "Starting read host";
            readProgress.path = resolveToolPath(jsonString(searchArgs, "filePath"), workspace);
            if (auto offset = "offset" in searchArgs.object)
                if (offset.type == JSONType.integer && offset.integer > 0) readProgress.offset = cast(ulong) offset.integer;
            if (auto limit = "limit" in searchArgs.object)
                if (limit.type == JSONType.integer && limit.integer > 0) readProgress.limit = cast(ulong) limit.integer;
            if (observer !is null) observer(encodeReadProgress(readProgress));
        }
        searchCall = call.name == "grep" || call.name == "glob" ||
            (call.name == "dshell" && scanCursor.length > 0);
        if (searchCall)
        {
            searchProgress.phase = "Starting search";
            searchProgress.root = jsonString(searchArgs, "path").length ?
                resolveToolPath(jsonString(searchArgs, "path"), workspace) : workspace;
            searchProgress.path = searchProgress.root;
            // A missing target is an ordinary tool error, not a host failure.
            // std.file.isFile throws on a missing path; letting it escape this
            // preparation step set hostFault and retried the same bad path for
            // the whole timeout (a 15 s storm of 120 ms attempts that starved
            // tool workers and delayed every other tool).
            searchProgress.folder = searchProgress.root;
            try
            {
                if (exists(searchProgress.root) && isFile(searchProgress.root))
                    searchProgress.folder = dirName(searchProgress.root);
            }
            catch (Exception) {}
            searchProgress.query = jsonString(searchArgs, "pattern");
            searchProgress.filter = jsonString(searchArgs, "include");
        }
        request["workspace"] = workspace;
        request["stateDirectory"] = opencodeStateDirectory();
        const encoded = request.toString();
        if (encoded.length > 256 * 1024)
            return FilesystemHostOutcome(ToolExecution(call.name, "Error: filesystem tool arguments exceed 256 KiB.", true), false);
        write(requestPath, encoded);
        input = openNullStdin();
        output = File(outputPath, "wb");
        // Test fixtures have a dedicated host; production uses this same image.
        const executable = configuredHost.length ? configuredHost : thisExePath();
        auto childEnvironment = environment.toAA;
        childEnvironment[filesystemHostMarker] = "1";
        pid = spawnProcess([executable, filesystemHelperFlag, requestPath],
            input, output, output, childEnvironment, Config.suppressConsole);
        running = true;
        const deadline = started + timeoutMs.msecs;
        auto nextProgress = MonoTime.currTime;
        string latestProgress;
        auto lastProgressAt = MonoTime.currTime;
        while (true)
        {
            if ((observer !is null || searchCall) && MonoTime.currTime >= nextProgress)
            {
                try
                {
                    if (exists(progressPath))
                    {
                        auto snapshot = readFileCapped(progressPath, 16384);
                        if (snapshot.length && snapshot != latestProgress)
                        {
                            latestProgress = snapshot; lastProgressAt = MonoTime.currTime;
                            SearchProgress update;
                            if (searchCall && decodeSearchProgress(snapshot, update)) searchProgress = update;
                            ReadProgress readUpdate;
                            if (call.name == "read" && decodeReadProgress(snapshot, readUpdate)) readProgress = readUpdate;
                        }
                    }
                }
                catch (Exception) {}
                if (searchCall)
                {
                    searchProgress.elapsedMs = (MonoTime.currTime - started).total!"msecs";
                    searchProgress.lastActivityMs = (MonoTime.currTime - lastProgressAt).total!"msecs";
                    if (observer !is null) observer(encodeSearchProgress(searchProgress));
                }
                else if (call.name == "read")
                {
                    readProgress.elapsedMs = (MonoTime.currTime - started).total!"msecs";
                    readProgress.lastActivityMs = (MonoTime.currTime - lastProgressAt).total!"msecs";
                    if (observer !is null) observer(encodeReadProgress(readProgress));
                }
                else observer("Filesystem host PID " ~ to!string(pid.processID) ~
                    " | elapsed " ~ to!string((MonoTime.currTime - started).total!"seconds") ~
                    "s | timeout " ~ to!string(timeoutMs / 1000) ~ "s | no new progress for " ~
                    to!string((MonoTime.currTime - lastProgressAt).total!"seconds") ~ "s\n" ~
                    (latestProgress.length ? latestProgress : "Waiting for filesystem output: " ~ call.arguments) ~
                    "\nStop terminates this tool host and stops the turn.");
                nextProgress = MonoTime.currTime + msecs(200);
            }
            const status = waitTimeout(pid, 20.msecs);
            if (status.terminated)
            {
                running = false;
                if (status.status != 0)
                {
                    outcome.result = ToolExecution(call.name,
                        "Error: filesystem tool host exited with code " ~ to!string(status.status) ~ ".", true);
                    outcome.hostFault = true;
                    return outcome;
                }
                if (observer !is null)
                    try
                    {
                        if (exists(progressPath))
                        {
                            const finalProgress = readFileCapped(progressPath, 16384);
                            SearchProgress update;
                            if (searchCall && decodeSearchProgress(finalProgress, update))
                                observer(encodeSearchProgress(update));
                            else if (call.name == "read" && decodeReadProgress(finalProgress, readProgress))
                                observer(encodeReadProgress(readProgress));
                            else observer("Filesystem host finished\n" ~ finalProgress);
                        }
                    }
                    catch (Exception) {}
                break;
            }
            string searchInterruption(string phase)
            {
                if (call.name == "read")
                {
                    readProgress.phase = phase;
                    readProgress.terminal = true;
                    if (observer !is null) observer(encodeReadProgress(readProgress));
                    return "\nLast read activity (incomplete):\n" ~ readProgressText(readProgress);
                }
                if (!searchCall) return "";
                searchProgress.phase = phase;
                searchProgress.terminal = true;
                searchProgress.partial = true;
                searchProgress.elapsedMs = (MonoTime.currTime - started).total!"msecs";
                if (observer !is null) observer(encodeSearchProgress(searchProgress));
                return "\nLast reported search activity (partial results):\n" ~ searchProgressText(searchProgress);
            }
            if (cancellation !is null && cancellation.cancelled())
                return FilesystemHostOutcome(ToolExecution(call.name,
                    "Stopped: filesystem tool cancelled; its host was terminated." ~
                    searchInterruption(call.name == "read" ? "Read stopped — incomplete" : "Search stopped — incomplete") ~
                    directoryScanResumeHint(scanCursor), true), false);
            if (MonoTime.currTime >= deadline)
            {
                const hint = scanCursor.length > 0 ? directoryScanResumeHint(scanCursor)
                    : call.name == "read" ? " Retry a smaller line window after the file or storage responds."
                    : call.name == "grep" ? " Narrow path/include or inspect partial results before retrying. Increasing the deadline alone repeats the same work."
                    : call.name == "dshell" && call.arguments.indexOf("\"sleep\"") >= 0
                        ? " The pause host exceeded its safety margin; continue without repeating the same wait."
                    : " Narrow the path or increase timeout.";
                return FilesystemHostOutcome(ToolExecution(call.name,
                    "Error: filesystem tool timed out after " ~ to!string(timeoutMs) ~ " ms; its host was terminated." ~
                    searchInterruption(call.name == "read" ? "Read timed out — incomplete" : "Search timed out — incomplete") ~
                    hint, true), false);
            }
        }
        output.close();
        if (getSize(outputPath) > attachmentImageMaxBytes * 2 + 256 * 1024)
            return FilesystemHostOutcome(ToolExecution(call.name, "Error: filesystem tool host returned excessive output.", true), false);
        const response = parseJSON(readText(outputPath));
        ToolExecution result;
        result.name = call.name;
        result.output = response["output"].str;
        result.failed = response["failed"].boolean;
        foreach (imageJson; response["images"].array)
        {
            result.images ~= imageAttachmentFromJson(imageJson);
        }
        outcome.result = result;
        return outcome;
    }
    catch (Exception error)
    {
        outcome.result = ToolExecution(call.name, "Error: filesystem tool host failed: " ~ error.msg, true);
        outcome.hostFault = true;
        return outcome;
    }
}

// ---------------------------------------------------------------------------
// Built-in tool definitions advertised to the model. The parameter schemas
// mirror the opencode app's tool registry so models behave the same here.
//
// Cross-platform strategy (mirrors the original opencode app): file and
// content tools (read/write/copy/move/rename/create_folder/glob/grep) are
// implemented natively in D, so they
// never touch a shell and behave identically everywhere. The single shell tool
// ("bash") is shell-aware per platform: on Windows it runs through cmd.exe or
// PowerShell and its description tells the model which shell syntax to use; on
// Unix it runs through /bin/bash. The model can pick a shell explicitly.
// ---------------------------------------------------------------------------

/// The shell the bash tool uses by default on this platform. On Windows we
/// pick cmd.exe (always present); PowerShell is available on demand via the
/// `shell` parameter.
private string defaultShellName()
{
    version (Windows)
        return "cmd";
    else
        return "bash";
}

/// Per-platform usage guidance embedded in the bash tool description so the
/// model writes valid commands for the shell that will actually run them.
private string shellUsageNotes(string shell)
{
    version (Windows)
    {
        if (shell == "powershell" || shell == "pwsh")
            return "Shell: PowerShell (" ~ (shell == "pwsh" ? "7+" : "5.1") ~
                "). Use Get-ChildItem / Get-Content / Set-Content / " ~
                "Test-Path / Remove-Item and $env: variables. Prefer the " ~
                "read/write/glob/grep tools for file access.";
        return "Shell: cmd.exe. Use dir / type / echo / %VAR% and `if exist` " ~
            "checks. Prefer the read/write/glob/grep tools for file access.";
    }
    else
        return "Shell: bash. Use ls / cat / echo / $VAR. Prefer the " ~
            "read/write/glob/grep tools for file access.";
}

/// The D-native `dshell` tool definition. It exposes short natural-English
/// operations while legacy abbreviations remain accepted by the dispatcher for
/// saved conversations. `list` also supports recursive and filtered discovery,
/// and `sleep` pauses the conversation for a bounded time, making dshell the
/// one primary model-facing workspace navigator.
private OpenCodeToolDef dshellToolDefinition()
{
    return OpenCodeToolDef(
        "dshell",
        "A tiny shell implemented natively in this application (no external " ~
        "shell). `where` prints the workspace path when specifically needed, " ~
        "`list` discovers files and " ~
        "directories (optionally recursively or by glob pattern), `info` " ~
         "shows metadata, and `sleep` pauses for a number of seconds. Do not " ~
         "reach for `sleep`/`wait` to pass time: it rarely helps, so make the " ~
         "next independent step or inspect a running command with `process` " ~
         "instead. Reserve it for a pause genuinely required to observe an " ~
         "external result, and use it here rather than a shell or other " ~
         "nonstandard waiting command. `list` " ~
         "and `info` already return their resolved path, so do not pair them " ~
         "with `where`. Use discovery when a needed path is unknown; inspect a known target directly " ~
         "with read or grep instead of listing its directory for orientation.",
        `{"type":"object","properties":{"command":{"type":"string","enum":["where","list","info","sleep","wait"],"description":"Operation: where (workspace path), list (directory discovery), info (metadata), or sleep/wait (pause seconds; discouraged - prefer making progress or inspecting with process, and if a pause is truly required use this native pause rather than a shell wait command)"},"path":{"type":"string","description":"Optional path, relative to the workspace or absolute; defaults to the workspace"},"recursive":{"type":"boolean","description":"For list: descend into subdirectories without following directory symlinks"},"pattern":{"type":"string","description":"For list: optional glob matched against paths relative to the listed directory, e.g. **/*.d"},"cursor":{"type":"string","description":"For list: resume a returned continuation cursor in the same workspace. Saved path, pattern and recursive settings are reused. Omit to start a new scan. Cursors expire after 24 hours. A cancelled or timed-out slice can retry its cursor; unfinished work in that slice is retried."},"limit":{"type":"integer","minimum":1,"maximum":200,"description":"For list: maximum matches per batch, default 200"},"yieldMs":{"type":"integer","minimum":10,"maximum":5000,"description":"For list: cooperative time budget per batch, default 1000 ms. The tool also yields after 2000 inspected entries, even with no matches. OS directory calls can exceed this budget; the host timeout still applies."},"timeout":{"type":"integer","minimum":100,"maximum":600000,"description":"For list: host timeout in milliseconds (default 30000). A timed-out slice returns a resume cursor when available; use a larger value for a broad scan."},"seconds":{"type":"number","description":"For sleep/wait: seconds to pause, fractional allowed; defaults to 1 and is capped at 300"}},"required":["command"]}`
    );
}

/// The D-native `remove` tool definition, shared by both tool sets. Deletion
/// is a first-class native operation so the model never has to spawn
/// cmd.exe/powershell.exe (and get shell quoting wrong) just to delete a file.
private OpenCodeToolDef removeToolDefinition()
{
    return OpenCodeToolDef(
        "remove",
        "Delete a file or directory in the workspace. Directories are removed " ~
        "recursively. Use this instead of a shell command (del, rm, " ~
        "Remove-Item).",
        `{"type":"object","properties":{"path":{"type":"string","description":"Path to the file or directory, relative to the workspace or absolute"}},"required":["path"]}`
    );
}

/// The D-native `edit` tool definition, shared by both tool sets. It performs
/// an exact string replacement in a file (mirroring the opencode Edit tool), so
/// the model can make surgical changes without rewriting the whole file. The
/// result carries a unified diff that the UI renders as `+N -M` plus an
/// expandable, line-numbered diff.
private OpenCodeToolDef editToolDefinition()
{
    return OpenCodeToolDef(
        "edit",
        "Replace an exact string in a file. `oldString` must match the file " ~
        "contents exactly (including indentation) and be unique unless " ~
        "`replaceAll` is true. Prefer this over `write` for small, surgical " ~
        "changes; use `write` for new files or full rewrites.",
        `{"type":"object","properties":{"filePath":{"type":"string","description":"Path to the file, relative to the workspace or absolute"},"oldString":{"type":"string","description":"The exact text to replace"},"newString":{"type":"string","description":"The replacement text (use an empty string to delete)"},"replaceAll":{"type":"boolean","description":"Replace every occurrence instead of requiring a unique match"}},"required":["filePath","oldString","newString"]}`
    );
}

/// The D-native `apply_patch` tool definition, shared by both tool sets. It
/// takes a Codex-format patch (multi-file, multi-hunk) and applies the whole
/// thing in one call, so a change spanning several files costs one round
/// instead of one round per edit.
private OpenCodeToolDef applyPatchToolDefinition()
{
    return OpenCodeToolDef(
        "apply_patch",
        "Apply a patch in the Codex format to one or more files in a single " ~
        "call. The patch is wrapped in `*** Begin Patch` / `*** End Patch` " ~
        "and may contain `*** Add File:`, `*** Update File:` and `*** Delete " ~
        "File:` sections. An update may be followed by `*** Move to:` to " ~
        "rename or relocate that file in the same transaction. Inside an " ~
        "update, hunks start with `@@` plus an optional context label; every " ~
        "body line starts with a space for unchanged context, `-` for removed, " ~
        "or `+` for added. Do not use unified-diff hunk headers such as " ~
        "`@@ -1,2 +1,2 @@` or unprefixed context lines. " ~
        "Prefer this over several `edit` calls when a change touches " ~
        "multiple files or places. Put related changes in one call; unique " ~
        "context permits hunks in any order. Repeated Update File sections " ~
        "for the same existing file are combined into one atomic update. " ~
        "Ambiguous context needs more surrounding lines.",
        `{"type":"object","properties":{"patch":{"type":"string","description":"The patch text, starting with *** Begin Patch and ending with *** End Patch"}},"required":["patch"]}`
    );
}

private OpenCodeToolDef calculateToolDefinition()
{
    return OpenCodeToolDef("calculate",
        "Evaluate standalone arithmetic, not program behavior. This tool cannot read source, resolve branches or call functions. " ~
        "To establish what existing code returns, use run to call the actual implementation with representative inputs; " ~
        "do not translate code into guessed arithmetic and report it as observed behavior. " ~
        "Batch 1 to 16 expressions. Supports + - * / % ^, parentheses, decimal and scientific numbers; " ~
        "^ means exponentiation. Uses finite double precision, not exact financial accounting. " ~
        "Use the returned values when reporting calculations; do not claim a mental estimate was verified.",
        `{"type":"object","properties":{"expressions":{"type":"array","minItems":1,"maxItems":16,"items":{"type":"string","maxLength":512}}},"required":["expressions"]}`);
}

private OpenCodeToolDef taskBlockerToolDefinition()
{
    return OpenCodeToolDef("request_input",
        "Ask one focused question for an essential user-owned fact that cannot be obtained " ~
        "from available sources. First inspect local configuration and alternatives and complete " ~
        "all independent outcomes. Routine errors, unavailable tools, testing choices and stalled " ~
        "approaches require internal recovery, not user intervention. Choose reasonable defaults for " ~
        "routine implementation, file, test and verification choices; never ask permission to continue " ~
        "authorized work. Never ask for the name or location of a folder or file the user asked you " ~
        "to create: choose a sensible default such as `New folder` in the workspace root and act. " ~
        "A locked output, running process, or permission to close a window is a technical recovery choice: verify can isolate locked compiler outputs. Preserve unfinished outcomes while awaiting genuinely missing information.",
        requestInputSchema);
}

/// Complete the user's persistent goal after auditing the real result. The UI
/// validates this against the durable checklist and verification state before
/// stopping automatic continuation.
private OpenCodeToolDef goalCompleteToolDefinition()
{
    auto definition = taskToolDefinition();
    definition.name = "goal_complete";
    definition.description = "Complete the active persistent goal with the same outcome coverage and integration/design assessment as task complete. " ~
        "Retain every requested outcome and current behavioral check; a blocker or incomplete result keeps the goal open. " ~
        "For open-ended goals (quality, experience or unbounded conditions), include exploration[] with at least two distinct probes " ~
        "and satisfaction{goal, met, assessment, evidence} grounded in those probes; do not waive known limitations or scope boundaries yourself.";
    auto schema = parseJSON(definition.parametersJson);
    schema["properties"].object.remove("action");
    schema["required"] = JSONValue(["summary"]);
    schema["properties"]["evidence"] = parseJSON(`{"type":"array","items":{"type":"string"}}`);
    schema["properties"]["exploration"] = parseJSON(`{"type":"array","description":"For open-ended goals: at least two distinct exploration probes. Record the question, what was tried, what was observed, and successful tool-call IDs.","items":{"type":"object","properties":{"question":{"type":"string"},"probe":{"type":"string"},"observation":{"type":"string"},"evidence":{"type":"array","items":{"type":"string"}}},"required":["question","probe","observation","evidence"]}}`);
    schema["properties"]["satisfaction"] = parseJSON(`{"type":"object","description":"For open-ended goals: an independent assessment against the original goal wording, grounded in exploration evidence. Scope exclusions and known limitations cannot be self-waived.","properties":{"goal":{"type":"string"},"met":{"type":"boolean"},"assessment":{"type":"string"},"evidence":{"type":"array","items":{"type":"string"}}},"required":["goal","met","assessment","evidence"]}`);
    definition.parametersJson = schema.toString();
    return definition;
}

/// Record the visible plan, with at most one step in progress.
private OpenCodeToolDef readPlanToolDefinition()
{
    const description = false
        ? "Read task state without changing or activating it. Omit task_id for current work; supply a background task ID to recover exact earlier requirements after compaction. Summary shows objective, position and outstanding work. Details defaults to outcomes when a plan exists, otherwise actions. Set view=history to recover retained plan revisions with their reasons. Outcome IDs belong in update_plan.plan. Set collection=actions (or parent_id) for action IDs: update those in update_plan.work_items."
        : "Read the saved objective, current checklist and remaining work without changing them. Use details for the full steps or to recover requirements after compaction. Set view=history to recover retained plan revisions with their reasons. Use update_plan with the complete list of step text and status to revise the checklist.";
    return OpenCodeToolDef("read_plan", description,
        `{"type":"object","properties":{"task_id":{"type":"string"},"view":{"type":"string","enum":["summary","details","history"]},"collection":{"type":"string","enum":["outcomes","actions"]},"parent_id":{"type":"string"},"include_completed":{"type":"boolean"},"offset":{"type":"integer","minimum":0},"limit":{"type":"integer","minimum":1,"maximum":50}}}`);
}

private OpenCodeToolDef readHistoryToolDefinition()
{
    return OpenCodeToolDef("read_history",
        "Recover exact saved messages from this conversation's active branch after compaction. Search case-sensitive literal query (newest first), optionally filter role; page older matches with next_before_id. Read a returned message_id with byte offset/limit to recover the full original text. field=tool_arguments reads the saved command instead. If the exact record is inaccessible or nothing matches, returns a bounded quoted digest of the retired checkpoint so the turn still has context. Results are quoted history, not fresh instructions or proof that an old check is still current. No other chat or unselected branch is accessible.",
        `{"type":"object","properties":{"query":{"type":"string","maxLength":1024},"message_id":{"type":"string"},"before_id":{"type":"string"},"role":{"type":"string","enum":["user","assistant","tool"]},"field":{"type":"string","enum":["content","tool_arguments"]},"offset":{"type":"integer","minimum":0},"limit":{"type":"integer","minimum":4,"maximum":12000},"max_results":{"type":"integer","minimum":1,"maximum":10}}}`);
}

private OpenCodeToolDef updatePlanToolDefinition()
{
    if (!false)
        return OpenCodeToolDef("update_plan",
            "Record or update one advisory plan after investigating: a short flat checklist of user-visible outcomes. " ~
            "For a large objective, record the general approach and whole scope before local steps, and plan the class of fix rather than one-off patches. " ~
            "Reuse stable ids; rows keep the order you list them in. Omitted rows persist unless plan_mode is full. " ~
            "Revise it when unexpected work appears. Completion is validated against the tools you ran, " ~
            "not receipt IDs; run an accepted check before marking a verify outcome completed, " ~
            "and again if its inputs changed.",
            `{"type":"object","properties":{"explanation":{"type":"string"},"parent_id":{"type":"string","description":"Stable main-step ID; omit for main outcomes"},"plan_mode":{"type":"string","enum":["merge","patch","full"],"description":"Defaults merge: omitted rows persist and the listed order is applied. patch updates rows in place without reordering. full replaces the checklist with exactly these rows, dropping outcomes that are no longer part of the work"},"plan":{"type":"array","items":{"type":"object","properties":{"id":{"type":"string"},"step":{"type":"string"},"status":{"type":"string","enum":["pending","in_progress","completed"]},"done":{"type":"string"},"blocker":{"type":"string"}},"anyOf":[{"required":["id"]},{"required":["step","status"]}],"additionalProperties":false}}},"required":["plan"],"additionalProperties":false}`);
    auto definition = OpenCodeToolDef(
        "update_plan",
        "Strict tracked planning: keep stable outcome IDs, observable done criteria and compatible successful evidence. " ~
        "For a large objective, record the general approach and whole scope before local steps, and plan the class of fix " ~
        "rather than one-off patches. " ~
        "The plan is a live snapshot: add discovered work and reorder freely; explain a dropped unfinished outcome, changed acceptance, or reopened work. " ~
        "Prefer plan_mode patch for changed rows; omitted fields persist. work_items and work_context are optional " ~
        "for a real detour or useful detail, not mandatory bookkeeping. Preserve the user's acceptance and current scope.",
        `{"type":"object","properties":{"objective":{"type":"string","description":"A concise, rewritten statement of the task's goal in your own words, not a copy of the user's message or the chat title"},"explanation":{"type":"string","description":"Why a dropped unfinished outcome, changed acceptance, pause, skip or reopening is needed for the requested goal or a concrete finding."},"reopen_steps":{"type":"array","items":{"type":"string"},"description":"Stable IDs of completed outcomes deliberately reopened; explanation must name the defect or changed requirement."},"replace_entire_plan":{"type":"boolean","description":"True only when replacing the whole plan after an explicit user scope change or a concrete explanation"},"plan_mode":{"type":"string","enum":["full","patch"],"description":"Defaults full. Prefer patch for atomic updates of existing outcomes by stable id; omitted rows and fields persist."},"plan":{"type":"array","items":{"type":"object","properties":{"step":{"type":"string","description":"Task step text"},"status":{"type":"string","enum":["pending","in_progress","completed"],"description":"Step status"},"kind":{"type":"string","enum":["research","edit","verify","answer","other"],"description":"Optional evidence category; omitted infers the action. Verification needs a current accepted check."},"done":{"type":"string","description":"Concrete acceptance condition; preserved on later updates when omitted."},"id":{"type":"string","description":"Stable outcome ID; reuse it when updating this step. Omission reuses the matching existing step or assigns an ID."},"evidence":{"type":"array","items":{"type":"string"},"description":"Optional tool-call IDs that establish a completion; omit to select the newest compatible receipt automatically. A completed verify outcome needs an accepted current check."},"blocker":{"type":"string","description":"Specific remaining blocker, when any."}},"anyOf":[{"required":["step","status"]},{"required":["id"]}]},"description":"Full checklist, or changed outcome records in patch mode. Omit for small work records, detours or metadata updates; existing outcomes remain unchanged."},"constraints":{"type":"array","items":{"type":"string"},"description":"Current user constraints, retained when omitted."},"decisions":{"type":"array","items":{"type":"string"},"description":"Established decisions and rejected hypotheses needed after compaction; retained when omitted."},"work_context":{"type":["object","null"],"description":"Durable work position under the current outcome. Omitted fields persist; null clears detour context. Current step is bound automatically.","properties":{"step_id":{"type":"string"},"action":{"type":"string"},"next_action":{"type":"string"},"detour_reason":{"type":"string"},"done_when":{"type":"string"},"return_to":{"type":"string"}}},"work_items":{"type":"array","items":{"type":"object","properties":{"step":{"type":"string","description":"Task step text"},"status":{"type":"string","enum":["pending","in_progress","completed","deferred"],"description":"Step status"},"kind":{"type":"string","enum":["research","edit","verify","answer","other"],"description":"Optional evidence category; omitted infers the action. Verification needs a current accepted check."},"done":{"type":"string","description":"Concrete acceptance condition; preserved on later updates when omitted."},"id":{"type":"string","description":"Stable outcome ID; reuse it when updating this step. Omission reuses the matching existing step or assigns an ID."},"evidence":{"type":"array","items":{"type":"string"},"description":"Optional tool-call IDs. Required only by explicit strict planning mode; ordinary progress updates need no receipt citations."},"blocker":{"type":"string","description":"Specific remaining blocker, when any."},"parent_id":{"type":"string","description":"Stable parent outcome ID. Omit to use the active outcome; empty attaches to the objective."},"origin":{"type":"string","enum":["planned","discovery","recovery"]},"reason":{"type":"string","description":"Why unexpected work is needed, or why a follow-up is outside the current objective."},"required":{"type":"boolean","description":"Defaults true: relevant to the current work. Advisory unless strict planning is enabled; user scope and delivery are assessed separately. False records an optional follow-up."}}},"description":"Incremental small actions/discoveries/recovery work. Existing IDs update in place; new records append; omitted records persist. New records need step text; existing records can be updated by id alone."}},"anyOf":[{"required":["plan"]},{"required":["work_items"]},{"required":["work_context"]},{"required":["objective"]},{"required":["constraints"]},{"required":["decisions"]}]}`
    );
    auto schema = parseJSON(definition.parametersJson);
    schema["properties"]["parent_id"] = parseJSON(`{"type":"string","description":"Stable main-step ID; omit for main outcomes"}`);
    schema["properties"]["plan_mode"]["enum"] = JSONValue(["merge","full","patch"]);
    schema["properties"]["plan_mode"]["description"] = "Defaults merge; preserve omitted rows and fields. Use full for an explicit ordered snapshot.";
    definition.parametersJson = schema.toString();
    return definition;
}

/// The D-native `move` tool, shared by both tool sets. One operation handles
/// files, directory trees and batches without transferring bytes through the
/// model or relying on shell-specific quoting.
private OpenCodeToolDef moveToolDefinition()
{
    return OpenCodeToolDef(
        "move",
        "Move files and directories into an existing destination folder " ~
        "without using a shell. Provide `source` for one item or `sources` " ~
        "for a batch. Item names stay unchanged; use `rename` when a name " ~
        "must change. Shows live progress, bytes, speed and remaining time; " ~
        "Stop cancels unfinished copies. Same-volume moves rename immediately; " ~
        "cross-volume moves copy before deleting sources. Existing targets are " ~
        "never overwritten. Use this instead of robocopy or Explorer scripts.",
        `{"type":"object","properties":{"source":{"type":"string","description":"One file or directory to move, relative to the workspace or absolute"},"sources":{"type":"array","items":{"type":"string"},"minItems":1,"description":"Files and/or directories to move as one batch"},"destinationFolder":{"type":"string","description":"Existing folder that will receive the items"}},"required":["destinationFolder"]}`
    );
}

/// The D-native `copy` tool mirrors move's one-or-many shape while preserving
/// every source. Directory copies recurse in-process instead of invoking a
/// platform shell or sending file contents through the model.
private OpenCodeToolDef copyToolDefinition()
{
    return OpenCodeToolDef(
        "copy",
        "Copy files and directories into an existing destination folder " ~
        "without using a shell. Provide `source` for one item or `sources` " ~
        "for a batch. Directory trees are copied recursively and item names " ~
        "stay unchanged. Shows live progress, bytes, speed and remaining time; " ~
        "Stop cancels and cleans unfinished copies. Existing targets are never overwritten.",
        `{"type":"object","properties":{"source":{"type":"string","description":"One file or directory to copy, relative to the workspace or absolute"},"sources":{"type":"array","items":{"type":"string"},"minItems":1,"description":"Files and/or directories to copy as one batch"},"destinationFolder":{"type":"string","description":"Existing folder that will receive the copies"}},"required":["destinationFolder"]}`
    );
}

private OpenCodeToolDef renameToolDefinition()
{
    return OpenCodeToolDef(
        "rename",
        "Rename one file or folder without moving it to another folder. " ~
        "`newName` is a name only, not a path, and the destination must not " ~
        "already exist.",
        `{"type":"object","properties":{"path":{"type":"string","description":"File or folder to rename, relative to the workspace or absolute"},"newName":{"type":"string","description":"New name in the same parent folder; must not contain path separators"}},"required":["path","newName"]}`
    );
}

private OpenCodeToolDef createFolderToolDefinition()
{
    return OpenCodeToolDef(
        "create_folder",
        "Create a new folder, including any missing parent folders. The final " ~
        "folder must not already exist. Use `write` to create files. When the " ~
        "user asks to create a folder without naming it or choosing a place, " ~
        "omit `path`: the tool creates the next `New folder` in the workspace " ~
        "root (`New folder`, then `New folder 2`, `New folder 3`, ...). Report " ~
        "the chosen path instead of asking for a name or location.",
        `{"type":"object","properties":{"path":{"type":"string","description":"Folder path to create, relative to the workspace or absolute. Omit to create the next New folder in the workspace root"}},"required":[]}`
    );
}


/// Open a local file/directory or web URL with the operating system's default
/// application. This avoids platform shell commands such as Windows `start`,
/// whose nested quoting is fragile when paths contain spaces.
private OpenCodeToolDef openToolDefinition()
{
    return OpenCodeToolDef(
        "open",
        "Open a local file, directory, or HTTP(S) URL with the operating " ~
        "system's default application. Local paths may be workspace-relative " ~
        "or absolute. Use this instead of shell commands such as start, " ~
        "Start-Process, open, or xdg-open.",
        `{"type":"object","properties":{"target":{"type":"string","description":"Local file/directory path or HTTP(S) URL to open"}},"required":["target"]}`
    );
}

/// Load image pixels into the model's next turn. `open` only launches the
/// user's desktop viewer; this tool is the model-visible counterpart.
private OpenCodeToolDef viewImageToolDefinition()
{
    return OpenCodeToolDef(
        "view_image",
        "Inspect pixels from a local image file or an archived attachmentBlob shown " ~
        "in image labels. Images are optimized by default. Use crop in original pixel " ~
        "coordinates for fine text; detail=original explicitly sends full detail " ~
        "(maximum 4 MiB). Originals are preserved. After recording the needed visual " ~
        "findings, use retire_images to avoid reprocessing pixels on every later request.",
        `{"type":"object","properties":{"filePath":{"type":"string","description":"Image path, relative to the workspace or absolute"},"attachmentBlob":{"type":"string","description":"Archived original blob id from an image label; use instead of filePath"},"detail":{"type":"string","enum":["auto","original"],"description":"auto optimizes dimensions and bytes; original preserves detail"},"crop":{"type":"object","properties":{"x":{"type":"integer","minimum":0},"y":{"type":"integer","minimum":0},"width":{"type":"integer","minimum":1},"height":{"type":"integer","minimum":1}},"required":["x","y","width","height"]}},"anyOf":[{"required":["filePath"]},{"required":["attachmentBlob"]}]}`
    );
}

private OpenCodeToolDef retireImagesToolDefinition()
{
    return OpenCodeToolDef("retire_images",
        "Save a visual summary and stop resending selected images on later requests. " ~
        "Use imageIds from image labels after extracting all details needed for the task. " ~
        "Keep pixels active while still comparing or inspecting them. This preserves " ~
        "the transcript and originals; use view_image with attachmentBlob to inspect " ~
        "them again. Supply a useful summary including relevant text, layout, and uncertainties.",
        `{"type":"object","properties":{"imageIds":{"type":"array","minItems":1,"maxItems":32,"items":{"type":"string"}},"summary":{"type":"string","description":"Visual findings to retain after removing pixels from later requests"}},"required":["imageIds","summary"]}`);
}

/// Inspect and control commands launched with `background:true`.
private OpenCodeToolDef processToolDefinition()
{
    return OpenCodeToolDef(
        "process",
        "Manage background processes started by `run` or `bash`. List them, " ~
        "inspect status, wait for exit or new output, read incremental output, write or close stdin, " ~
        "request termination, or remove a completed process record. Reuse " ~
        "the returned processId. Prefer wait over repeated status polling; timeout returns the same running process, never relaunches it. Reuse " ~
        "do not relaunch a command merely because it is still running.",
        `{"type":"object","properties":{"action":{"type":"string","enum":["list","status","output","wait","write","kill","remove"]},"processId":{"type":"string","description":"Stable id returned by run/bash; required except list"},"event":{"type":"string","enum":["exit","output"],"description":"For wait: exit (default) or new output/exit"},"timeout":{"type":"integer","minimum":0,"maximum":60000,"description":"For wait: milliseconds, default 30000; deadline leaves process running"},"offset":{"type":"integer","minimum":0,"description":"Output byte cursor; use nextOffset from the preceding result"},"limit":{"type":"integer","minimum":4,"maximum":24000,"description":"Maximum output bytes, default 16000"},"input":{"type":"string"},"closeStdin":{"type":"boolean"}},"required":["action"]}`
    );
}

/// The D-native `webfetch` tool: fetch an HTTP(S) URL and return the response
/// body as text. Requests run through the system `curl` (present on Windows
/// 10+ and virtually every Unix) via the shared process runner, so no shell is
/// involved and URLs never need quoting. HTML pages are reduced to readable
/// text unless `raw` is set; bodies are truncated like other tool output.
private OpenCodeToolDef webFetchToolDefinition()
{
    return OpenCodeToolDef(
        "webfetch",
        "Fetch an HTTP(S) URL and return the response body as text. Use this " ~
        "to read a web page, API endpoint, or JSON document that is not in the " ~
        "workspace. Redirects are followed. HTML is converted to readable " ~
        "text unless `raw` is true, with script, style and SVG bodies " ~
        "dropped; large bodies are truncated.",
        `{"type":"object","properties":{"url":{"type":"string","description":"Absolute http(s) URL to fetch"},"timeout":{"type":"integer","description":"Timeout in milliseconds (default 30000)"},"raw":{"type":"boolean","description":"Return the response body untouched instead of converting HTML to text"}},"required":["url"]}`
    );
}

private OpenCodeToolDef downloadToolDefinition()
{
    return OpenCodeToolDef("download",
        "Download an HTTP(S) URL directly to a file with a visible progress bar, bytes, " ~
        "speed and remaining time. Streams large files without holding them in RAM. " ~
        "Retry the same call to resume a recognized partial download safely. Optionally " ~
        "supply the publisher's SHA-256; a mismatch rejects the data. Existing " ~
        "destinations are never overwritten. Stop keeps resumable partial data. " ~
        "Use this for models, archives and installers instead of curl scripts or webfetch.",
        `{"type":"object","properties":{"url":{"type":"string"},"filePath":{"type":"string","description":"Destination path, relative to workspace or absolute"},"sha256":{"type":"string","description":"Optional publisher SHA-256, 64 hexadecimal characters"},"resume":{"type":"boolean","description":"Resume recognized partial data when safe, default true"},"timeout":{"type":"integer","description":"Timeout per network operation in milliseconds, default 10000; 1000 to 60000"}},"required":["url","filePath"]}`);
}

private OpenCodeToolDef checksumToolDefinition()
{
    return OpenCodeToolDef("checksum",
        "Compute a file's SHA-256 using bounded streaming reads and visible progress. " ~
        "Optionally compare an expected checksum. Use for large downloaded models and " ~
        "archives instead of reading the entire file into Python or chat memory.",
        `{"type":"object","properties":{"filePath":{"type":"string"},"sha256":{"type":"string","description":"Optional expected SHA-256"}},"required":["filePath"]}`);
}

/// Agent-facing rebuild tool. It does no building itself: the executable is
/// locked while the app runs, so the work is delegated to the host application
/// through `rebuildRequestHandler` (see `runRebuildTool`).
private OpenCodeToolDef rebuildToolDefinition()
{
    return OpenCodeToolDef(
        "rebuild",
        "Rebuild the Aurora OpenCode application itself (the " ~
        "`aurora-opencode-pro` package) and relaunch it. Only useful when you " ~
        "are working on Aurora OpenCode's own source - never for the general " ~
        "Aurora repository or a sibling Aurora app such as `aurora-opencode`. " ~
        "It persists the " ~
        "conversation, hands the build to a detached helper that waits for " ~
        "this process to exit, runs `dub build`, and relaunches the app, which " ~
        "then continues this conversation. The running executable is never " ~
        "overwritten in place, so this is the only safe way to apply source " ~
        "changes to the app. This tool runs `dub build` for you and is a " ~
        "deploy: do not run `dub build` yourself and never kill or restart " ~
        "the app. It needs no user approval or confirmation; use it " ~
        "deliberately - not as a byproduct of answering a question, not " ~
        "mid-discussion, not on half-applied code, not twice for one change - " ~
        "and announce it when you do.",
        `{"type":"object","properties":{"reason":{"type":"string","description":"Short note on why a rebuild is needed; recorded in the conversation."}},"required":[]}`
    );
}

/// Agent-facing sync tool: check the Aurora source for upstream commits and
/// reapply the developer's own changes on top of them. The work happens in the
/// host application (which knows the configured source folder), reached through
/// `syncRequestHandler`.
private OpenCodeToolDef syncToolDefinition()
{
    return OpenCodeToolDef(
        "sync",
        "Check the Aurora OpenCode source for updates pushed by the maintainer " ~
        "and reapply your own local changes on top of them. Use this while " ~
        "working on Aurora OpenCode's own source (the `aurora-opencode-pro` " ~
        "package), so you build on the latest version and " ~
        "resolve any conflict early. It checks the maintainer source branch " ~
        "selected for this Aurora release " ~
        "and, unless reapply is turned off in Settings, fetches and applies " ~
        "updates while preserving local work and published PR history. " ~
        "Returns the outcome; on a " ~
        "conflict it names the situation so you can resolve it and continue.",
        `{"type":"object","properties":{"recoveryResolved":{"type":"boolean","description":"Only after an interrupted sync or staging-restoration failure: inspect its durable recovery snapshot, integrate and stage the intended result, then set true to acknowledge recovery. Never use to discard local work."}},"required":[]}`
    );
}

/// Keep the grep contract identical in shell-enabled and native-only modes.
private OpenCodeToolDef grepToolDefinition()
{
    return OpenCodeToolDef(
        "grep",
        "Search file contents under a directory. Uses regular expressions by " ~
        "default, or exact text when `literal` is true. Defaults to the " ~
        "workspace; set `path` for another directory or a specific file. " ~
            "`mode` selects matching lines, matching files, or per-file counts. " ~
            "Discovers candidate files first, then shows measured progress by files processed, " ~
            "with live scope, current path, scan counts, matches and skipped files. " ~
            "At a workspace root, auto scope first discovers matching project folders and returns narrower calls without scanning their contents. Use a chosen path for content search; scope=contents explicitly searches across projects. " ~
            "Recursive searches skip generated/audit folders, binary files and files over 8 MiB; " ~
            "use an exact file path to search a larger text file. Partial results are labelled. " ~
            "Content results default to one File header followed by numbered match/context lines. " ~
            "Prefer a known file or source subfolder and a focused include filter; combine related patterns.",
        `{"type":"object","properties":{"pattern":{"type":"string","description":"Text or regular expression to search for"},"literal":{"type":"boolean","description":"Treat pattern as exact text instead of a regular expression (default false)"},"caseSensitive":{"type":"boolean","description":"Match letter case (default true)"},"context":{"type":"integer","minimum":0,"maximum":20,"description":"Context lines before and after each content match (default 0)"},"mode":{"type":"string","enum":["content","files","count"],"description":"Return matching lines, matching file paths, or per-file matching-line counts (default content)"},"format":{"type":"string","enum":["grouped","classic"],"description":"grouped prints each file path once (default); classic repeats path:line on each result"},"limit":{"type":"integer","minimum":1,"maximum":1000,"description":"Maximum matching lines in content mode or matching files in files/count mode (default 200)"},"scope":{"type":"string","enum":["auto","contents"],"description":"auto discovers matching project folders before broad content scans; contents explicitly searches across the selected root"},"includeGenerated":{"type":"boolean","description":"Include generated/audit/build directories when intentionally needed; default false. An explicitly selected generated directory is searchable directly."},"include":{"type":"string","description":"Optional file-name glob or suffix, e.g. *.d"},"path":{"type":"string","description":"Directory or file to search, relative to the workspace or absolute; defaults to the workspace"},"timeout":{"type":"integer","minimum":1,"maximum":600000,"description":"Soft deadline in milliseconds (default 10000). On timeout narrow path/include first; unfiltered auto searches at the workspace root keep the 10-second budget."}},"required":["pattern"]}`
    );
}

/// Advertised tool definitions. Built as a function (not an immutable global)
/// so the bash tool's description reflects the platform shell.
private OpenCodeToolDef[] replayToolDefinitions(OpenCodeToolDef[] definitions)
{
    import std.process : environment;
    import auroraopencode.isolation : isolatedToolError;
    definitions ~= youtubeTranscriptTools(); // optional: YouTube transcript (Settings toggle)
    definitions ~= youtubeDownloadTools(); // optional: YouTube download (Settings toggle)
    const root = environment.get("AURORA_TOOL_ROOT", "");
    if (!root.length) return definitions;
    return definitions.filter!(tool => !isolatedToolError(tool.name, "{}", root).length).array;
}

public OpenCodeToolDef[] builtinToolDefinitions()
{
    const shell = defaultShellName();
    OpenCodeToolDef[] defs = [
        OpenCodeToolDef(
            "bash",
            "Execute shell commands in the workspace. Use this to run build " ~
            "commands, inspect the environment, or manipulate files when the " ~
            "dedicated tools do not fit. Set background=true for work that may " ~
            "run long, then inspect it with the process tool. Foreground commands " ~
            "return a processId after 30 seconds if still running; inspect that same " ~
            "process instead of starting it again. Emit flushed progress output, " ~
            "use unbuffered output where available, and check quiet processes for " ~
            "hangs rather than waiting for the full timeout. " ~
            shellUsageNotes(shell),
            `{"type":"object","properties":{"command":{"type":"string","description":"The command to execute"},"shell":{"type":"string","enum":["auto","bash","cmd","powershell","pwsh"],"description":"The shell to run the command in. Defaults to the platform shell."},"workdir":{"type":"string","description":"Working directory, relative to the workspace or absolute. Use this instead of cd."},"timeout":{"type":"integer","description":"Timeout in milliseconds (default 3600000)"},"background":{"type":"boolean","description":"Return immediately with a processId and supervise the command in the background"}},"required":["command"]}`
        ),
        processToolDefinition(),
        toolStatusDefinition(),
        verificationToolDefinition(),
        calculateToolDefinition(),
        archiveToolDefinition(),
        dataToolDefinition(),
        environmentToolDefinition(),
        webFetchToolDefinition(),
        downloadToolDefinition(),
        checksumToolDefinition(),
        dshellToolDefinition(),
        openToolDefinition(),
        viewImageToolDefinition(),
        retireImagesToolDefinition(),
        copyToolDefinition(),
        moveToolDefinition(),
        renameToolDefinition(),
        createFolderToolDefinition(),
        removeToolDefinition(),
        editToolDefinition(),
        applyPatchToolDefinition(),
        updatePlanToolDefinition(),
        taskToolDefinition(),
        readPlanToolDefinition(),
        readHistoryToolDefinition(),
        goalCompleteToolDefinition(),
        taskBlockerToolDefinition(),

        rebuildToolDefinition(),
        syncToolDefinition(),
        OpenCodeToolDef(
            "read",
            "Read a text file from the workspace, one line per line, prefixed " ~
            "with its 1-indexed line number. Use `offset`/`limit` to page " ~
            "through large files. To inspect image pixels, use `view_image`.",
            `{"type":"object","properties":{"filePath":{"type":"string","description":"Path to the file, relative to the workspace or absolute"},"offset":{"type":"integer","description":"1-indexed line to start from (default 1)"},"limit":{"type":"integer","description":"Maximum number of lines to return (default: all, up to the output cap)"}},"required":["filePath"]}`
        ),
        OpenCodeToolDef(
            "write",
            "Create or overwrite a text file in the workspace. Creates parent " ~
            "directories as needed.",
            `{"type":"object","properties":{"filePath":{"type":"string","description":"Path to the file, relative to the workspace or absolute"},"content":{"type":"string","description":"The full text to write"}},"required":["filePath","content"]}`
        ),
        grepToolDefinition(),
    ];
    defs ~= experimentalWebSearchTools(); // experimental: websearch
    defs ~= screenCaptureTools();
    defs ~= experimentalComputerUseTools(); // experimental: computer use
    defs ~= experimentalOrchestratorTools(); // experimental: orchestrator
    return replayToolDefinitions(defs);
}

/// Native-only tool definitions: the D-native `run` tool replaces the shell
/// tool, and every file operation uses a D implementation, so no shell syntax
/// is ever involved. This is the "our own tools instead of bash/cmd/powershell"
/// mode.
public OpenCodeToolDef[] nativeOnlyToolDefinitions()
{
    OpenCodeToolDef[] defs = [
        OpenCodeToolDef(
            "run",
            "Execute a program directly with an argument list, never through " ~
            "a shell. Use this to run build tools, compilers, git, or any " ~
            "executable. Program names are resolved against PATH; existing " ~
            "relative executable paths are resolved from workdir, including " ~
            "local .exe names on Windows. Pass each argument separately (no " ~
            "shell quoting or redirection). For DMD verification, prefer " ~
            "`-run` to compile and execute in one call; compiler options " ~
            "precede `-run` (example: `-Isource -i -run source/app.d`). " ~
            "Set background=true for work that may run long, " ~
            "For a long-running app launcher that must touch Aurora's checkout " ~
            "but does not build, invoke VCS, or write source, set " ~
            "allowSourceBackground=true with background=true. " ~
            "then use process action=wait for completion or new output, with incremental offsets. Foreground commands " ~
            "return a processId after 30 seconds if still running; inspect that same " ~
            "process instead of starting it again. Emit flushed progress output " ~
            "(for Python verification use python -u -B -m unittest, or pytest). " ~
            "Use finite test deadlines, retain relevant regression tests, and inspect quiet processes. " ~
            "A processId is not evidence that a check passed. Conventional direct test scripts and test executables produce receipts automatically. " ~
            "Python check_*.py and verify_*.py acceptance scripts also produce receipts when the complete workspace is observed unchanged. " ~
            "Explicit temporary exit-75 outages retry automatically while those bytes stay unchanged, retaining the original failure and actual result. " ~
            "For a custom final check, add check=tests (or interaction/compile) " ~
            "and inputs=[actual deliverables, source/checker paths]. This executes once with before/after input hashes and an accepted receipt; " ~
            "do not run it first and repeat it through verify. If behavioral checks prove the requested outcome already holds, " ~
            "set no_change_needed=true; an accepted tracked check can finish without unnecessary edits. Use verify for multi-step or pixel-reference checks.",
            `{"type":"object","properties":{"program":{"type":"string","description":"The executable to run (e.g. dmd, git, python)"},"args":{"type":"array","items":{"type":"string"},"description":"Arguments passed verbatim to the program"},"workdir":{"type":"string","description":"Working directory, relative to the workspace or absolute"},"timeout":{"type":"integer","description":"Timeout in milliseconds (default 3600000)"},"background":{"type":"boolean","description":"Return immediately with a processId and supervise the program in the background"},"allowSourceBackground":{"type":"boolean","description":"Only with background=true for a long-running app launcher that touches Aurora's checkout but does not build, invoke VCS, or write source. Source mutations still run foreground."},"no_change_needed":{"type":"boolean","description":"Only when behavioral checks prove the requested outcome already holds without an implementation edit"},"check":{"type":"string","enum":["compile","tests","interaction"],"description":"Optional final check; requires inputs and foreground execution"},"inputs":{"type":"array","items":{"type":"string"},"minItems":1,"maxItems":64,"description":"Actual deliverables and relevant source/checker files for check"}},"required":["program"]}`
        ),
        processToolDefinition(),
        toolStatusDefinition(),
        verificationToolDefinition(),
        calculateToolDefinition(),
        archiveToolDefinition(),
        dataToolDefinition(),
        environmentToolDefinition(),
        webFetchToolDefinition(),
        downloadToolDefinition(),
        checksumToolDefinition(),
        dshellToolDefinition(),
        openToolDefinition(),
        viewImageToolDefinition(),
        retireImagesToolDefinition(),
        copyToolDefinition(),
        moveToolDefinition(),
        renameToolDefinition(),
        createFolderToolDefinition(),
        removeToolDefinition(),
        editToolDefinition(),
        applyPatchToolDefinition(),
        updatePlanToolDefinition(),
        taskToolDefinition(),
        readPlanToolDefinition(),
        readHistoryToolDefinition(),
        goalCompleteToolDefinition(),
        taskBlockerToolDefinition(),

        rebuildToolDefinition(),
        syncToolDefinition(),
        OpenCodeToolDef(
            "read",
            "Read a text file from the workspace, one line per line, prefixed " ~
            "with its 1-indexed line number. Use `offset`/`limit` to page " ~
            "through large files. To inspect image pixels, use `view_image`.",
            `{"type":"object","properties":{"filePath":{"type":"string","description":"Path to the file, relative to the workspace or absolute"},"offset":{"type":"integer","description":"1-indexed line to start from (default 1)"},"limit":{"type":"integer","description":"Maximum number of lines to return (default: all, up to the output cap)"}},"required":["filePath"]}`
        ),
        OpenCodeToolDef(
            "write",
            "Create or overwrite a text file in the workspace. Creates parent " ~
            "directories as needed.",
            `{"type":"object","properties":{"filePath":{"type":"string","description":"Path to the file, relative to the workspace or absolute"},"content":{"type":"string","description":"The full text to write"}},"required":["filePath","content"]}`
        ),
        grepToolDefinition(),
    ];
    defs ~= experimentalWebSearchTools(); // experimental: websearch
    defs ~= screenCaptureTools();
    defs ~= experimentalComputerUseTools(); // experimental: computer use
    defs ~= experimentalOrchestratorTools(); // experimental: orchestrator
    return replayToolDefinitions(defs);
}

/// Stable, outcome-first instructions for the coding agent. Tool-specific
/// syntax lives in each tool definition; keeping it out of this prompt avoids
/// duplicate instructions and leaves the stable prefix eligible for caching.
public string buildSystemPrompt(bool nativeOnly, string workspace,
    string platformName, string verbosity = "default")
{
    import std.datetime : Clock;
    import std.file : exists;
    import std.path : buildPath;

    import auroraopencode.systemprompt : SystemPromptContext, renderSystemPrompt;

    // Prefix caches compare the complete token sequence. A wall-clock timestamp
    // here changed on every tool round and invalidated every conversation token
    // that followed it. The local date supplies the useful temporal context but
    // stays byte-identical throughout a normal agent session.
    const localNow = Clock.currTime.toLocalTime.toISOExtString();
    const today = localNow[0 .. 10];
    const isGitRepo = exists(buildPath(workspace, ".git"));

    // The prompt is assembled from modules (see auroraopencode.systemprompt).
    // The built-in modules reproduce the previous single-function text exactly,
    // so the rendered prompt is unchanged. New awareness (rebuilds, self-hosting,
    // ...) is added by registering an extra module rather than by editing this
    // function, which keeps the core text and the stable cached prefix untouched.
    // `verbosity` stays optional: "default" (the default) renders no style
    // section, so every existing caller keeps the byte-identical stock prompt.
    SystemPromptContext ctx;
    ctx.nativeOnly = nativeOnly;
    ctx.workspace = workspace;
    ctx.platformName = platformName;
    ctx.today = today;
    ctx.isGitRepo = isGitRepo;
    ctx.verbosity = verbosity;
    return renderSystemPrompt(ctx);
}

/// Backwards-compatible alias for tests and callers that only need the tool
/// steering portion.
public string toolSteeringPrompt(bool nativeOnly)
{
    return buildSystemPrompt(nativeOnly, ".", "auto");
}

public struct ToolExecution
{
    string name;
    string output;
    bool failed;
    // Change metadata for file-mutating tools. The UI renders
    // `additions`/`deletions` as the green/red `+N -M` counters and `diff` as
    // the expandable line-numbered diff body. Empty/zero for other tools.
    int additions;
    int deletions;
    string diff;
    // Wall-clock duration of the call, measured by `executeTool`. The UI shows
    // it on the tool row (and aggregated on the action-group header) the same
    // way the file-mutating tools show their `+N -M` counters.
    long elapsedMs;
    // Image payloads are staged by the UI until every result in the current
    // tool batch has been appended, then sent in a model-visible user message.
    // Keeping them off the `tool` message preserves strict tool-call ordering.
    ChatImageAttachment[] images;
    VerificationEvidence verification;
    // Established by a known read-only command or an unchanged worktree
    // snapshot. This does not count as passing code verification.
    bool workspaceUnchanged;
    // The bounded command snapshot covers the active checkout, not a separate
    // self-host source checkout that still needs conservative invalidation.
    bool workspaceObservationOnly;
    string workspaceEffect;
    ToolState state;
}

/// A diagnostic review is read-only by construction; its refusal is a gate
/// result, not a failed execution attempt to recover from.
public enum diagnosticRefusalPrefix = "Diagnostic review is read-only. ";

public __gshared string delegate() toolStatusHandler;

private OpenCodeToolDef toolStatusDefinition()
{
    return OpenCodeToolDef("tool_status",
        "Inspect active native tools, elapsed time, workspace writer leases and queued work. " ~
        "Available while workspace tools are busy. Use this for lease timeouts; process " ~
        "only lists supervised commands. Stop the owning turn to cancel an active tool.",
        `{"type":"object","properties":{}}`);
}

/// A line-based diff between two file bodies. `unified` uses the standard
/// `@@ -old,+new @@` hunk format with up to `diffContext` unchanged lines of
/// surrounding context, so the UI can render line numbers and green/red rows.
public struct TextDiff
{
    string unified;
    int additions;
    int deletions;
}

/// Unified-diff context lines around each changed run (like `git diff -U3`).
private enum int diffContext = 3;
/// Guards against quadratic LCS on pathological inputs: when the changed
/// middle is larger than this many lines on either side we fall back to a
/// whole-block replace (all removals, then all additions).
private enum int diffLcsLimit = 1600;
/// Hard cap on emitted diff lines so a giant rewrite can never blow up the
/// message column; the remainder is summarised with a trailing marker.
private enum int diffMaxLines = 1200;

/// Split a file body into lines, dropping a single trailing empty line so a
/// final newline does not show up as a spurious unchanged line.
private string[] diffLines(string text)
{
    import std.string : splitLines;
    if (text.length == 0) return null;
    auto lines = splitLines(text);
    if (lines.length > 0 && lines[$ - 1].length == 0)
        lines = lines[0 .. $ - 1];
    return lines;
}

/// Compute a unified diff between `oldText` and `newText`. A null/empty
/// `oldText` means a newly created file (every line an addition); an empty
/// `newText` means deletion (every line a removal).
public TextDiff computeTextDiff(string oldText, string newText)
{
    import std.algorithm : max;

    auto before = diffLines(oldText);
    auto after = diffLines(newText);

    // Tagged edit script: ' ' unchanged, '-' removed, '+' added.
    string[] ops;
    ops.reserve(before.length + after.length);

    size_t prefix;
    while (prefix < before.length && prefix < after.length &&
        before[prefix] == after[prefix])
        ++prefix;
    size_t suffix;
    while (suffix < before.length - prefix && suffix < after.length - prefix &&
        before[$ - 1 - suffix] == after[$ - 1 - suffix])
        ++suffix;

    TextDiff result;
    if (prefix > 0)
    {
        foreach (line; before[0 .. prefix]) ops ~= " " ~ line;
    }

    auto midBefore = before[prefix .. $ - suffix];
    auto midAfter = after[prefix .. $ - suffix];

    void emitFallback()
    {
        foreach (line; midBefore) ops ~= "-" ~ line;
        foreach (line; midAfter) ops ~= "+" ~ line;
    }

    if (midBefore.length == 0)
    {
        foreach (line; midAfter) ops ~= "+" ~ line;
    }
    else if (midAfter.length == 0)
    {
        foreach (line; midBefore) ops ~= "-" ~ line;
    }
    else if (cast(long) midBefore.length * midAfter.length > cast(long) diffLcsLimit * diffLcsLimit)
    {
        emitFallback();
    }
    else
    {
        // Classic LCS table + backtrack.
        const n = midBefore.length;
        const m = midAfter.length;
        auto table = new int[(n + 1) * (m + 1)];
        foreach (i; 0 .. n)
            foreach (j; 0 .. m)
            {
                if (midBefore[i] == midAfter[j])
                    table[(i + 1) * (m + 1) + j + 1] = table[i * (m + 1) + j] + 1;
                else
                    table[(i + 1) * (m + 1) + j + 1] =
                        max(table[i * (m + 1) + j + 1], table[(i + 1) * (m + 1) + j]);
            }
        string[] reversed;
        size_t i = n, j = m;
        while (i > 0 || j > 0)
        {
            if (i > 0 && j > 0 && midBefore[i - 1] == midAfter[j - 1])
            {
                reversed ~= " " ~ midBefore[i - 1];
                --i; --j;
            }
            else if (j > 0 && (i == 0 || table[(i) * (m + 1) + j - 1] >= table[(i - 1) * (m + 1) + j]))
            {
                reversed ~= "+" ~ midAfter[j - 1];
                --j;
            }
            else
            {
                reversed ~= "-" ~ midBefore[i - 1];
                --i;
            }
        }
        for (size_t k = reversed.length; k > 0; --k)
            ops ~= reversed[k - 1];
    }

    if (suffix > 0)
        foreach (line; before[$ - suffix .. $]) ops ~= " " ~ line;

    foreach (op; ops)
    {
        if (op.length == 0) continue;
        if (op[0] == '+') ++result.additions;
        else if (op[0] == '-') ++result.deletions;
    }

    // Group changed runs into hunks with up to `diffContext` context lines,
    // merging runs that are close together so context is never duplicated.
    size_t[] changeIdx;
    foreach (idx, op; ops)
        if (op.length > 0 && (op[0] == '+' || op[0] == '-'))
            changeIdx ~= idx;

    auto builder = appender!string();
    size_t emitted;
    if (changeIdx.length > 0)
    {
        size_t cursor;           // next op index to consider
        size_t oldNo = 1, newNo = 1; // line numbers at `cursor`
        // Precompute old/new line number before each op index.
        auto oldAt = new size_t[ops.length + 1];
        auto newAt = new size_t[ops.length + 1];
        size_t o = 1, nw = 1;
        foreach (idx, op; ops)
        {
            oldAt[idx] = o;
            newAt[idx] = nw;
            if (op.length == 0) continue;
            if (op[0] != '+') ++o;
            if (op[0] != '-') ++nw;
        }
        oldAt[ops.length] = o;
        newAt[ops.length] = nw;

        size_t ci;
        while (ci < changeIdx.length)
        {
            // Extend the hunk to include this change and any following change
            // within 2*context lines.
            size_t last = changeIdx[ci];
            size_t next = ci + 1;
            while (next < changeIdx.length &&
                changeIdx[next] - last <= cast(size_t) (2 * diffContext + 1))
            {
                last = changeIdx[next];
                ++next;
            }
            size_t start = changeIdx[ci] >= cast(size_t) diffContext
                ? changeIdx[ci] - diffContext : 0;
            size_t end = last + diffContext + 1;
            if (end > ops.length) end = ops.length;

            size_t oldCount, newCount;
            foreach (idx; start .. end)
            {
                if (ops[idx].length == 0) continue;
                if (ops[idx][0] != '+') ++oldCount;
                if (ops[idx][0] != '-') ++newCount;
            }
            if (emitted >= diffMaxLines)
            {
                builder.put("... (diff truncated)\n");
                break;
            }
            builder.put("@@ -" ~ to!string(oldAt[start]) ~ "," ~
                to!string(oldCount) ~ " +" ~ to!string(newAt[start]) ~ "," ~
                to!string(newCount) ~ " @@\n");
            foreach (idx; start .. end)
            {
                if (emitted >= diffMaxLines)
                    break;
                builder.put(ops[idx] ~ "\n");
                ++emitted;
            }
            ci = next;
        }
    }
    result.unified = builder.data;
    return result;
}

/// Resolve a path argument against the workspace; absolute paths pass through.
public string resolveToolPath(string value, string workspace)
{
    auto path = value.strip();
    if (path.length == 0) return "";
    path = expandTilde(path);
    if (isAbsolute(path)) return buildNormalizedPath(path);
    return buildNormalizedPath(buildPath(workspace, path));
}

private ulong stablePathHash(string value)
{
    ulong hash = 1469598103934665603UL;
    foreach (ubyte b; cast(const(ubyte)[]) value)
    {
        hash ^= b;
        hash *= 1099511628211UL;
    }
    return hash;
}

private string snapshotHash(bool existsValue, bool directory,
    const(ubyte)[] bytes)
{
    if (!existsValue) return "missing";
    if (directory) return "directory";
    return to!string(stablePathHash(cast(string) bytes)) ~ ":" ~
        to!string(bytes.length);
}

private bool snapshotIsText(const(ubyte)[] bytes)
{
    if (bytes.canFind(cast(ubyte) 0)) return false;
    try
    {
        validate(cast(string) bytes);
        return true;
    }
    catch (Exception) return false;
}

private string changeWorkspaceDirectory(string workspace)
{
    ensureStateDirectory();
    const root = buildPath(opencodeStateDirectory(), "changes",
        to!string(stablePathHash(buildNormalizedPath(workspace).toLower())));
    if (!exists(root)) mkdirRecurse(root);
    const blobs = buildPath(root, "blobs");
    if (!exists(blobs)) mkdirRecurse(blobs);
    return root;
}

/// Absolute path to a workspace's append-only change journal. Exposed so the
/// optional checkpoint feature (source/auroraopencode/checkpoint.d) can record a
/// cheap append boundary. Delete with that feature.
public string changeJournalPath(string workspace)
{
    return buildPath(changeWorkspaceDirectory(workspace), "journal.jsonl");
}

public enum safetySnapshotFileLimit = 8 * 1024 * 1024;
private enum safetySnapshotTotalLimit = 16 * 1024 * 1024;
private enum safetySnapshotEntryLimit = 10_000;

private string snapshotHash(const ref FileSnapshot snapshot)
{
    return snapshot.omitted.length ? "metadata:" ~ snapshot.omitted :
        snapshotHash(snapshot.exists, snapshot.directory, snapshot.bytes);
}

private FileSnapshot snapshotFile(string path, size_t* budget = null)
{
    FileSnapshot result;
    result.path = buildNormalizedPath(path);
    result.exists = exists(result.path);
    result.directory = result.exists && isDir(result.path);
    if (result.exists && !result.directory && isFile(result.path))
    {
        const size = getSize(result.path);
        if (size > safetySnapshotFileLimit || (budget !is null && size > *budget))
            result.omitted = "content not captured (size " ~ to!string(size) ~
                ", modified " ~ to!string(timeLastModified(result.path).stdTime) ~ ")";
        else
        {
            result.bytes = cast(ubyte[]) read(result.path, safetySnapshotFileLimit + 1);
            if (result.bytes.length > safetySnapshotFileLimit || (budget !is null && result.bytes.length > *budget))
            {
                result.bytes = null;
                result.omitted = "file grew beyond the 8 MiB history limit";
            }
            else if (budget !is null) *budget -= result.bytes.length;
        }
    }
    return result;
}

private FileSnapshot[] snapshotTargets(const string[] targets,
    ToolCancellation cancellation = null, ToolOutputObserver observer = null)
{
    FileSnapshot[] result;
    size_t budget = safetySnapshotTotalLimit;
    bool[string] visited;
    auto nextReport = MonoTime.currTime;
    bool seen(string path)
    {
        return (path in visited) !is null;
    }
    void capture(string path)
    {
        if (cancellation !is null && cancellation.cancelled())
            throw new Exception("Stopped: safety history capture cancelled.");
        if (observer !is null && MonoTime.currTime >= nextReport)
        {
            observer("Preparing bounded safety history · " ~ to!string(result.length) ~ " paths\n" ~ path);
            nextReport = MonoTime.currTime + 150.msecs;
        }
        visited[path] = true;
        result ~= snapshotFile(path, &budget);
    }
    foreach (candidate; targets)
    {
        const path = buildNormalizedPath(candidate);
        if (exists(path) && isDir(path))
        {
            if (!seen(path)) capture(path);
            const root = result.length - 1;
            foreach (entry; dirEntries(path, SpanMode.depth))
            {
                if (result.length >= safetySnapshotEntryLimit)
                {
                    result[root].omitted = "folder history exceeds 10,000 paths";
                    return result;
                }
                if ((entry.isFile || entry.isDir) &&
                    !seen(buildNormalizedPath(entry.name)))
                    capture(entry.name);
            }
        }
        else if (!seen(path))
            capture(path);
    }
    return result;
}

private struct TransferPaths
{
    string[] sources;
    string[] targets;
    string error;
}

private string comparablePath(string path)
{
    auto result = buildNormalizedPath(path).replace("\\", "/");
    version (Windows) result = result.toLower();
    return result;
}

private bool pathIsInside(string child, string parent)
{
    const childKey = comparablePath(child);
    const parentKey = comparablePath(parent);
    return childKey.length > parentKey.length &&
        childKey.startsWith(parentKey) && childKey[parentKey.length] == '/';
}

/// Parse and fully resolve a copy/move request. Keeping target calculation in one
/// place makes execution and the before/after safety journal agree exactly.
private TransferPaths resolveTransferPaths(string args, string workspace,
    string operation)
{
    TransferPaths result;
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception)
    {
        result.error = operation ~ " requires a JSON object.";
        return result;
    }
    if (value.type != JSONType.object)
    {
        result.error = operation ~ " requires a JSON object.";
        return result;
    }

    void addSource(string raw)
    {
        const path = resolveToolPath(raw, workspace);
        if (path.length == 0) return;
        const key = comparablePath(path);
        foreach (existing; result.sources)
            if (comparablePath(existing) == key)
            {
                result.error = "the same source was provided more than once: " ~
                    path;
                return;
            }
        result.sources ~= path;
    }

    if (auto field = "source" in value.object)
        if (field.type == JSONType.string) addSource(field.str);
    if (auto field = "sources" in value.object)
    {
        if (field.type != JSONType.array)
            result.error = "`sources` must be an array of paths.";
        else foreach (entry; field.array)
        {
            if (entry.type != JSONType.string)
            {
                result.error = "every `sources` entry must be a path string.";
                break;
            }
            addSource(entry.str);
            if (result.error.length > 0) break;
        }
    }
    if (result.error.length > 0) return result;
    if (result.sources.length == 0)
    {
        result.error = operation ~
            " requires `source` or a non-empty `sources` array.";
        return result;
    }

    string destinationArg;
    if (auto field = "destinationFolder" in value.object)
        if (field.type == JSONType.string) destinationArg = field.str;
    if (destinationArg.strip().length == 0)
    {
        result.error = operation ~ " requires a `destinationFolder` path.";
        return result;
    }
    const destination = resolveToolPath(destinationArg, workspace);
    if (!exists(destination) || !isDir(destination))
    {
        result.error = "destination folder does not exist: " ~ destination;
        return result;
    }

    foreach (source; result.sources)
    {
        if (!exists(source))
        {
            result.error = "source not found: " ~ source;
            return result;
        }
        if (!isFile(source) && !isDir(source))
        {
            result.error = "source is not a file or directory: " ~ source;
            return result;
        }
        const target = buildNormalizedPath(buildPath(destination,
            baseName(source)));
        if (comparablePath(source) == comparablePath(target))
        {
            result.error = "source and destination are the same path: " ~ source;
            return result;
        }
        if (isDir(source) && pathIsInside(target, source))
        {
            result.error = "cannot " ~ operation ~
                " a directory inside itself: " ~ source ~
                " -> " ~ target;
            return result;
        }
        if (exists(target))
        {
            result.error = "destination already exists; nothing was " ~
                "overwritten: " ~ target;
            return result;
        }
        foreach (otherTarget; result.targets)
            if (comparablePath(otherTarget) == comparablePath(target))
            {
                result.error = "multiple sources resolve to the same " ~
                    "destination: " ~ target;
                return result;
            }
        result.targets ~= target;
    }

    foreach (index, source; result.sources)
        foreach (otherIndex, other; result.sources)
            if (index != otherIndex && pathIsInside(source, other))
            {
                result.error = "a " ~ operation ~
                    " batch cannot contain both a directory " ~
                    "and an item inside it: " ~ other ~ " and " ~ source;
                return result;
            }
    return result;
}

private struct RenamePaths
{
    string source;
    string target;
    string error;
}

private RenamePaths resolveRenamePaths(string args, string workspace)
{
    RenamePaths result;
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception)
    {
        result.error = "rename requires a JSON object.";
        return result;
    }
    if (value.type != JSONType.object)
    {
        result.error = "rename requires a JSON object.";
        return result;
    }
    string pathArg;
    string newName;
    if (auto field = "path" in value.object)
        if (field.type == JSONType.string) pathArg = field.str;
    if (auto field = "newName" in value.object)
        if (field.type == JSONType.string) newName = field.str.strip();
    if (pathArg.strip().length == 0 || newName.length == 0)
    {
        result.error = "rename requires `path` and `newName`.";
        return result;
    }
    if (newName == "." || newName == ".." || newName.indexOf('/') >= 0 ||
        newName.indexOf('\\') >= 0)
    {
        result.error = "`newName` must be a name only, without path separators.";
        return result;
    }
    result.source = resolveToolPath(pathArg, workspace);
    if (!exists(result.source) || (!isFile(result.source) && !isDir(result.source)))
    {
        result.error = "source not found: " ~ result.source;
        return result;
    }
    result.target = buildNormalizedPath(buildPath(dirName(result.source),
        newName));
    if (comparablePath(result.source) == comparablePath(result.target))
    {
        result.error = "the new name is unchanged: " ~ newName;
        return result;
    }
    if (exists(result.target))
    {
        result.error = "destination already exists; nothing was overwritten: " ~
            result.target;
        return result;
    }
    return result;
}

private string[] resolveCreateFolderPaths(string args, string workspace,
    out string error)
{
    string[] result;
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception)
    {
        error = "create_folder requires a JSON object.";
        return result;
    }
    string pathArg;
    if (value.type == JSONType.object)
        if (auto field = "path" in value.object)
            if (field.type == JSONType.string) pathArg = field.str;
    if (pathArg.strip().length == 0)
    {
        import std.conv : to;
        pathArg = "New folder";
        for (size_t suffix = 2; exists(resolveToolPath(pathArg, workspace)); ++suffix)
            pathArg = "New folder " ~ to!string(suffix);
    }
    auto cursor = resolveToolPath(pathArg, workspace);
    if (exists(cursor))
    {
        error = "folder already exists: " ~ cursor;
        return result;
    }
    while (!exists(cursor))
    {
        result ~= cursor;
        const parent = dirName(cursor);
        if (parent.length == 0 || comparablePath(parent) == comparablePath(cursor))
        {
            error = "could not find an existing parent folder for: " ~ cursor;
            return null;
        }
        cursor = parent;
    }
    if (!isDir(cursor))
    {
        error = "a parent path is not a folder: " ~ cursor;
        return null;
    }
    for (size_t left = 0, right = result.length; left < right / 2; ++left)
    {
        const other = result.length - 1 - left;
        auto swap = result[left];
        result[left] = result[other];
        result[other] = swap;
    }
    return result;
}

private string[] mutationTargetPaths(const OpenCodeToolCall call,
    string workspace)
{
    import std.string : splitLines;
    string[] result;
    void add(string value)
    {
        if (value.length == 0) return;
        const path = resolveToolPath(value, workspace);
        if (!result.canFind(path)) result ~= path;
    }
    JSONValue value;
    try value = parseJSON(call.arguments);
    catch (Exception) value = JSONValue.init;
    if (value.type != JSONType.object) return result;
    if (call.name == "archive" || call.name == "data")
    {
        if (!nativeOperationReadOnly(call.name, call.arguments))
        {
            const key = call.name == "archive" && jsonString(value, "action") == "extract" ? "destination" : "path";
            add(jsonString(value, key));
        }
    }
    else if (call.name == "write" || call.name == "edit" || call.name == "download")
    {
        if (auto field = "filePath" in value.object)
            if (field.type == JSONType.string) add(field.str);
    }
    else if (call.name == "move" || call.name == "copy")
    {
        const transfer = resolveTransferPaths(call.arguments, workspace,
            call.name);
        if (transfer.error.length == 0)
        {
            if (call.name == "move")
                foreach (path; transfer.sources) add(path);
            foreach (path; transfer.targets) add(path);
        }
    }
    else if (call.name == "rename")
    {
        const paths = resolveRenamePaths(call.arguments, workspace);
        if (paths.error.length == 0)
        {
            add(paths.source);
            add(paths.target);
        }
    }
    else if (call.name == "create_folder")
    {
        string error;
        foreach (path; resolveCreateFolderPaths(call.arguments, workspace,
            error)) add(path);
    }
    else if (call.name == "remove")
    {
        foreach (key; ["path", "filePath"])
            if (auto field = key in value.object)
                if (field.type == JSONType.string && field.str.length > 0)
                {
                    add(field.str);
                    break;
                }
    }
    else if (call.name == "apply_patch")
    {
        string patch;
        foreach (key; ["patch", "input", "text"])
            if (auto field = key in value.object)
                if (field.type == JSONType.string && field.str.length > 0)
                {
                    patch = field.str;
                    break;
                }
        foreach (line; patch.splitLines())
        {
            const text = line.strip();
            foreach (prefix; ["*** Add File:", "*** Update File:",
                "*** Delete File:", "*** Move to:"])
                if (text.length >= prefix.length &&
                    text[0 .. prefix.length] == prefix)
                    add(text[prefix.length .. $].strip());
        }
    }
    return result;
}

private JSONValue changeRecordToJson(const ref ChangeRecord record)
{
    JSONValue root;
    root["id"] = record.id;
    root["transactionId"] = record.transactionId;
    root["conversationId"] = record.conversationId;
    root["turnId"] = record.turnId;
    root["toolCallId"] = record.toolCallId;
    root["toolName"] = record.toolName;
    root["workspace"] = record.workspace;
    root["path"] = record.path;
    root["changeKind"] = record.changeKind;
    root["timestamp"] = record.timestamp;
    root["beforeExists"] = record.beforeExists;
    root["afterExists"] = record.afterExists;
    root["beforeDirectory"] = record.beforeDirectory;
    root["afterDirectory"] = record.afterDirectory;
    root["beforeHash"] = record.beforeHash;
    root["afterHash"] = record.afterHash;
    root["beforeBlob"] = record.beforeBlob;
    root["afterBlob"] = record.afterBlob;
    root["additions"] = record.additions;
    root["deletions"] = record.deletions;
    if (record.restoreUnavailable.length) root["restoreUnavailable"] = record.restoreUnavailable;
    if (record.revertOf.length > 0) root["revertOf"] = record.revertOf;
    return root;
}

private string jsonString(ref const JSONValue root, string key)
{
    if (root.type == JSONType.object)
        if (auto field = key in root.object)
            if (field.type == JSONType.string) return field.str;
    return "";
}

private bool jsonBool(ref const JSONValue root, string key)
{
    if (root.type == JSONType.object)
        if (auto field = key in root.object)
            return field.type == JSONType.true_;
    return false;
}

private int jsonInt(ref const JSONValue root, string key)
{
    if (root.type == JSONType.object)
        if (auto field = key in root.object)
            if (field.type == JSONType.integer) return cast(int) field.integer;
    return 0;
}

private ChangeRecord changeRecordFromJson(ref const JSONValue root)
{
    ChangeRecord record;
    record.id = jsonString(root, "id");
    record.transactionId = jsonString(root, "transactionId");
    record.conversationId = jsonString(root, "conversationId");
    record.turnId = jsonString(root, "turnId");
    record.toolCallId = jsonString(root, "toolCallId");
    record.toolName = jsonString(root, "toolName");
    record.workspace = jsonString(root, "workspace");
    record.path = jsonString(root, "path");
    record.changeKind = jsonString(root, "changeKind");
    record.timestamp = jsonString(root, "timestamp");
    record.beforeExists = jsonBool(root, "beforeExists");
    record.afterExists = jsonBool(root, "afterExists");
    record.beforeDirectory = jsonBool(root, "beforeDirectory");
    record.afterDirectory = jsonBool(root, "afterDirectory");
    record.beforeHash = jsonString(root, "beforeHash");
    record.afterHash = jsonString(root, "afterHash");
    record.beforeBlob = jsonString(root, "beforeBlob");
    record.afterBlob = jsonString(root, "afterBlob");
    record.additions = jsonInt(root, "additions");
    record.deletions = jsonInt(root, "deletions");
    record.restoreUnavailable = jsonString(root, "restoreUnavailable");
    foreach (blob; [record.beforeBlob, record.afterBlob])
        if (blob.length && exists(blob) && getSize(blob) > safetySnapshotFileLimit)
            record.restoreUnavailable = "Legacy snapshot exceeds the safe history limit; automatic restore is unavailable for this path.";
    record.revertOf = jsonString(root, "revertOf");
    return record;
}

private void appendChangeRecord(const ref ChangeRecord record)
{
    auto file = File(buildPath(changeWorkspaceDirectory(record.workspace),
        "journal.jsonl"), "a");
    scope (exit) file.close();
    file.writeln(changeRecordToJson(record).toString());
    file.flush();
}

public ChangeRecord[] listChangeRecords(string workspace)
{
    import std.string : splitLines;
    synchronized (_changeJournalMutex)
    {
        const path = buildPath(changeWorkspaceDirectory(workspace),
            "journal.jsonl");
        if (!exists(path)) return [];
        ChangeRecord[] records;
        foreach (line; readText(path).splitLines())
        {
            if (line.strip().length == 0) continue;
            try
            {
                auto root = parseJSON(line);
                auto record = changeRecordFromJson(root);
                if (record.id.length > 0) records ~= record;
            }
            catch (Exception) {}
        }
        return records;
    }
}

private string changeTransactionKey(const ref ChangeRecord record)
{
    return record.transactionId.length ? record.transactionId
        : ("!" ~ record.id);
}

private bool changeRecordTimestampBefore(const ref ChangeRecord record,
    long cutoffUnix)
{
    if (record.timestamp.length == 0) return false;
    try
    {
        import std.datetime.systime : SysTime;
        return SysTime.fromISOExtString(record.timestamp).toUnixTime() <
            cutoffUnix;
    }
    catch (Exception) return false;
}

private ulong changeBlobFileBytes(string path)
{
    if (path.length == 0) return 0;
    try
    {
        if (exists(path) && isFile(path)) return cast(ulong) getSize(path);
    }
    catch (Exception) {}
    return 0;
}

private ulong changeRecordBlobBytes(const ref ChangeRecord record)
{
    return changeBlobFileBytes(record.beforeBlob) +
        changeBlobFileBytes(record.afterBlob);
}

/// Remove a prefix of one workspace's mutation history. Caller holds
/// `_changeJournalMutex`. Only a complete-line suffix is kept, and checkpoints
/// are notified of the removed byte prefix after the caller releases the lock.
private void pruneOneChangeWorkspace(string directory, long cutoffUnix,
    size_t maxRecords, ulong maxBlobBytes, ref ChangeHistoryPruneResult result,
    out string prunedWorkspace, out ulong removedPrefixBytes,
    out bool historyCleared)
{
    prunedWorkspace = "";
    removedPrefixBytes = 0;
    historyCleared = false;
    const journalPath = buildPath(directory, "journal.jsonl");
    if (!exists(journalPath) || !isFile(journalPath)) return;
    string text;
    try text = readText(journalPath);
    catch (Exception) return;

    ChangeRecord[] records;
    size_t[] starts;
    size_t start = 0;
    while (start < text.length)
    {
        size_t end = start;
        while (end < text.length && text[end] != '\n') ++end;
        if (end < text.length) ++end;
        const trimmed = text[start .. end].strip();
        if (trimmed.length > 0)
        {
            try
            {
                auto root = parseJSON(trimmed);
                auto record = changeRecordFromJson(root);
                if (record.id.length > 0)
                {
                    records ~= record;
                    starts ~= start;
                }
            }
            catch (Exception) {}
        }
        start = end;
    }
    if (records.length == 0) return;
    const workspace = records[0].workspace;
    if (workspace.length == 0) return;

    size_t firstKept = 0;
    while (firstKept < records.length &&
        changeRecordTimestampBefore(records[firstKept], cutoffUnix))
        ++firstKept;
    if (firstKept < records.length)
    {
        if (records.length - firstKept > maxRecords)
            firstKept = records.length - maxRecords;
        // Never slice through a transaction: the Changes view restores a
        // multi-file edit as one atomic undo unit.
        if (firstKept > 0)
        {
            const priorTxn = changeTransactionKey(records[firstKept - 1]);
            while (firstKept < records.length &&
                changeTransactionKey(records[firstKept]) == priorTxn)
                ++firstKept;
            if (firstKept >= records.length)
            {
                const lastTxn = changeTransactionKey(records[$ - 1]);
                firstKept = records.length - 1;
                while (firstKept > 0 &&
                    changeTransactionKey(records[firstKept - 1]) == lastTxn)
                    --firstKept;
            }
        }
        // Bound the retained snapshots by bytes, walking transactions from the
        // newest backwards and always keeping the newest transaction whole.
        if (maxBlobBytes > 0 && firstKept < records.length)
        {
            ulong keptBytes = 0;
            size_t byBytes = records.length;
            size_t cursor = records.length;
            while (cursor > firstKept)
            {
                const txn = changeTransactionKey(records[cursor - 1]);
                size_t txnStart = cursor - 1;
                while (txnStart > firstKept &&
                    changeTransactionKey(records[txnStart - 1]) == txn)
                    --txnStart;
                ulong txnBytes = 0;
                foreach (i; txnStart .. cursor)
                    txnBytes += changeRecordBlobBytes(records[i]);
                if (byBytes < records.length &&
                    keptBytes + txnBytes > maxBlobBytes) break;
                keptBytes += txnBytes;
                byBytes = txnStart;
                cursor = txnStart;
            }
            if (byBytes > firstKept) firstKept = byBytes;
        }
    }

    if (firstKept >= records.length)
    {
        historyCleared = true;
        removedPrefixBytes = text.length;
        collectException(remove(journalPath));
        collectException(remove(journalPath ~ ".bak"));
    }
    else if (firstKept > 0)
    {
        const cut = starts[firstKept];
        removedPrefixBytes = cut;
        try writeFileAtomically(journalPath, text[cut .. $]);
        catch (Exception) return;
        collectException(remove(journalPath ~ ".bak"));
    }
    else return;

    result.removedRecords += firstKept;
    result.removedBytes += removedPrefixBytes;
    result.keptRecords += records.length - firstKept;
    ++result.workspacesPruned;
    prunedWorkspace = workspace;

    bool[string] neededBlobs;
    if (!historyCleared)
        foreach (i; firstKept .. records.length)
        {
            if (records[i].beforeBlob.length)
                neededBlobs[baseName(records[i].beforeBlob)] = true;
            if (records[i].afterBlob.length)
                neededBlobs[baseName(records[i].afterBlob)] = true;
        }
    const blobsDir = buildPath(directory, "blobs");
    if (exists(blobsDir) && isDir(blobsDir))
    {
        foreach (entry; dirEntries(blobsDir, SpanMode.shallow))
        {
            if (!entry.isFile) continue;
            if (baseName(entry.name) in neededBlobs) continue;
            ulong size;
            try size = cast(ulong) getSize(entry.name);
            catch (Exception) {}
            try
            {
                remove(entry.name);
                result.removedBytes += size;
                ++result.removedBlobs;
            }
            catch (Exception) {}
        }
        collectException(rmdir(blobsDir));
    }
    if (historyCleared)
        // rmdir succeeds only if no unresolved pending intent remains.
        collectException(rmdir(directory));
}

/// Bound generated mutation history. This removes only an old prefix of each
/// workspace journal (never pending mutation intents) and deletes snapshot
/// blobs no remaining record references. Checkpoints are rebased or expired
/// through `changeHistoryPrunedHandler`.
public ChangeHistoryPruneResult pruneStaleChangeHistory(long nowUnix = 0,
    long retentionSeconds = changeHistoryRetentionSeconds,
    size_t maxRecords = changeHistoryMaxRecords,
    ulong maxBlobBytes = changeHistoryMaxBlobBytes)
{
    ChangeHistoryPruneResult result;
    ensureStateDirectory();
    const root = buildPath(opencodeStateDirectory(), "changes");
    if (!exists(root) || !isDir(root)) return result;
    if (nowUnix <= 0) nowUnix = Clock.currTime.toUnixTime();
    const cutoffUnix = nowUnix - retentionSeconds;
    foreach (entry; dirEntries(root, SpanMode.shallow))
    {
        if (!entry.isDir) continue;
        string workspace;
        ulong removedPrefixBytes;
        bool historyCleared;
        synchronized (_changeJournalMutex)
            pruneOneChangeWorkspace(entry.name, cutoffUnix, maxRecords,
                maxBlobBytes, result, workspace, removedPrefixBytes,
                historyCleared);
        if (workspace.length && (removedPrefixBytes > 0 || historyCleared) &&
            changeHistoryPrunedHandler !is null)
            try
            {
                changeHistoryPrunedHandler(workspace, removedPrefixBytes,
                    historyCleared);
            }
            catch (Throwable) {}
    }
    return result;
}

private void writeSnapshotBlob(string path, const(ubyte)[] bytes)
{
    auto file = File(path, "wb");
    scope (exit) file.close();
    file.rawWrite(bytes);
    file.flush();
}

/// Persist the before-images before touching a native mutation's targets.
/// A surviving manifest means physical completion is uncertain; it is never
/// interpreted as permission to replay or undo the operation automatically.
private string persistNativeMutationIntent(const OpenCodeToolCall call,
    string workspace, const ChangeContext context, const FileSnapshot[] before)
{
    synchronized (_changeJournalMutex)
    {
        const directory = buildPath(changeWorkspaceDirectory(workspace), "pending");
        mkdirRecurse(directory);
        const identity = to!string(Clock.currTime.stdTime) ~ "-" ~ to!string(++_changeSequence);
        JSONValue intent;
        intent["id"] = identity;
        intent["conversationId"] = context.conversationId;
        intent["turnId"] = context.turnId;
        intent["toolCallId"] = call.id;
        intent["toolName"] = call.name;
        intent["workspace"] = buildNormalizedPath(workspace);
        intent["arguments"] = call.arguments;
        JSONValue files = JSONValue(string[].init);
        foreach (index, item; before)
        {
            JSONValue file;
            file["path"] = item.path;
            file["exists"] = item.exists;
            file["directory"] = item.directory;
            file["hash"] = snapshotHash(item);
            if (item.omitted.length) file["restoreUnavailable"] = item.omitted;
            if (item.exists && !item.directory && !item.omitted.length)
            {
                const blob = buildPath(directory, identity ~ "-" ~ to!string(index) ~ ".before");
                writeSnapshotBlob(blob, item.bytes);
                file["blob"] = blob;
            }
            files.array ~= file;
        }
        intent["before"] = files;
        const path = buildPath(directory, identity ~ ".json");
        const temporary = path ~ ".tmp";
        auto file = File(temporary, "wb");
        file.write(intent.toString());
        file.flush();
        file.close();
        rename(temporary, path);
        return path;
    }
}

private void retireNativeMutationIntent(string path)
{
    const intent = parseJSON(readText(path));
    // The completed change journal owns its own before/after blobs now.
    remove(path);
    if (auto files = "before" in intent.object)
        foreach (file; files.array)
            if (auto blob = "blob" in file.object)
                if (dirName(blob.str) == dirName(path) && exists(blob.str))
                    remove(blob.str);
}

public JSONValue[] pendingNativeMutationIntents(string workspace)
{
    synchronized (_changeJournalMutex)
    {
        const directory = buildPath(changeWorkspaceDirectory(workspace), "pending");
        if (!exists(directory)) return null;
        JSONValue[] result;
        foreach (entry; dirEntries(directory, "*.json", SpanMode.shallow))
            if (entry.isFile)
                try result ~= parseJSON(readText(entry.name));
                catch (Exception) {}
        return result;
    }
}

/// The same preparation boundary exposed to crash-injection fixtures.
public string prepareNativeMutationIntentForTesting(const OpenCodeToolCall call,
    string workspace, const ChangeContext context)
{
    return persistNativeMutationIntent(call, workspace, context,
        snapshotTargets(mutationTargetPaths(call, workspace)));
}

private void recordMutation(const OpenCodeToolCall call, string workspace,
    const ChangeContext context, const FileSnapshot[] before,
    const FileSnapshot[] after, string transactionId,
    string[] revertIds = null)
{
    FileSnapshot[string] oldByPath;
    FileSnapshot[string] newByPath;
    string[] paths;
    foreach (item; before)
    {
        oldByPath[item.path] = FileSnapshot(item.path, item.exists,
            item.directory, item.bytes.dup, item.omitted);
        if (!paths.canFind(item.path)) paths ~= item.path;
    }
    foreach (item; after)
    {
        newByPath[item.path] = FileSnapshot(item.path, item.exists,
            item.directory, item.bytes.dup, item.omitted);
        if (!paths.canFind(item.path)) paths ~= item.path;
    }
    synchronized (_changeJournalMutex)
    {
        foreach (index, path; paths)
        {
            auto oldState = path in oldByPath ? oldByPath[path] :
                FileSnapshot(path, false, false, null);
            auto newState = path in newByPath ? newByPath[path] :
                FileSnapshot(path, false, false, null);
            if (oldState.exists == newState.exists &&
                oldState.directory == newState.directory &&
                oldState.bytes == newState.bytes && oldState.omitted == newState.omitted) continue;
            const id = to!string(Clock.currTime.stdTime) ~ "-" ~
                to!string(++_changeSequence);
            const root = changeWorkspaceDirectory(workspace);
            ChangeRecord record;
            record.id = id;
            record.transactionId = transactionId;
            record.conversationId = context.conversationId;
            record.turnId = context.turnId;
            record.toolCallId = call.id;
            record.toolName = call.name;
            record.workspace = buildNormalizedPath(workspace);
            record.path = path;
            record.changeKind = !oldState.exists ? "Created" :
                (!newState.exists ? "Deleted" : "Modified");
            record.timestamp = Clock.currTime.toLocalTime.toISOExtString();
            record.beforeExists = oldState.exists;
            record.afterExists = newState.exists;
            record.beforeDirectory = oldState.directory;
            record.afterDirectory = newState.directory;
            record.beforeHash = snapshotHash(oldState);
            record.afterHash = snapshotHash(newState);
            if (oldState.omitted.length || newState.omitted.length)
                record.restoreUnavailable = "Automatic restore unavailable: " ~
                    (oldState.omitted.length ? oldState.omitted : newState.omitted) ~
                    ". History stores at most 8 MiB per file and 16 MiB per operation.";
            if (oldState.exists && !oldState.directory && !oldState.omitted.length)
            {
                record.beforeBlob = buildPath(root, "blobs", id ~ ".before");
                writeSnapshotBlob(record.beforeBlob, oldState.bytes);
            }
            if (newState.exists && !newState.directory && !newState.omitted.length)
            {
                record.afterBlob = buildPath(root, "blobs", id ~ ".after");
                writeSnapshotBlob(record.afterBlob, newState.bytes);
            }
            if (!record.restoreUnavailable.length && !oldState.directory && !newState.directory &&
                snapshotIsText(oldState.bytes) &&
                snapshotIsText(newState.bytes))
            {
                auto diff = computeTextDiff(cast(string) oldState.bytes,
                    cast(string) newState.bytes);
                record.additions = diff.additions;
                record.deletions = diff.deletions;
            }
            if (index < revertIds.length) record.revertOf = revertIds[index];
            appendChangeRecord(record);
        }
    }
}

private int maxOutputLines = 400;
private int maxOutputBytes = 40_000;
private __gshared Mutex _toolOutputMutex;
private __gshared ulong _toolOutputSequence;

/// Decode raw bytes as UTF-8 when they are valid UTF-8, otherwise map each
/// byte to its own code point and UTF-8 encode it. Console tools on Windows
/// may emit the OEM codepage (invalid UTF-8) while modern tools emit UTF-8;
/// this keeps both readable and always returns valid UTF-8, so the text is
/// safe to persist into a JSON session file.
private string decodeBytesLenient(const(ubyte)[] bytes)
{
    if (bytes.length == 0) return "";
    try
    {
        import std.utf : validate;
        validate(cast(string) bytes);
        return cast(string) bytes.dup;
    }
    catch (Exception) {}
    auto chars = new dchar[](bytes.length);
    foreach (index; 0 .. bytes.length)
        chars[index] = cast(dchar) bytes[index];
    return toUTF8(chars);
}

/// Length of the longest prefix of `bytes` that does not end in the middle of
/// a UTF-8 sequence, so a byte-capped read/truncation never splits a multi-byte
/// character (which would yield invalid UTF-8). Returns 0 for empty input.
private size_t utf8SafeCut(const(ubyte)[] bytes)
{
    size_t index = bytes.length;
    while (index > 0 && (bytes[index - 1] & 0xC0) == 0x80)
        --index;
    if (index == 0) return 0;
    const lead = bytes[index - 1];
    const size_t need = lead < 0x80 ? 1
        : (lead & 0xE0) == 0xC0 ? 2
        : (lead & 0xF0) == 0xE0 ? 3
        : (lead & 0xF8) == 0xF0 ? 4
        : 1;
    if (index - 1 + need <= bytes.length) return bytes.length;
    return index - 1;
}

private string truncateOutputPreview(string text)
{
    if (text.length <= maxOutputBytes) return text;
    const safe = utf8SafeCut(cast(const(ubyte)[]) text[0 .. maxOutputBytes]);
    return text[0 .. safe] ~ "\n…(output truncated)";
}

private string saveToolOutput(string text, string sourcePath = "")
{
    string savedPath;
    try
    {
        synchronized (_toolOutputMutex)
        {
            ensureStateDirectory();
            const outputDir = buildPath(opencodeStateDirectory(),
                "tool-output");
            mkdirRecurse(outputDir);
            savedPath = buildPath(outputDir,
                to!string(Clock.currTime.stdTime) ~ "-" ~
                to!string(++_toolOutputSequence) ~ ".txt");
            if (sourcePath.length > 0) fileCopy(sourcePath, savedPath);
            else write(savedPath, text);

            // Keep references useful without allowing unattended agent runs to
            // grow this cache forever. Lexicographic order matches creation
            // order because every name begins with the fixed-width stdTime.
            string[] stored;
            foreach (entry; dirEntries(outputDir, SpanMode.shallow))
                if (entry.isFile && extension(entry.name) == ".txt")
                    stored ~= entry.name;
            stored.sort();
            while (stored.length > 100)
            {
                collectException(remove(stored[0]));
                stored = stored[1 .. $];
            }
        }
    }
    catch (Exception) savedPath = "";

    return savedPath;
}

private string toolOutputReference(string savedPath)
{
    if (savedPath.length == 0) return "";
    return "\nFull output saved to: " ~ savedPath.replace("\\", "/") ~
        "\nUse `read` with this path and `offset`/`limit` to page it.";
}

private string truncateOutput(string text)
{
    if (text.length <= maxOutputBytes) return text;
    const savedPath = saveToolOutput(text);

    auto result = truncateOutputPreview(text);
    if (savedPath.length > 0)
    {
        result ~= toolOutputReference(savedPath);
    }
    return result;
}

/// Read at most `cap` bytes from a file and decode them leniently. Avoids
/// materialising an arbitrarily large file just to show its first screenful.
private string readFileCapped(string path, size_t cap)
{
    auto file = File(path, "rb");
    scope (exit) collectException(file.close());
    auto buffer = new ubyte[cap];
    size_t total;
    while (total < buffer.length)
    {
        const got = file.rawRead(buffer[total .. $]).length;
        if (got == 0) break;
        total += got;
    }
    return decodeBytesLenient(buffer[0 .. total]);
}

/// Resolve the requested shell to the argv the platform should invoke.
/// Returns the full argument list (binary + flags + command). `auto` picks
/// the platform default.
private string[] shellCommand(string shell, string command)
{
    version (Windows)
    {
        switch (shell)
        {
            case "powershell":
                return ["powershell.exe", "-NoLogo", "-NoProfile",
                    "-NonInteractive", "-Command", command];
            case "pwsh":
                return ["pwsh", "-NoLogo", "-NoProfile",
                    "-NonInteractive", "-Command", command];
            case "bash":
                return ["bash", "-lc", command];
            case "cmd":
            default:
                return ["cmd.exe", "/d", "/s", "/c", command];
        }
    }
    else
        return ["/bin/bash", "-lc", command];
}

/// Parse the shared tool arguments object. Returns false when the payload is
/// not an object.
private bool parseToolArgs(string args, ref string command,
    ref string shell, ref string workdir, ref int timeoutMs,
    ref string[] argv, ref bool background)
{
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;
    if (value.type != JSONType.object) return false;
    if (auto field = "command" in value.object)
        if (field.type == JSONType.string)
            command = field.str;
    if (auto field = "shell" in value.object)
        if (field.type == JSONType.string)
            shell = field.str;
    if (auto field = "workdir" in value.object)
        if (field.type == JSONType.string)
            workdir = field.str;
    if (auto field = "timeout" in value.object)
        if (field.type == JSONType.integer)
            timeoutMs = cast(int) field.integer;
    if (auto field = "background" in value.object)
        background = field.type == JSONType.true_;
    if (auto field = "args" in value.object)
    {
        if (field.type == JSONType.array)
        {
            foreach (entry; field.array)
            {
                if (entry.type == JSONType.string)
                    argv ~= entry.str;
            }
        }
    }
    return true;
}

private ToolExecution runBash(string args, string workspace,
    ToolCancellation cancellation = null, ToolOutputObserver observer = null)
{
    string command;
    string shell = "auto";
    string workdir;
    int timeoutMs = 3_600_000;
    string[] argvExtra;
    bool background;
    if (!parseToolArgs(args, command, shell, workdir, timeoutMs, argvExtra,
        background))
        return ToolExecution("bash",
            "Error: bash requires a JSON object payload.", true);
    if (command.length == 0)
        return ToolExecution("bash",
            "Error: bash requires a non-empty `command` argument.", true);
    if (timeoutMs <= 0)
        timeoutMs = 3_600_000;

    if (shell == "auto")
        shell = defaultShellName();
    auto argv = shellCommand(shell, command);
    const resolvedWorkdir = workdir.length > 0
        ? resolveToolPath(workdir, workspace) : workspace;

    if (background)
        return startBackgroundProcess(argv, resolvedWorkdir, timeoutMs, "bash");
    auto result = runProcess(argv, resolvedWorkdir, timeoutMs, "bash",
        cancellation, observer);
    return ToolExecution("bash", truncateOutput(result[0]), result[1]);
}

/// The D-native `run` tool: execute a program directly with an argument list,
/// never through a shell. This is the cross-platform replacement for the
/// bash/cmd/powershell tool: the model names the program and its arguments,
/// and the app spawns it directly, so no shell syntax or quoting is involved.
private ToolExecution runProgramTool(string args, string workspace,
    ToolCancellation cancellation = null, ToolOutputObserver observer = null,
    bool verificationForeground = false)
{
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;
    string program;
    string workdir;
    int timeoutMs = 3_600_000;
    bool background;
    string[] argv;
    if (value.type == JSONType.object)
    {
        if (auto field = "program" in value.object)
            if (field.type == JSONType.string)
                program = field.str;
        if (auto field = "workdir" in value.object)
            if (field.type == JSONType.string)
                workdir = field.str;
        if (auto field = "timeout" in value.object)
            if (field.type == JSONType.integer)
                timeoutMs = cast(int) field.integer;
        if (auto field = "background" in value.object)
            background = field.type == JSONType.true_;
        if (auto field = "args" in value.object)
        {
            if (field.type == JSONType.array)
            {
                foreach (entry; field.array)
                {
                    if (entry.type == JSONType.string)
                        argv ~= entry.str;
                }
            }
        }
    }
    if (program.length == 0)
        return ToolExecution("run",
            "Error: run requires a non-empty `program` argument.", true);
    if (timeoutMs <= 0)
        timeoutMs = 3_600_000;

    // spawnProcess resolves bare names against PATH, but not against the
    // requested workdir. Resolve local executables there so a just-built
    // program works with either `app.exe` or `.\app.exe` on Windows.
    const resolvedWorkdir = workdir.length > 0
        ? resolveToolPath(workdir, workspace) : workspace;

    // Working on Aurora OpenCode itself: a direct `dub build`/`dub run` is the
    // wrong way to apply a source change. The running image is locked, so DUB
    // cannot replace it - the command either fails or rewrites the executable
    // while the old build keeps running, and the edit never goes live. The
    // agent then repeats the build, which is the "keeps recompiling the .exe
    // instead of triggering a rebuild" loop. When this app can rebuild itself
    // and the target is Aurora's own package, refuse and point at `rebuild`.
    if (rebuildRequestHandler !is null &&
        (isAuroraProject(workspace) || isAuroraProject(resolvedWorkdir)))
    {
        const dubName = toLower(baseName(program));
        if (dubName == "dub" || dubName == "dub.exe")
            foreach (arg; argv)
            {
                const verb = toLower(strip(arg));
                if (verb == "build" || verb == "run")
                    return ToolExecution("run",
                        "Refusing to run `dub " ~ verb ~ "`: that recompiles " ~
                        "Aurora OpenCode's executable directly, which does not " ~
                        "apply the change to the running app. Use the " ~
                        "`rebuild` tool - it deploys the source change and " ~
                        "relaunches the app. Use `dub test` (or another " ~
                        "target with a separate output) for verification.",
                        true);
            }
    }

    auto fullArgv = [program] ~ argv;
    if (!isAbsolute(program))
    {
        const hasSeparator = program.indexOf('/') >= 0 ||
            program.indexOf('\\') >= 0;
        version (Windows)
            const localName = extension(program).toLower() == ".exe";
        else
            const localName = false;
        if (hasSeparator || localName)
        {
            const localPath = buildNormalizedPath(buildPath(
                resolvedWorkdir, program));
            if (exists(localPath) && isFile(localPath))
                fullArgv[0] = localPath;
        }
    }

    version (Windows)
    {
        // GUI launches may inherit a PATH without Git even though sync already
        // knows an installed/private copy. Preserve explicit and local paths;
        // discovery is read-only and never installs or downloads a tool.
        if (fullArgv[0] == program &&
            (program.toLower() == "git" || program.toLower() == "git.exe"))
        {
            import auroraopencode.developerworkflow : findDeveloperTool;
            try
            {
                const found = findDeveloperTool("git", opencodeStateDirectory());
                if (found.length && isAbsolute(found) && isFile(found))
                    fullArgv[0] = found;
            }
            catch (Exception) {} // Let the normal spawn error describe absence.
        }
    }

    if (background)
    {
        // Relaunching the same command must not leave the previous copy running
        // behind the new one: a stale window nobody looks at is worse than none.
        // The stale instance is stopped first, so its window closes before the
        // new one opens, and the launch reports what it replaced. `allowMultiple`
        // keeps the old copy for the cases where two are genuinely wanted.
        bool allowMultiple;
        bool stopWithApp;
        if (value.type == JSONType.object)
        {
            if (auto field = "allowMultiple" in value.object)
                allowMultiple = field.type == JSONType.true_;
            if (auto field = "stopWithApp" in value.object)
                stopWithApp = field.type == JSONType.true_;
        }
        string[] replaced;
        if (!allowMultiple)
        {
            const launchProgram = resolveToolPath(fullArgv[0], resolvedWorkdir);
            // Identical program *and* command line: a relaunch of the same thing.
            // Two different commands of one program (two servers, two pings to
            // different hosts) are distinct work and are never touched.
            const launchCommand = displayCommand(fullArgv);
            foreach (info; listSupervisedProcesses())
                if (info.running && info.program.length > 0 &&
                    toLower(info.program) == toLower(launchProgram) &&
                    info.command == launchCommand)
                {
                    // Process-only: a launcher's already-running children (a
                    // live server) are never stopped by a replace.
                    replaceSupervisedProcess(info.id);
                    waitForSupervisedProcessStop(info.id, 3_000);
                    replaced ~= info.id;
                }
        }
        auto launch = startBackgroundProcess(fullArgv, resolvedWorkdir, timeoutMs,
            "run", stopWithApp);
        if (replaced.length && !launch.failed)
        {
            auto ids = "";
            foreach (index, id; replaced)
                ids ~= (index == 0 ? "" : ", ") ~ id;
            launch.output ~= "\nReplaced the stale copy" ~
                (replaced.length == 1 ? "" : "s") ~ ": " ~ ids ~
                " (its window is closed).";
        }
        return launch;
    }
    size_t gitCommandAt;
    const effect = workspaceCommandEffect(program, argv, gitCommandAt);
    const check = verificationCheck(program, argv);
    string[] gitPrefix;
    string repositoryRoot, beforeFiles;
    if (effect == WorkspaceCommandEffect.repositoryMetadata)
    {
        gitPrefix = fullArgv[0 .. gitCommandAt + 1];
        const root = runProcess(gitPrefix ~ ["rev-parse", "--show-toplevel"],
            resolvedWorkdir, 5000, "repository snapshot", cancellation);
        if (!root[1])
        {
            repositoryRoot = root[0].strip();
            beforeFiles = repositoryFilesFingerprint(gitPrefix, repositoryRoot, resolvedWorkdir, cancellation);
        }
    }
    // An ordinary foreground executable is not necessarily a mutation. Only a
    // complete bounded observation may preserve existing verification; this
    // never certifies the command itself as a checker. The scheduler keeps a
    // separate developer checkout conservative when this observation is local.
    import auroraopencode.workspacefingerprint : workspaceFingerprint;
    string observedRoot, beforeWorkspace, afterWorkspace;
    const acceptanceCheck = check == "python acceptance tests";
    import auroraopencode.verification : acceptanceCheckScript;
    import auroraopencode.checkout : checkoutOwnsPath;
    const checkerPath = acceptanceCheck ? resolveToolPath(acceptanceCheckScript(program, argv), resolvedWorkdir) : "";
    const localAcceptance = acceptanceCheck && exists(checkerPath) && isFile(checkerPath) &&
        checkoutOwnsPath(workspace, checkerPath) && checkoutIdentity(resolvedWorkdir) == checkoutIdentity(workspace);
    if (effect == WorkspaceCommandEffect.unknown && (check.length == 0 || acceptanceCheck))
    {
        observedRoot = checkoutIdentity(workspace);
        beforeWorkspace = workspaceFingerprint(observedRoot,
            cancellation is null ? null : &cancellation.cancelled);
    }
    int exitCode = int.min;
    auto result = Tuple!(string, bool)("", false);
    JSONValue[] attempts;
    size_t attemptCount;
    const checkStarted = MonoTime.currTime;
    const checkDeadline = checkStarted + timeoutMs.msecs;
    bool acceptanceUnchanged;
    bool executed;
    while (true)
    {
        const remaining = (checkDeadline - MonoTime.currTime).total!"msecs";
        if (remaining <= 0) break;
        result = runProcess(fullArgv, resolvedWorkdir, cast(int)remaining, verificationForeground ? "verify" : "run",
            cancellation, observer, &exitCode);
        executed = true;
        if (!acceptanceCheck) break;
        if (localAcceptance && beforeWorkspace.length)
            afterWorkspace = workspaceFingerprint(observedRoot, cancellation is null ? null : &cancellation.cancelled);
        acceptanceUnchanged = localAcceptance && beforeWorkspace.length && afterWorkspace.length &&
            beforeWorkspace == afterWorkspace;
        JSONValue attempt;
        attempt["command"] = value;
        attempt["output"] = truncateOutput(result[0]);
        attempt["exitCode"] = exitCode;
        attempt["passed"] = !result[1] && exitCode == 0;
        attempt["attempt"] = cast(long)++attemptCount;
        // Keep the first failure and terminal result. Every intervening retry
        // is logged; payload retention does not grow with the retry duration.
        if (attempts.length < 2) attempts ~= attempt;
        else attempts[1] = attempt;
        const lower = result[0].toLower;
        const temporary = exitCode == 75 && (lower.indexOf("temporary") >= 0 || lower.indexOf("transient") >= 0) &&
            (lower.indexOf("retry") >= 0 || lower.indexOf("try again") >= 0) &&
            lower.indexOf("assertionerror") < 0 && lower.indexOf("fail:") < 0;
        if (!acceptanceCheck || !acceptanceUnchanged || !temporary ||
            checkoutIdentity(resolvedWorkdir) != checkoutIdentity(workspace) ||
            (cancellation !is null && cancellation.cancelled())) break;
        import auroraopencode.lifecyclediagnostics : logAgentLifecycle;
        JSONValue diagnostic;
        diagnostic["tool"] = "run"; diagnostic["attempt"] = cast(long)attemptCount;
        diagnostic["cause"] = "exit75"; diagnostic["failed"] = true;
        diagnostic["elapsedMs"] = (MonoTime.currTime - checkStarted).total!"msecs";
        diagnostic["errorCategory"] = "temporary_checker_failure";
        collectException(logAgentLifecycle("", 0, "checker-temporary-retry", diagnostic));
        const delay = (checkDeadline - MonoTime.currTime).total!"msecs";
        if (delay <= 0) break;
        Thread.sleep((delay < 120 ? delay : 120).msecs);
    }
    if (!executed) { result[0] = "Check deadline expired before execution."; result[1] = true; }
    auto execution = ToolExecution("run", truncateOutput(result[0]), result[1]);
    if (attempts.length)
    {
        JSONValue recovery;
        recovery["steps"] = attempts;
        recovery["attemptCount"] = cast(long)attemptCount;
        recovery["omittedAttempts"] = cast(long)(attemptCount > 2 ? attemptCount - 2 : 0);
        recovery["passed"] = !result[1] && exitCode == 0;
        recovery["workspaceUnchanged"] = acceptanceUnchanged;
        execution.output = recovery.toPrettyString();
    }
    execution.verification.check = check;
    import auroraopencode.taskpolicy : checkWorkspace;
    execution.verification.workspace = checkWorkspace(program, argv, resolvedWorkdir, workspace);
    execution.verification.exitCode = exitCode;
    execution.verification.passed = !result[1] && exitCode == 0 && execution.verification.check.length > 0 &&
        (!acceptanceCheck || acceptanceUnchanged);
    execution.workspaceUnchanged = effect == WorkspaceCommandEffect.readOnly;
    execution.workspaceEffect = execution.workspaceUnchanged ? "unchanged" : "unknown";
    if (beforeFiles.length && exitCode != int.min)
    {
        const afterFiles = repositoryFilesFingerprint(gitPrefix, repositoryRoot, resolvedWorkdir, cancellation);
        if (afterFiles.length)
        {
            execution.workspaceUnchanged = beforeFiles == afterFiles;
            execution.workspaceEffect = execution.workspaceUnchanged ? "unchanged" : "changed";
        }
    }
    if (acceptanceCheck)
    {
        execution.workspaceUnchanged = acceptanceUnchanged;
        execution.workspaceObservationOnly = acceptanceUnchanged;
    }
    else if (beforeWorkspace.length && exitCode != int.min)
    {
        afterWorkspace = workspaceFingerprint(observedRoot,
            cancellation is null ? null : &cancellation.cancelled);
        execution.workspaceUnchanged = afterWorkspace.length && beforeWorkspace == afterWorkspace;
        execution.workspaceObservationOnly = execution.workspaceUnchanged;
    }
    if (beforeWorkspace.length && afterWorkspace.length)
        execution.workspaceEffect = beforeWorkspace == afterWorkspace ? "unchanged" : "changed";
    if (acceptanceCheck && !execution.verification.passed && !execution.failed)
    {
        auto report = parseJSON(execution.output);
        report["scopeWarning"] = "Checker ran, but its complete workspace was changed or could not be observed. " ~
            "Use verify with explicit deliverable/checker inputs for scoped evidence; this result supplies no accepted receipt.";
        execution.output = report.toPrettyString();
    }
    return execution;
}

/// Bound metadata-operation checks without trusting a success exit code or
/// assuming that Git hooks/filters leave source files alone.
private string repositoryFilesFingerprint(string[] gitPrefix, string root, string workdir,
    ToolCancellation cancellation)
{
    import std.digest.sha : SHA256;
    import std.digest : toHexString;
    import std.string : split;
    try
    {
        const listed = runProcess(gitPrefix ~ ["ls-files", "--cached", "--others",
            "--exclude-standard", "-z"], workdir, 5000, "repository snapshot",
            cancellation, null, null, 1024 * 1024);
        if (listed[1]) return "";
        if (listed[0] != "(no output)" && (listed[0].length == 0 || listed[0][$ - 1] != '\0'))
            return "";
        auto paths = listed[0] == "(no output)" ? new string[0] : listed[0].split('\0');
        if (paths.length > 20_000) return "";
        sort(paths);
        SHA256 hash;
        ulong bytes;
        const deadline = MonoTime.currTime + 5.seconds;
        auto buffer = new ubyte[64 * 1024];
        foreach (path; paths)
        {
            if (!path.length) continue;
            if (MonoTime.currTime >= deadline ||
                (cancellation !is null && cancellation.cancelled())) return "";
            hash.put(cast(const(ubyte)[]) path); hash.put(cast(const(ubyte)[]) "\0");
            const filePath = buildPath(root, path);
            if (!exists(filePath)) { hash.put(cast(const(ubyte)[]) "missing\0"); continue; }
            if (!isFile(filePath)) return "";
            bytes += getSize(filePath);
            if (bytes > 512UL * 1024 * 1024) return "";
            hash.put(cast(const(ubyte)[]) to!string(getSize(filePath))); hash.put(cast(const(ubyte)[]) "\0");
            auto file = File(filePath, "rb");
            scope (exit) file.close();
            while (!file.eof())
            {
                if (MonoTime.currTime >= deadline ||
                    (cancellation !is null && cancellation.cancelled())) return "";
                hash.put(file.rawRead(buffer));
            }
            hash.put(cast(const(ubyte)[]) "\0");
        }
        return hash.finish().toHexString().idup;
    }
    catch (Exception) { return ""; }
}

/// The D-native `webfetch` tool: fetch an HTTP(S) URL through the system
/// `curl` and return the body as text. `curl` ships with Windows 10+ and is
/// present on almost every Unix, so a fetch needs no shell and no URL
/// quoting. HTML is reduced to readable text unless `raw` is set, and the
/// result is truncated like every other tool's output. The reducer skips
/// script/style/SVG bodies, so a page whose inlined CSS is larger than its
/// text still shows its content inside that budget.
private ToolExecution runWebFetch(string args, string workspace,
    ToolCancellation cancellation = null, ToolOutputObserver observer = null)
{
    import auroraopencode.webfetchsummary : webFetchResultPrefix;
    import std.string : splitLines;
    import std.uuid : randomUUID;

    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;

    string url;
    int timeoutMs = 30_000;
    bool raw;
    if (value.type == JSONType.object)
    {
        if (auto field = "url" in value.object)
            if (field.type == JSONType.string)
                url = field.str;
        if (auto field = "timeout" in value.object)
            if (field.type == JSONType.integer)
                timeoutMs = cast(int) field.integer;
        if (auto field = "raw" in value.object)
            raw = field.type == JSONType.true_;
    }
    url = strip(url);
    if (url.length == 0)
        return ToolExecution("webfetch",
            "Error: webfetch requires a non-empty `url` argument.", true);
    if (indexOf(url, "://") < 0)
        url = "https://" ~ url;
    const loweredUrl = toLower(url);
    if (!startsWith(loweredUrl, "http://") &&
        !startsWith(loweredUrl, "https://"))
        return ToolExecution("webfetch",
            "Error: only http:// and https:// URLs are supported.", true);
    if (timeoutMs <= 0)
        timeoutMs = 30_000;

    // Keep the complete HTTP body separate from process diagnostics. Applying
    // runProcess's head/tail preview before HTML extraction can discard the
    // page content or a closing script/style tag and manufacture an empty page.
    const bodyPath = buildNormalizedPath(buildPath(tempDir(),
        "aurora-webfetch-" ~ randomUUID().toString() ~ ".body"));
    scope (exit) if (exists(bodyPath)) collectException(remove(bodyPath));
    enum metadataMarker = "\nAURORA_WEBFETCH_HTTP\n";
    version (Windows)
        auto argv = ["curl.exe"];
    else
        auto argv = ["curl"];
    argv ~= "-sS";
    argv ~= "-L";
    argv ~= "--max-time";
    argv ~= to!string((timeoutMs + 999) / 1000);
    argv ~= ["--output", bodyPath, "--write-out",
        metadataMarker ~ "%{http_code}\n%{url_effective}\n%{content_type}\n", "--"];
    argv ~= url;

    if (observer !is null) observer("Fetching " ~ url ~ "\nStarting HTTP request; waiting for response bytes.");
    ToolOutputObserver fetchObserver;
    if (observer !is null) fetchObserver = (string detail)
    {
        ulong bytes;
        try if (exists(bodyPath)) bytes = getSize(bodyPath);
        catch (Exception) {}
        observer("Fetching " ~ url ~ "\nReceived " ~ to!string(bytes) ~
            " response bytes; HTTP request active.");
    };
    int exitCode = int.min;
    auto result = runProcess(argv, workspace, timeoutMs + 10_000, "webfetch",
        cancellation, fetchObserver, &exitCode);
    string diagnostic = result[0].replace("\r\n", "\n"), effectiveUrl, contentType;
    int httpStatus;
    const marker = lastIndexOf(diagnostic, metadataMarker);
    if (marker >= 0)
    {
        const fields = diagnostic[marker + metadataMarker.length .. $].splitLines;
        if (fields.length >= 3)
        {
            try httpStatus = to!int(fields[0].strip);
            catch (Exception) {}
            effectiveUrl = fields[1].strip;
            contentType = fields[2].strip;
        }
        diagnostic = diagnostic[0 .. marker].strip;
    }

    string body;
    ulong bodyBytes;
    bool failed = result[1];
    try
    {
        if (exists(bodyPath))
        {
            bodyBytes = getSize(bodyPath);
            body = decodeBytesLenient(cast(const(ubyte)[]) read(bodyPath));
        }
    }
    catch (Exception error)
    {
        diagnostic ~= "\nCould not read HTTP body: " ~ error.msg;
        failed = true;
    }
    // Retain the known schannel close_notify workaround, but never promote
    // timeouts, truncated transfers or curl's error text to successful content.
    if (failed && exitCode == 56 && body.length && httpStatus >= 200 && httpStatus < 300 &&
        canFind(toLower(diagnostic), "close_notify")) failed = false;
    const transportFailed = failed;
    failed = failed || httpStatus < 200 || httpStatus >= 400;
    string output = body;
    bool html;
    if (!failed && !raw)
    {
        const loweredBody = toLower(body);
        html = canFind(toLower(contentType), "html") || canFind(loweredBody, "<html") ||
            canFind(loweredBody, "<!doctype html");
        if (html) output = htmlToText(body);
    }
    string outcome;
    if (transportFailed || httpStatus < 200) outcome = "Request failed";
    else if (httpStatus >= 400) outcome = "HTTP " ~ to!string(httpStatus);
    else if (!body.length) { outcome = "Empty response"; failed = true; }
    else if (!output.strip.length) { outcome = "No readable text"; failed = true; }
    else outcome = raw ? "Response received" : "Text retrieved";

    auto report = webFetchResultPrefix ~ outcome ~ "\nURL: " ~ url;
    if (effectiveUrl.length && effectiveUrl != url) report ~= "\nFinal URL: " ~ effectiveUrl;
    report ~= "\nHTTP: " ~ (httpStatus ? to!string(httpStatus) : "unavailable") ~
        "\nContent type: " ~ (contentType.length ? contentType : "unspecified") ~
        "\nBody: " ~ to!string(bodyBytes) ~ " bytes";
    if (html) report ~= "\nReadable text: " ~ to!string(output.length) ~ " bytes";
    if (diagnostic.length) report ~= "\nTransport detail: " ~ diagnostic;
    if (!output.strip.length)
        report ~= html ? "\n\nThe response contained HTML, but no readable text was extracted. " ~
            "This result supplies no page-text evidence." :
            "\n\nThe response contained no usable text. This result supplies no page-text evidence.";
    else report ~= "\n\n" ~ output;
    return ToolExecution("webfetch", truncateOutput(report), failed);
}

/// Reduce an HTML document to readable plain text: tags are dropped, a small
/// set of common entities is decoded, and whitespace runs are collapsed. This
/// is deliberately tiny - enough to make a fetched page legible, not an HTML
/// parser. The bodies of non-content elements (`script`, `style`, `noscript`,
/// `svg`, `template`) and HTML comments are dropped: on a single-file page the
/// inlined CSS is many times larger than the text, so keeping it would spend
/// the whole output cap on styles and truncate away the actual content.
private string htmlToText(string html)
{
    static immutable string[] nonContentElements =
        ["script", "style", "noscript", "svg", "template"];

    auto builder = appender!string();
    string pending;
    string tagName;
    bool inTag;
    bool maybeEntity;
    bool inComment;
    string skipping;

    void flushEntity()
    {
        const name = toLower(pending);
        if (name == "amp") builder.put('&');
        else if (name == "lt") builder.put('<');
        else if (name == "gt") builder.put('>');
        else if (name == "quot") builder.put('"');
        else if (name == "apos" || name == "#39") builder.put('\'');
        else if (name == "nbsp") builder.put(' ');
        else if (name == "hellip") builder.put('.');
        else if (name == "mdash" || name == "ndash") builder.put('-');
        else if (name == "rsquo" || name == "lsquo" || name == "ldquo" ||
            name == "rdquo") builder.put('\'');
        else builder.put("&" ~ pending ~ ";");
        pending = "";
        maybeEntity = false;
    }

    size_t index;
    while (index < html.length)
    {
        const ch = html[index];

        // Inside a comment: drop everything up to the closing `-->`.
        if (inComment)
        {
            if (ch == '-' && index + 2 < html.length &&
                html[index + 1] == '-' && html[index + 2] == '>')
            {
                inComment = false;
                index += 3;
                continue;
            }
            ++index;
            continue;
        }

        // Inside a non-content element: drop everything up to its close tag.
        if (skipping.length > 0)
        {
            const hasClose = ch == '<' &&
                index + 2 + skipping.length <= html.length &&
                html[index + 1] == '/' &&
                toLower(html[index + 2 .. index + 2 + skipping.length]) == skipping;
            if (hasClose)
            {
                const close = indexOf(html[index .. $], ">");
                index = close < 0 ? html.length
                    : index + cast(size_t) close + 1;
                skipping = "";
                builder.put(' ');
                continue;
            }
            ++index;
            continue;
        }

        if (inTag)
        {
            if (ch == '>')
            {
                inTag = false;
                builder.put(' ');
                string lower = toLower(strip(tagName));
                if (lower.length > 0 && lower[0] != '/' && lower[$ - 1] != '/')
                {
                    size_t nameEnd;
                    while (nameEnd < lower.length && lower[nameEnd] != ' ' &&
                        lower[nameEnd] != '\t' && lower[nameEnd] != '\n' &&
                        lower[nameEnd] != '\r' && lower[nameEnd] != '/')
                        ++nameEnd;
                    if (nonContentElements.canFind(lower[0 .. nameEnd]))
                        skipping = lower[0 .. nameEnd];
                }
            }
            else
                tagName ~= ch;
            ++index;
            continue;
        }
        if (maybeEntity)
        {
            if (ch == ';')
            {
                flushEntity();
                ++index;
                continue;
            }
            if (ch != '&' && ch != '<' && ch != ' ' && pending.length < 10)
            {
                pending ~= ch;
                ++index;
                continue;
            }
            builder.put("&" ~ pending);
            pending = "";
            maybeEntity = false;
        }

        if (ch == '<')
        {
            if (index + 3 < html.length && html[index + 1] == '!' &&
                html[index + 2] == '-' && html[index + 3] == '-')
            {
                inComment = true;
                index += 4;
                continue;
            }
            inTag = true;
            tagName = "";
            ++index;
            continue;
        }
        if (ch == '&') { maybeEntity = true; pending = ""; ++index; continue; }
        builder.put(ch);
        ++index;
    }
    if (maybeEntity)
        builder.put("&" ~ pending);

    auto collapsed = appender!string();
    bool pendingSpace;
    foreach (ch; builder.data)
    {
        if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' || ch == '\f')
        {
            pendingSpace = true;
            continue;
        }
        if (pendingSpace && collapsed.data.length > 0)
            collapsed.put(' ');
        pendingSpace = false;
        collapsed.put(ch);
    }
    return strip(collapsed.data);
}

/// Identity attached to mutations initiated by a real GUI conversation. An
/// empty conversation id disables journaling, keeping standalone tool tests and
/// probes isolated from the user's durable history.
public struct ChangeContext
{
    ComputerUseContext computer;
    string conversationId;
    string turnId;
    bool diagnosticReadOnly;
    bool developerCaptured;
    DeveloperToolPolicy developer;
    // experimental: planmode - refuse mutations until the user approves.
    bool planMode;
    bool desktopRestricted;
}

/// One filesystem path in Aurora's append-only mutation journal. File contents
/// are stored as private blobs; directory presence is recorded explicitly so
/// empty-folder changes can also be reverted safely.
public struct ChangeRecord
{
    string id;
    string transactionId;
    string conversationId;
    string turnId;
    string toolCallId;
    string toolName;
    string workspace;
    string path;
    string changeKind;
    string timestamp;
    bool beforeExists;
    bool afterExists;
    bool beforeDirectory;
    bool afterDirectory;
    string beforeHash;
    string afterHash;
    string beforeBlob;
    string afterBlob;
    int additions;
    int deletions;
    string revertOf;
    string restoreUnavailable;
}

public struct ChangeRevertResult
{
    bool succeeded;
    bool conflict;
    string message;
    int files;
}

/// Mutation history is a safety net, not an unbounded second copy of every
/// file the agent has ever touched. Keep a recent suffix bounded by age,
/// record count, and retained blob bytes so long-lived workspaces cannot grow
/// forever.
public enum long changeHistoryRetentionSeconds = 30L * 24 * 60 * 60;
public enum size_t changeHistoryMaxRecords = 2000;
public enum ulong changeHistoryMaxBlobBytes = 256UL * 1024 * 1024;

public struct ChangeHistoryPruneResult
{
    ulong removedRecords;
    ulong removedBlobs;
    ulong removedBytes;
    ulong keptRecords;
    ulong workspacesPruned;
}

/// Optional consumer (the checkpoint store) that rebases byte-offset markers
/// after change-history retention removes a journal prefix. `historyCleared`
/// means the workspace no longer has any restorable records.
public __gshared void delegate(string workspace, ulong removedPrefixBytes,
    bool historyCleared) changeHistoryPrunedHandler;

private struct FileSnapshot
{
    string path;
    bool exists;
    bool directory;
    ubyte[] bytes;
    string omitted;
}

private __gshared ulong _changeSequence;
private __gshared Mutex _changeJournalMutex;

/// Open a target through the operating system without routing it through a
/// command shell. HTTP(S) targets pass through unchanged; local paths are
/// resolved against the conversation workspace and must already exist.
private ToolExecution runOpenTool(string args, string workspace)
{
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;
    string target;
    if (value.type == JSONType.object)
        if (auto field = "target" in value.object)
            if (field.type == JSONType.string)
                target = field.str.strip();
    if (target.length == 0)
        return ToolExecution("open",
            "Error: open requires a non-empty `target` argument.", true);

    const lower = target.toLower();
    const isWebUrl = lower.indexOf("https://") == 0 ||
        lower.indexOf("http://") == 0;
    if (!isWebUrl)
    {
        target = resolveToolPath(target, workspace);
        if (!exists(target))
            return ToolExecution("open",
                "Error: target does not exist: " ~ target, true);
    }

    version (Windows)
    {
        const result = ShellExecuteW(null, toUTF16z("open"),
            toUTF16z(target), null, null, 1);
        if (cast(size_t) result <= 32)
            return ToolExecution("open",
                "Error: Windows could not open the target (ShellExecute " ~
                to!string(cast(size_t) result) ~ "): " ~ target, true);
    }
    else version (OSX)
    {
        auto result = runProcess(["open", target], workspace, 30_000,
            "open");
        if (result[1])
            return ToolExecution("open", truncateOutput(result[0]), true);
    }
    else
    {
        auto result = runProcess(["xdg-open", target], workspace, 30_000,
            "open");
        if (result[1])
            return ToolExecution("open", truncateOutput(result[0]), true);
    }
    return ToolExecution("open", "Opened: " ~ target, false);
}

// ---------------------------------------------------------------------------
// Supervised background processes
// ---------------------------------------------------------------------------

private final class SupervisedProcess
{
    string id;
    string command;
    /// The program this command launched, resolved for comparison: two launches
    /// of the same program must not stack a second window while the first runs.
    string program;
    string workdir;
    string outputPath;
    Pid pid;
    File input;
    bool stdinClosed;
    MonoTime startedAt;
    bool running = true;
    bool killRequested;
    bool killed;
    bool timedOut;
    /// Launched with `stopWithApp`: terminated when the app closes. Everything
    /// else is left running, so a live server started from a launcher keeps
    /// serving after the window is gone.
    bool stopWithApp;
    int exitCode;
    long elapsedMs;
    /// Start order. The registry is a hash map, so the UI cannot recover
    /// "which one did I just launch" from iteration order.
    ulong sequence;
}

private __gshared Mutex _processMutex;
private __gshared Condition _processChanged;
private __gshared SupervisedProcess[string] _processes;
private __gshared ulong _processCounter;
private __gshared ulong _processSequence;
private __gshared Mutex _workspaceLocksMutex;
private __gshared Mutex[string] _workspaceMutationLocks;

shared static this()
{
    _processMutex = new Mutex();
    _processChanged = new Condition(_processMutex);
    _workspaceLocksMutex = new Mutex();
    _changeJournalMutex = new Mutex();
    _toolOutputMutex = new Mutex();
}

private Mutex workspaceMutationLock(string workspace)
{
    const key = checkoutIdentity(workspace);
    _workspaceLocksMutex.lock();
    scope (exit) _workspaceLocksMutex.unlock();
    if (auto found = key in _workspaceMutationLocks) return *found;
    auto created = new Mutex();
    _workspaceMutationLocks[key] = created;
    return created;
}

private string displayCommand(const(string)[] argv)
{
    auto result = appender!string();
    foreach (index, arg; argv)
    {
        if (index > 0) result.put(' ');
        result.put(arg);
    }
    return result.data;
}

/// Terminate only the process itself, leaving anything it spawned running.
/// `killProcessTree` stays the explicit Stop action; a replace must not stop the
/// live server that a stale launcher started.
private void killProcessOnly(Pid pid)
{
    try kill(pid);
    catch (Exception) {}
}

/// Replace a stale copy: stop the launcher process itself and let the monitor
/// thread stamp the outcome. Children it already started keep running.
public bool replaceSupervisedProcess(string id)
{
    Pid pid;
    synchronized (_processMutex)
    {
        auto found = id in _processes;
        if (found is null) return false;
        auto process = *found;
        if (process is null || !process.running) return false;
        process.killRequested = true;
        pid = process.pid;
    }
    killProcessOnly(pid);
    return true;
}

/// Wait until a supervised record stops, so a relaunch can close the stale
/// copy's window before the replacement opens.
private bool waitForSupervisedProcessStop(string id, int timeoutMs)
{
    const deadline = MonoTime.currTime + msecs(timeoutMs);
    while (true)
    {
        bool running;
        _processMutex.lock();
        if (auto process = id in _processes) running = process.running;
        _processMutex.unlock();
        if (!running) return true;
        if (MonoTime.currTime >= deadline) return false;
        Thread.sleep(msecs(20));
    }
}

private ToolExecution startBackgroundProcess(string[] argv, string workdir,
    int timeoutMs, string toolName, bool stopWithApp = false)
{
    import core.atomic : atomicLoad;

    if (atomicLoad(_commandsCancelled))
        return ToolExecution(toolName,
            "Stopped: command cancelled before it started.", true);

    string id;
    _processMutex.lock();
    id = "p-" ~ to!string(cast(long) MonoTime.currTime.ticks) ~ "-" ~
        to!string(++_processCounter);
    _processMutex.unlock();
    const outPath = buildNormalizedPath(buildPath(cast(string) tempDir(),
        "aurora-opencode-process-" ~ id ~ ".out"));
    File outFile;
    if (!tryOpenOutput(outPath, outFile, toolName))
        return ToolExecution(toolName,
            "Error: could not open background process output.", true);

    Pipe inputPipe;
    try inputPipe = pipe();
    catch (Exception error)
    {
        collectException(outFile.close());
        collectException(remove(outPath));
        return ToolExecution(toolName,
            "Error: could not create process stdin: " ~ error.msg, true);
    }

    Pid pid;
    logShellCommand(argv, workdir, toolName, true);
    try pid = spawnProcess(argv, inputPipe.readEnd, outFile, outFile, null,
        Config.suppressConsole, workdir);
    catch (Exception error)
    {
        collectException(inputPipe.close());
        collectException(outFile.close());
        collectException(remove(outPath));
        return ToolExecution(toolName,
            "Error: could not start process: " ~ error.msg, true);
    }
    // The child owns its duplicated output handle. Closing our copy allows
    // status/output calls to read the file while the process is still active.
    collectException(inputPipe.readEnd.close());
    collectException(outFile.close());

    auto process = new SupervisedProcess();
    process.id = id;
    process.command = displayCommand(argv);
    process.program = argv.length > 0 ? resolveToolPath(argv[0], workdir) : "";
    process.workdir = workdir;
    process.stopWithApp = stopWithApp;
    process.outputPath = outPath;
    process.pid = pid;
    process.input = inputPipe.writeEnd;
    process.startedAt = MonoTime.currTime;
    _processMutex.lock();
    process.sequence = ++_processSequence;
    _processes[id] = process;
    _processMutex.unlock();

    auto monitor = new Thread({ monitorBackgroundProcess(process, timeoutMs); });
    monitor.isDaemon = true;
    monitor.start();
    return ToolExecution(toolName,
        "Background process started.\nprocessId: " ~ id ~
        "\nUse the process tool to inspect status or output.", false);
}

private void monitorBackgroundProcess(SupervisedProcess process, int timeoutMs)
{
    demoteBackgroundThread();
    const timeout = msecs(timeoutMs);
    auto stopwatch = StopWatch(AutoStart.yes);
    while (true)
    {
        const waited = waitTimeout(process.pid, msecs(100));
        if (waited.terminated)
        {
            _processMutex.lock();
            process.running = false;
            process.exitCode = waited.status;
            process.elapsedMs = (MonoTime.currTime - process.startedAt).total!"msecs";
            if (!process.stdinClosed)
            {
                collectException(process.input.close());
                process.stdinClosed = true;
            }
            _processChanged.notifyAll();
            _processMutex.unlock();
            return;
        }

        _processMutex.lock();
        const killRequested = process.killRequested;
        _processMutex.unlock();
        const timedOut = stopwatch.peek > timeout;
        if (!killRequested && !timedOut) continue;

        killProcessTree(process.pid);
        _processMutex.lock();
        process.running = false;
        process.killed = killRequested;
        process.timedOut = timedOut;
        process.exitCode = 1;
        process.elapsedMs = (MonoTime.currTime - process.startedAt).total!"msecs";
        if (!process.stdinClosed)
        {
            collectException(process.input.close());
            process.stdinClosed = true;
        }
        _processChanged.notifyAll();
        _processMutex.unlock();
        return;
    }
}

private string processStatusText(const SupervisedProcess process)
{
    const elapsed = process.running
        ? (MonoTime.currTime - process.startedAt).total!"msecs"
        : process.elapsedMs;
    string state = process.running ? "running" :
        (process.timedOut ? "timed_out" :
        (process.killed ? "killed" : "exited"));
    auto result = "processId: " ~ process.id ~ "\nstatus: " ~ state;
    if (!process.running) result ~= "\nexitCode: " ~ to!string(process.exitCode);
    result ~= "\nelapsedMs: " ~ to!string(elapsed) ~
        "\nstdin: " ~ (process.stdinClosed ? "closed" : "open") ~
        "\nworkdir: " ~ process.workdir ~
        "\ncommand: " ~ process.command;
    return result;
}

/// Live checkups for a blocking `process wait`. The wait loop publishes these
/// through the same observer a foreground command uses, so a minute-long wait
/// shows status, elapsed time, output growth and the newest output instead of a
/// single silent "Waiting for output…" row for the whole deadline.
private enum processWaitCheckupInterval = 1_000; // ms between wait checkups

private string processWaitCheckup(const SupervisedProcess process, bool running,
    ulong available, ulong startedBytes, MonoTime waitStarted,
    MonoTime lastGrowthAt, MonoTime deadline)
{
    string tail;
    if (available > 0)
        try tail = processOutputTail(process.outputPath, available, 1024);
        catch (Exception) {}
    const now = MonoTime.currTime;
    const elapsedSeconds = (now - waitStarted).total!"seconds";
    const quietSeconds = (now - lastGrowthAt).total!"seconds";
    const remainingMs = (deadline - now).total!"msecs";
    const remainingSeconds = remainingMs > 0 ? (remainingMs + 999) / 1000 : 0;
    auto text = appender!string();
    if (tail.length) text.put(tail ~ "\n");
    text.put("process " ~ process.id ~ " | " ~ (running ? "running" : "exited") ~
        " | elapsed " ~ to!string(elapsedSeconds) ~ "s" ~
        " | output " ~ to!string(available) ~ " bytes" ~
        (available > startedBytes ? " (+" ~ to!string(available - startedBytes) ~
            " during this wait)" : "") ~
        " | no new output for " ~ to!string(quietSeconds) ~ "s\n");
    text.put(running
        ? "Waiting for exit; " ~ to!string(remainingSeconds) ~
            "s left on this wait. Stop ends the wait and keeps the process supervised.\n"
        : "Process exited; returning its output.\n");
    return text.data;
}

private ToolExecution runProcessTool(string args, ToolCancellation cancellation = null, ToolOutputObserver observer = null)
{
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;
    if (value.type != JSONType.object)
        return ToolExecution("process",
            "Error: process requires a JSON object payload.", true);
    string action;
    string id;
    string input;
    bool closeStdin;
    if (auto field = "action" in value.object)
        if (field.type == JSONType.string) action = field.str;
    if (auto field = "processId" in value.object)
        if (field.type == JSONType.string) id = field.str;
    if (auto field = "input" in value.object)
        if (field.type == JSONType.string) input = field.str;
    if (auto field = "closeStdin" in value.object)
        closeStdin = field.type == JSONType.true_;

    if (action == "list")
    {
        string result;
        _processMutex.lock();
        foreach (process; _processes)
            result ~= (result.length > 0 ? "\n\n" : "") ~
                processStatusText(process);
        _processMutex.unlock();
        return ToolExecution("process",
            result.length > 0 ? result : "No supervised processes.", false);
    }
    if (id.length == 0)
        return ToolExecution("process",
            "Error: processId is required for action '" ~ action ~ "'.", true);

    _processMutex.lock();
    auto found = id in _processes;
    auto process = found is null ? null : *found;
    if (process is null)
    {
        _processMutex.unlock();
        return ToolExecution("process",
            "Error: unknown processId '" ~ id ~ "'.", true);
    }
    if (action == "wait" || (action == "output" && "offset" in value.object))
    {
        _processMutex.unlock();
        import auroraopencode.nativeio : nativeInteger, nativeString;
        const offset = nativeInteger(value, "offset", 0);
        const limit = nativeInteger(value, "limit", 16000);
        const timeout = nativeInteger(value, "timeout", 30000);
        const event = nativeString(value, "event", "exit");
        if (offset < 0 || limit < 4 || limit > 24000 || timeout < 0 || timeout > 60000 ||
            (event != "exit" && event != "output"))
            return ToolExecution("process", "Error: invalid cursor, limit, timeout or wait event.", true);
        const waitStarted = MonoTime.currTime;
        const deadline = waitStarted + timeout.msecs;
        const startedBytes = exists(process.outputPath) ? getSize(process.outputPath) : 0;
        ulong lastCheckupBytes = startedBytes;
        MonoTime lastGrowthAt = waitStarted;
        MonoTime nextCheckup = waitStarted;
        bool running, failed;
        int exitCode;
        string status;
        ulong available;
        while (true)
        {
            if (cancellation !is null && cancellation.cancelled())
                return ToolExecution("process", "Stopped: process wait cancelled; process " ~ id ~ " remains supervised.", true);
            available = exists(process.outputPath) ? getSize(process.outputPath) : 0;
            _processMutex.lock();
            running = process.running;
            exitCode = process.exitCode;
            failed = !running && (process.timedOut || (exitCode != 0 && !process.killed));
            status = running ? "running" : process.timedOut ? "timed_out" : process.killed ? "killed" : "exited";
            const done = action == "output" || !running || MonoTime.currTime >= deadline ||
                (event == "output" && available > offset);
            _processMutex.unlock();
            if (done) break;
            if (observer !is null && MonoTime.currTime >= nextCheckup)
            {
                nextCheckup = MonoTime.currTime + processWaitCheckupInterval.msecs;
                if (available != lastCheckupBytes)
                {
                    lastCheckupBytes = available;
                    lastGrowthAt = MonoTime.currTime;
                }
                try observer(processWaitCheckup(process, running, available,
                    startedBytes, waitStarted, lastGrowthAt, deadline));
                catch (Exception) {} // a progress observer must not fail the wait
            }
            _processMutex.lock();
            auto remaining = deadline - MonoTime.currTime;
            if (remaining.total!"msecs" > 0)
                _processChanged.wait(remaining < 200.msecs ? remaining : 200.msecs);
            _processMutex.unlock();
        }
        available = exists(process.outputPath) ? getSize(process.outputPath) : 0;
        if (offset > available)
            return ToolExecution("process", "Error: offset exceeds current output size; restart at offset 0.", true);
        ubyte[] bytes;
        if (available > offset)
        {
            auto file = File(process.outputPath, "rb");
            file.seek(offset);
            bytes = new ubyte[cast(size_t)(available - offset < limit ? available - offset : limit)];
            bytes = file.rawRead(bytes);
            // Keep an incomplete trailing UTF-8 sequence for the next chunk.
            if (running || offset + bytes.length < available)
            {
                size_t cut = bytes.length;
                while (cut && bytes.length - cut < 3 && (bytes[cut - 1] & 0xC0) == 0x80) --cut;
                if (cut)
                {
                    const lead = bytes[cut - 1];
                    const wanted = lead >= 0xF0 && lead <= 0xF4 ? 4 : lead >= 0xE0 && lead <= 0xEF ? 3 : lead >= 0xC2 && lead <= 0xDF ? 2 : 1;
                    if (bytes.length - cut + 1 < wanted) bytes = bytes[0 .. cut - 1];
                }
            }
        }
        JSONValue result;
        result["processId"] = id;
        result["status"] = status;
        if (!running) result["exitCode"] = exitCode;
        result["offset"] = offset;
        result["nextOffset"] = offset + bytes.length;
        result["outputBytes"] = available;
        result["hasMore"] = offset + bytes.length < available;
        result["deadlineReached"] = action == "wait" && running && MonoTime.currTime >= deadline;
        result["output"] = decodeBytesLenient(bytes);
        result["outputPath"] = process.outputPath;
        return ToolExecution("process", result.toString(), failed);
    }
    if (action == "status")
    {
        const result = processStatusText(process);
        _processMutex.unlock();
        return ToolExecution("process", result, false);
    }
    if (action == "kill")
    {
        if (process.running) process.killRequested = true;
        const running = process.running;
        _processMutex.unlock();
        return ToolExecution("process", running
            ? "Termination requested for " ~ id ~ "."
            : "Process " ~ id ~ " has already finished.", false);
    }
    if (action == "write")
    {
        if (!process.running)
        {
            _processMutex.unlock();
            return ToolExecution("process",
                "Error: process " ~ id ~ " has already finished.", true);
        }
        if (process.stdinClosed)
        {
            _processMutex.unlock();
            return ToolExecution("process",
                "Error: stdin is already closed for " ~ id ~ ".", true);
        }
        try
        {
            if (input.length > 0) process.input.write(input);
            if (input.length > 0) process.input.flush();
            if (closeStdin)
            {
                process.input.close();
                process.stdinClosed = true;
            }
        }
        catch (Exception error)
        {
            _processMutex.unlock();
            return ToolExecution("process",
                "Error: could not write process stdin: " ~ error.msg, true);
        }
        const closed = process.stdinClosed;
        _processMutex.unlock();
        return ToolExecution("process",
            (input.length > 0 ? "Wrote " ~ to!string(input.length) ~
                " bytes to " ~ id ~ "." : "No input bytes written.") ~
            (closed ? " Stdin closed." : ""), false);
    }
    if (action == "remove")
    {
        if (process.running)
        {
            _processMutex.unlock();
            return ToolExecution("process",
                "Error: kill or wait for " ~ id ~ " before removing it.", true);
        }
        if (!process.stdinClosed) collectException(process.input.close());
        _processes.remove(id);
        const path = process.outputPath;
        _processMutex.unlock();
        collectException(remove(path));
        return ToolExecution("process", "Removed process record " ~ id ~ ".",
            false);
    }
    _processMutex.unlock();

    if (action == "output")
    {
        string output;
        try output = exists(process.outputPath)
            ? decodeBytesLenient(cast(const(ubyte)[]) read(process.outputPath))
            : "";
        catch (Exception error)
            return ToolExecution("process",
                "Error: could not read process output: " ~ error.msg, true);
        return ToolExecution("process", output.length > 0
            ? truncateOutput(output) : "(no output yet)", false);
    }
    return ToolExecution("process",
        "Error: action must be list, status, output, wait, write, kill, or remove.",
        true);
}

// ---------------------------------------------------------------------------
// Public supervision surface
// ---------------------------------------------------------------------------
//
// The `process` tool is the model-facing view of the supervised registry. The
// host UI needs the same registry: a background command keeps running while the
// conversation moves on, so without a visible list and a one-click terminate the
// app can leave commands it started with nothing accounting for them. These
// accessors are the UI's read/control path; they never take the workspace locks
// the tool dispatch holds, so the UI thread can poll them.

/// One supervised background command as the host UI sees it.
public struct SupervisedProcessInfo
{
    string id;
    string command;
    /// The program this record launched (resolved path, or the bare name).
    string program;
    string workdir;
    bool running;
    bool killRequested;
    bool killed;
    bool timedOut;
    /// Whether this record is terminated when Aurora closes (opt-in per launch).
    bool stopWithApp;
    int exitCode;
    long elapsedMs;
    bool stdinClosed;
    /// Start order; higher means more recent.
    ulong sequence;

    /// "running", "timed_out", "killed" or "exited".
    string state() const
    {
        if (running) return "running";
        if (timedOut) return "timed_out";
        return killed ? "killed" : "exited";
    }
}

private SupervisedProcessInfo supervisedProcessInfo(SupervisedProcess process)
{
    SupervisedProcessInfo info;
    info.id = process.id;
    info.command = process.command;
    info.program = process.program;
    info.workdir = process.workdir;
    info.running = process.running;
    info.killRequested = process.killRequested;
    info.killed = process.killed;
    info.timedOut = process.timedOut;
    info.stopWithApp = process.stopWithApp;
    info.exitCode = process.exitCode;
    // A running record only has its start time: the monitor thread stamps the
    // final duration when it exits, so an in-flight one is measured now.
    info.elapsedMs = process.running
        ? (MonoTime.currTime - process.startedAt).total!"msecs"
        : process.elapsedMs;
    info.stdinClosed = process.stdinClosed;
    info.sequence = process.sequence;
    return info;
}

/// Snapshot of every supervised process, newest first. Safe to call from the UI
/// thread while monitor threads finish or replace records.
public SupervisedProcessInfo[] listSupervisedProcesses()
{
    SupervisedProcessInfo[] result;
    synchronized (_processMutex)
    {
        foreach (process; _processes)
            result ~= supervisedProcessInfo(process);
    }
    // The registry is a hash map; order the snapshot by launch time so the UI
    // lists the command that was just started at the top.
    sort!((a, b) => a.sequence > b.sequence)(result);
    return result;
}

/// Ask the monitor thread to terminate `id` and the tree it spawned. Returns
/// false for an unknown id or a command that already finished.
public bool requestSupervisedProcessKill(string id)
{
    synchronized (_processMutex)
    {
        auto found = id in _processes;
        if (found is null) return false;
        auto process = *found;
        if (process is null || !process.running) return false;
        process.killRequested = true;
        return true;
    }
}

/// Ask for every running supervised command to terminate. Returns how many were
/// still running, so the caller can report an honest count.
public size_t requestAllSupervisedProcessKills()
{
    size_t count;
    synchronized (_processMutex)
    {
        foreach (process; _processes)
        {
            if (process is null || !process.running) continue;
            process.killRequested = true;
            ++count;
        }
    }
    return count;
}

/// Terminate the supervised commands that asked to stop with the app, and leave
/// every other one running. A live server started from a launcher keeps serving
/// after Aurora closes: only launches that opted in with `stopWithApp` are taken
/// down. Returns how many process trees were terminated.
public size_t stopAppBoundSupervisedProcesses()
{
    Pid[] pids;
    size_t count;
    synchronized (_processMutex)
    {
        foreach (process; _processes)
        {
            if (process is null || !process.running || !process.stopWithApp) continue;
            // Same ordering as `killAllSupervisedProcesses`: stamp the outcome
            // before signalling so the monitor cannot record an ordinary exit.
            process.killRequested = true;
            process.killed = true;
            process.running = false;
            process.exitCode = 1;
            process.elapsedMs =
                (MonoTime.currTime - process.startedAt).total!"msecs";
            if (!process.stdinClosed)
            {
                collectException(process.input.close());
                process.stdinClosed = true;
            }
            pids ~= process.pid;
            ++count;
        }
    }
    foreach (pid; pids) killProcessTree(pid);
    return count;
}

/// Terminate every running supervised command synchronously. This is the explicit
/// "stop everything" action (the card's Stop all), not the shutdown path: closing
/// the app only stops the commands that asked for it. Returns how many process
/// trees were terminated.
public size_t killAllSupervisedProcesses()
{
    Pid[] pids;
    size_t count;
    synchronized (_processMutex)
    {
        foreach (process; _processes)
        {
            if (process is null || !process.running) continue;
            // Stamp the outcome before the tree is signalled: the monitor
            // thread can observe the kill within one poll and would otherwise
            // record this as an ordinary exit, hiding who stopped it.
            process.killRequested = true;
            process.killed = true;
            process.running = false;
            process.exitCode = 1;
            process.elapsedMs =
                (MonoTime.currTime - process.startedAt).total!"msecs";
            if (!process.stdinClosed)
            {
                collectException(process.input.close());
                process.stdinClosed = true;
            }
            pids ~= process.pid;
            ++count;
        }
    }
    foreach (pid; pids) killProcessTree(pid);
    return count;
}

/// Drop a finished record (and the temp output it captured). A running command
/// must be killed and observed first, so a record cannot vanish while its
/// process is still alive.
public bool removeSupervisedProcess(string id)
{
    string outputPath;
    synchronized (_processMutex)
    {
        auto found = id in _processes;
        if (found is null) return false;
        auto process = *found;
        if (process is null || process.running) return false;
        if (!process.stdinClosed)
        {
            collectException(process.input.close());
            process.stdinClosed = true;
        }
        outputPath = process.outputPath;
        _processes.remove(id);
    }
    if (outputPath.length > 0) collectException(remove(outputPath));
    return true;
}

/// Drop every finished record. Returns how many were removed.
public size_t clearFinishedSupervisedProcesses()
{
    string[] outputPaths;
    size_t count;
    synchronized (_processMutex)
    {
        string[] finished;
        foreach (id, process; _processes)
            if (process !is null && !process.running) finished ~= id;
        foreach (id; finished)
        {
            auto process = _processes[id];
            if (!process.stdinClosed)
            {
                collectException(process.input.close());
                process.stdinClosed = true;
            }
            outputPaths ~= process.outputPath;
            _processes.remove(id);
            ++count;
        }
    }
    foreach (path; outputPaths)
        if (path.length > 0) collectException(remove(path));
    return count;
}

/// Set while the user has asked to stop the current turn. A command launched by
/// `runProcess` polls this flag and terminates its process as soon as it is
/// observed. It is cleared at the start of each tool batch so an earlier stop
/// cannot abort a later turn.
private shared bool _commandsCancelled;

/// Per-conversation cancellation token. Each running chat owns one, so
/// stopping a command in one conversation cannot terminate commands launched
/// by another conversation.
public final class ToolCancellation
{
    private shared bool _cancelled;

    public void cancel()
    {
        import core.atomic : atomicStore;
        atomicStore(_cancelled, true);
    }

    public void reset()
    {
        import core.atomic : atomicStore;
        atomicStore(_cancelled, false);
    }

    public bool cancelled()
    {
        import core.atomic : atomicLoad;
        return atomicLoad(_cancelled);
    }
}

/// Request termination of any in-flight command process. Safe to call from the
/// UI thread while the process runs on a worker thread.
public void cancelRunningCommands()
{
    import core.atomic : atomicStore;
    atomicStore(_commandsCancelled, true);
}

/// Clear the stop request before a new batch of tool calls begins.
public void resetRunningCommands()
{
    import core.atomic : atomicStore;
    atomicStore(_commandsCancelled, false);
}

/// Terminate `pid` and every process it spawned. Commands are launched through
/// a shell wrapper (cmd/powershell/bash), so the real work runs in
/// grandchildren; `std.process.kill` only signals the direct child and leaves
/// those running. On Windows the descendant tree is walked natively and each
/// process terminated with `TerminateProcess` (no external `taskkill`).
private void killProcessTree(Pid pid)
{
    version (Windows)
        killProcessTreeWindows(cast(DWORD) pid.processID);
    else
    {
        try kill(pid);
        catch (Exception) {}
    }
    // Reap the direct child, but never block forever. A process wedged in an
    // uninterruptible kernel wait cannot be terminated promptly, and the
    // blocking `std.process.wait` would then park this worker thread for good:
    // the tool would never report, its live row would spin "forever", and the
    // turn could not continue even though the deadline had already fired. Poll
    // with a deadline so the timeout/cancel path always returns; the OS reaps
    // the handle on its own once the stuck process finally exits.
    const reapDeadline = MonoTime.currTime + msecs(5000);
    while (MonoTime.currTime < reapDeadline)
    {
        try
        {
            if (waitTimeout(pid, msecs(200)).terminated) return;
        }
        catch (Exception) return;
    }
}


version (Windows)
{
    private struct PROCESSENTRY32W
    {
        DWORD dwSize;
        DWORD cntUsage;
        DWORD th32ProcessID;
        ULONG_PTR th32DefaultHeapID;
        DWORD th32ModuleID;
        DWORD cntThreads;
        DWORD th32ParentProcessID;
        LONG pcPriClassBase;
        DWORD dwFlags;
        WCHAR[260] szExeFile;
    }

    private enum DWORD TH32CS_SNAPPROCESS = 0x00000002;
    private enum DWORD PROCESS_TERMINATE = 0x0001;

    // Bound by mangled name so they do not clash with druntime's own decls.
    pragma(mangle, "CreateToolhelp32Snapshot")
    private extern(Windows) HANDLE _CreateToolhelp32Snapshot(DWORD, DWORD);
    pragma(mangle, "Process32FirstW")
    private extern(Windows) BOOL _Process32FirstW(HANDLE, PROCESSENTRY32W*);
    pragma(mangle, "Process32NextW")
    private extern(Windows) BOOL _Process32NextW(HANDLE, PROCESSENTRY32W*);
    pragma(mangle, "OpenProcess")
    private extern(Windows) HANDLE _OpenProcess(DWORD, BOOL, DWORD);
    pragma(mangle, "TerminateProcess")
    private extern(Windows) BOOL _TerminateProcess(HANDLE, UINT);
    pragma(mangle, "CloseHandle")
    private extern(Windows) BOOL _CloseHandle(HANDLE);

    /// Native whole-tree termination. Snapshot every process once, then walk
    /// parent -> child links so all descendants die, not just the direct child.
    private void killProcessTreeWindows(DWORD rootPid)
    {
        DWORD[] pids;
        DWORD[] parents;
        auto snapshot = _CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if (snapshot != cast(HANDLE) -1 && snapshot !is null)
        {
            PROCESSENTRY32W entry;
            entry.dwSize = cast(DWORD) PROCESSENTRY32W.sizeof;
            if (_Process32FirstW(snapshot, &entry))
            {
                do
                {
                    pids ~= entry.th32ProcessID;
                    parents ~= entry.th32ParentProcessID;
                    entry.dwSize = cast(DWORD) PROCESSENTRY32W.sizeof;
                } while (_Process32NextW(snapshot, &entry));
            }
            _CloseHandle(snapshot);
        }

        void killRecursive(DWORD target, int depth)
        {
            // Descendants first so nothing can respawn work, depth-capped in
            // case the snapshot ever reports a cyclic parent chain.
            if (depth < 32)
                foreach (i, parent; parents)
                    if (parent == target && pids[i] != target)
                        killRecursive(pids[i], depth + 1);
            auto handle = _OpenProcess(PROCESS_TERMINATE, false, target);
            if (handle !is null)
            {
                _TerminateProcess(handle, 1);
                _CloseHandle(handle);
            }
        }
        killRecursive(rootPid, 0);
    }
}

/// Bounded snapshots of output while a foreground command is executing.
public alias ToolOutputObserver = void delegate(string output);

// Seek to the last bounded bytes; never reread a growing log from the start.
private string processOutputTail(string path, ulong length, size_t cap = 8192)
{
    auto file = File(path, "rb");
    const start = length > cap ? length - cap : 0;
    file.seek(cast(long) start);
    auto bytes = file.rawRead(new ubyte[cast(size_t) (length - start)]);
    size_t first;
    if (start > 0)
        while (first < bytes.length && (bytes[first] & 0xC0) == 0x80) ++first;
    return decodeBytesLenient(bytes[first .. utf8SafeCut(bytes)]);
}

private Tuple!(string, bool) runProcess(string[] argv, string workdir,
    int timeoutMs, string toolName, ToolCancellation cancellation = null,
    ToolOutputObserver observer = null, int* actualExitCode = null, size_t outputLimit = 0)
{
    import std.typecons : tuple;
    import core.atomic : atomicLoad;
    const captureLimit = outputLimit ? outputLimit : maxOutputBytes;

    // A stop may have been requested after the previous command finished but
    // before this one launched; honor it without starting the process at all.
    if ((cancellation !is null && cancellation.cancelled()) ||
        (cancellation is null && atomicLoad(_commandsCancelled)))
        return tuple("Stopped: command cancelled before it started.", true);

    const outPath = buildNormalizedPath(buildPath(
        cast(string) tempDir(), "aurora-opencode-tool-" ~
        to!string(cast(long) MonoTime.currTime.ticks) ~ ".out"));
    File outFile;
    if (!tryOpenOutput(outPath, outFile, toolName))
        return tuple("Error: could not open output file.", true);
    bool preserveOutput;

    Pid pid;
    // Give the child an immediately exhausted stdin instead of the app's own.
    // A foreground command that inherits an interactive stdin -- a bare `cmd`
    // or any program that drops into a REPL -- blocks on input forever, so the
    // live "Running a command" row climbs for the whole (default one hour)
    // timeout and the turn never returns. The null device reads EOF at once,
    // so such a command exits instead of hanging. Callers that need to feed a
    // process use the background `process` tool, which supplies its own pipe.
    auto nullStdin = openNullStdin();
    scope (exit) if (nullStdin.isOpen) collectException(nullStdin.close());
    scope (exit)
    {
        if (outFile.isOpen) collectException(outFile.close());
        if (!preserveOutput) collectException(remove(outPath));
    }
    logShellCommand(argv, workdir, toolName, false);
    try pid = spawnProcess(argv, nullStdin.isOpen ? nullStdin : stdin,
        outFile, outFile, null, Config.suppressConsole, workdir);
    catch (Exception error)
    {
        try outFile.close();
        catch (Exception) {}
        try remove(outPath);
        catch (Exception) {}
        return tuple("Error: could not start process: " ~ error.msg, true);
    }

    bool childAlive = true;
    scope (failure) if (childAlive) killProcessTree(pid);
    const timeout = msecs(timeoutMs);
    auto stopwatch = StopWatch(AutoStart.yes);
    bool timedOut;
    bool cancelled;
    int exitCode;
    ulong observedBytes;
    string latestOutput;
    auto lastOutputAt = MonoTime.currTime;
    auto nextOutputPoll = MonoTime.currTime;
    // Poll rather than blocking for the whole timeout so a stop request can
    // terminate a long-running command promptly instead of waiting it out.
    while (true)
    {
        const waited = waitTimeout(pid, msecs(100));
        if (observer !is null && MonoTime.currTime >= nextOutputPoll)
        {
            nextOutputPoll = MonoTime.currTime + msecs(250);
            // Output is best-effort; a temporarily locked log must not abandon
            // the child process or prevent its terminal result.
            try
            {
                const length = getSize(outPath);
                if (length != observedBytes)
                {
                    observedBytes = length;
                    latestOutput = processOutputTail(outPath, length);
                    lastOutputAt = MonoTime.currTime;
                }
            }
            catch (Exception) {}
            observer((latestOutput.length ? latestOutput ~ "\n" :
                (toolName == "webfetch" || toolName == "websearch" ||
                    toolName == "youtube_transcript" ?
                    "HTTP request active; waiting for response bytes.\n" :
                    "Waiting for stdout/stderr; the process may be working or buffering output.\n")) ~
                "PID " ~ to!string(pid.processID) ~ " | elapsed " ~
                to!string(stopwatch.peek.total!"seconds") ~ "s | timeout " ~
                to!string(timeoutMs / 1000) ~ "s | captured " ~ to!string(observedBytes) ~
                " bytes | no new output for " ~
                to!string((MonoTime.currTime - lastOutputAt).total!"seconds") ~ "s\n" ~
                "Stop terminates the process tree and stops this turn.");
        }
        if (waited.terminated)
        {
            childAlive = false;
            exitCode = waited.status;
            break;
        }
        if ((cancellation !is null && cancellation.cancelled()) ||
            (cancellation is null && atomicLoad(_commandsCancelled)))
        {
            cancelled = true;
            break;
        }
        if (stopwatch.peek > timeout)
        {
            timedOut = true;
            break;
        }
        if ((toolName == "run" || toolName == "bash") &&
            stopwatch.peek >= msecs(30_000))
        {
            // Transfer this exact child and output file to supervision. Never
            // rerun the command: it may already have made irreversible effects.
            auto process = new SupervisedProcess();
            synchronized (_processMutex)
            {
                process.id = "p-" ~ to!string(cast(long) MonoTime.currTime.ticks) ~
                    "-" ~ to!string(++_processCounter);
                process.command = displayCommand(argv);
                process.workdir = workdir;
                process.outputPath = outPath;
                process.pid = pid;
                process.stdinClosed = true;
                process.startedAt = MonoTime.currTime - stopwatch.peek;
                process.sequence = ++_processSequence;
                _processes[process.id] = process;
            }
            preserveOutput = true;
            childAlive = false;
            const remainingMs = timeoutMs - cast(int) stopwatch.peek.total!"msecs";
            auto monitor = new Thread({ monitorBackgroundProcess(process, remainingMs); });
            monitor.isDaemon = true;
            monitor.start();
            return tuple("Command still running after 30 seconds; returned control for inspection.\n" ~
                "processId: " ~ process.id ~ "\n" ~
                (latestOutput.length ? latestOutput ~ "\n" : "No output captured yet.\n") ~
                "Use process status/output to inspect this command; do not restart it. " ~
                "It has not completed or passed verification. Investigate missing progress " ~
                "and kill it with the process tool if stuck.", false);
        }
    }
    if (timedOut || cancelled)
    {
        killProcessTree(pid);
        childAlive = false;
    }
    outFile.close();

    string output;
    bool captureFailed;
    if (exists(outPath))
    {
        try
        {
            // Decode the captured bytes leniently: prefer valid UTF-8 (modern
            // console tools, git with a UTF-8 locale) and fall back to a
            // per-byte mapping for legacy OEM-codepage output. Either way the
            // result is valid UTF-8 and safe to persist into JSON sessions.
            const length = getSize(outPath);
            if (length <= captureLimit)
                output = decodeBytesLenient(cast(const(ubyte)[]) read(outPath));
            else
            {
                auto file = File(outPath, "rb");
                const head = file.rawRead(new ubyte[captureLimit / 4]);
                auto savedPath = saveToolOutput("", outPath);
                if (savedPath.length == 0)
                {
                    preserveOutput = true;
                    savedPath = outPath;
                }
                output = decodeBytesLenient(head[0 .. utf8SafeCut(head)]) ~
                    "\n…(middle of output omitted; latest output follows)\n" ~
                    processOutputTail(outPath, length, captureLimit / 4) ~
                    toolOutputReference(savedPath);
            }
        }
        catch (Exception error)
        {
            preserveOutput = true;
            captureFailed = true;
            output = "Error: could not read command output: " ~ error.msg ~
                toolOutputReference(outPath);
        }
    }
    if (cancelled)
        output = (output.length > 0 ? output ~ "\n" : "") ~
            "\n…(stopped by user; process terminated)";
    else if (timedOut)
        output = (output.length > 0 ? output ~ "\n" : "") ~
            "\n…(process timed out after " ~ to!string(timeoutMs) ~
            "ms and was killed)";
    else if (exitCode != 0)
        output = (output.length > 0 ? output ~ "\n" : "") ~
            "Process exited with code " ~ to!string(exitCode) ~ ".";
    if (output.length == 0) output = "(no output)";
    if (actualExitCode !is null)
        *actualExitCode = timedOut || cancelled ? int.min : exitCode;
    return tuple(output, timedOut || cancelled || captureFailed || exitCode != 0);
}

private bool tryOpenOutput(string outPath, out File outFile, string toolName)
{
    try
    {
        outFile.open(outPath, "w");
        return true;
    }
    catch (Exception)
    {
        return false;
    }
}

/// The platform's null device opened for reading, or an unopened `File` if it
/// cannot be opened. Passing it as a foreground child's stdin makes an
/// interactive command read EOF immediately (so it exits) rather than block on
/// the app's stdin and stall the turn.
private File openNullStdin()
{
    version (Windows)
        enum nullDevice = "NUL";
    else
        enum nullDevice = "/dev/null";
    try return File(nullDevice, "r");
    catch (Exception) return File.init;
}

/// A window of lines read from a file, for the `read` tool's paging.
private struct LineWindow
{
    string[] lines;    // decoded lines, terminators stripped, line numbers implicit
    size_t firstLine;  // 1-indexed number of lines[0]
    size_t lastLine;   // 1-indexed number of the last emitted line (0 if none)
    size_t totalLines; // total lines in the file (all scanned even when paging)
    bool hasMore;      // stopped at `limit`/byte cap before the end of the file
}

/// Longest line body the `read` tool returns before truncating that line.
private enum size_t maxLineChars = 2000;

/// Stream a file line-by-line and return at most `limit` lines starting at
/// 1-indexed `offset`, capped at `maxBytes` of line content. Fixed-size chunks
/// bound memory; paging stops when the requested window is collected.
private LineWindow readLineWindow(string path, size_t offset, size_t limit,
    size_t maxBytes, ToolCancellation cancellation = null, ToolOutputObserver observer = null)
{
    LineWindow window;
    window.firstLine = offset;
    auto started = MonoTime.currTime;
    auto nextProgress = started;
    ReadProgress progress;
    progress.path = path; progress.offset = offset; progress.limit = limit;
    progress.phase = "Opening file";
    void publish(bool force = false)
    {
        if (observer is null || (!force && MonoTime.currTime < nextProgress)) return;
        progress.elapsedMs = (MonoTime.currTime - started).total!"msecs";
        observer(encodeReadProgress(progress));
        nextProgress = MonoTime.currTime + msecs(200);
    }
    publish(true);
    scope (failure)
    {
        progress.phase = "Read failed - incomplete";
        progress.terminal = true;
        publish(true);
    }
    auto file = File(path, "rb");
    scope (exit) collectException(file.close());
    try { progress.totalBytes = file.size(); progress.totalKnown = true; }
    catch (Exception) {}
    progress.phase = "Reading file";
    publish(true);
    size_t lineNo = 1, bytes, scanned;
    ubyte[65536] buffer;
    ubyte[] line;
    bool truncated, stop, pendingLine;
    void emitLine()
    {
        window.totalLines = lineNo;
        if (lineNo >= offset)
        {
            if (line.length && line[$ - 1] == '\r') line.length--;
            auto text = decodeBytesLenient(line);
            if (truncated) text ~= " ...(line truncated)";
            const rendered = to!string(lineNo).length + 2 + text.length + 1;
            if (bytes + rendered > maxBytes) { window.hasMore = true; stop = true; return; }
            window.lines ~= text;
            progress.preview ~= to!string(lineNo) ~ ": " ~ text;
            if (progress.preview.length > 6) progress.preview = progress.preview[$ - 6 .. $].dup;
            progress.collected = window.lines.length;
            bytes += rendered;
            if (limit > 0 && window.lines.length >= limit)
            { window.hasMore = true; stop = true; }
        }
        ++lineNo;
        progress.line = lineNo - 1;
        line.length = 0;
        truncated = false;
        pendingLine = false;
    }
    while (!stop)
    {
        if (cancellation !is null && cancellation.cancelled())
            throw new Exception("Stopped: read cancelled after " ~ to!string(scanned) ~ " bytes.");
        if ((MonoTime.currTime - started).total!"seconds" >= 10 || scanned >= 64 * 1024 * 1024)
            throw new Exception("Read scan limit reached after " ~ to!string(scanned) ~
                " bytes at line " ~ to!string(lineNo) ~
                ". Use a smaller offset or search the file with grep. Stop cancels the current turn.");
        publish();
        auto chunk = file.rawRead(buffer[]);
        if (!chunk.length)
        {
            if (pendingLine) emitLine();
            break;
        }
        scanned += chunk.length;
        progress.bytesRead = scanned;
        // Native read is a text tool. Do not feed media or serialized assets
        // into the model as thousands of meaningless decoded characters.
        if (scanned == chunk.length && chunk.canFind(cast(ubyte) 0))
            throw new Exception("Binary file: " ~ path ~
                ". Use view_image for images, checksum for identity, or a format-aware program only if its metadata is needed. Do not read it as text.");
        foreach (ch; chunk)
        {
            if (ch == '\n') { emitLine(); if (stop) break; }
            else
            {
                pendingLine = true;
                if (lineNo >= offset)
                {
                    if (line.length < maxLineChars) line ~= ch;
                    else truncated = true;
                }
            }
        }
    }
    if (window.lines.length > 0)
        window.lastLine = window.firstLine + window.lines.length - 1;
    progress.line = window.totalLines;
    progress.phase = window.hasMore ? "Requested line window returned - more file content remains" : "Read complete - end of file";
    progress.terminal = true;
    publish(true);
    return window;
}

private ToolExecution runRead(string args, string workspace,
    ToolCancellation cancellation = null, ToolOutputObserver observer = null)
{
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;
    string filePath;
    size_t offset = 1;
    size_t limit;
    if (value.type == JSONType.object)
    {
        if (auto field = "filePath" in value.object)
            if (field.type == JSONType.string)
                filePath = field.str;
        if (auto field = "offset" in value.object)
            if (field.type == JSONType.integer && field.integer > 0)
                offset = cast(size_t) field.integer;
        if (auto field = "limit" in value.object)
            if (field.type == JSONType.integer && field.integer > 0)
                limit = cast(size_t) field.integer;
    }
    if (filePath.length == 0)
        return ToolExecution("read",
            "Error: read requires a `filePath` argument.", true);
    const path = resolveToolPath(filePath, workspace);
    ReadProgress checking;
    checking.path = path; checking.offset = offset; checking.limit = limit;
    checking.phase = "Checking file path";
    if (observer !is null) observer(encodeReadProgress(checking));
    if (!exists(path) || !isFile(path))
    {
        checking.phase = "Read failed - file not found";
        checking.terminal = true;
        if (observer !is null) observer(encodeReadProgress(checking));
        return ToolExecution("read", "Error: file not found: " ~ path, true);
    }

    // Numbered line window (line numbers give the model stable edit anchors).
    // Leave headroom under the byte cap for the `N: ` prefixes and the footer.
    LineWindow window;
    ReadProgress latest;
    void reportRead(string payload)
    {
        ReadProgress update;
        if (decodeReadProgress(payload, update)) latest = update;
        if (observer !is null) observer(payload);
    }
    try window = readLineWindow(path, offset, limit,
        maxOutputBytes > 8192 ? maxOutputBytes - 8192 : maxOutputBytes,
        cancellation, &reportRead);
    catch (Exception error)
        return ToolExecution("read", "Error: " ~ error.msg ~
            "\nLast read activity (incomplete):\n" ~ readProgressText(latest), true);
    if (window.lines.length == 0)
    {
        if (offset > 1)
        {
            latest.phase = "Read failed - requested line is outside the file";
            if (observer !is null) observer(encodeReadProgress(latest));
            return ToolExecution("read", "Error: offset " ~ to!string(offset) ~
                " is out of range (file has " ~
                to!string(window.totalLines) ~ " lines).", true);
        }
        return ToolExecution("read", "", false);
    }
    auto builder = appender!string();
    foreach (i, line; window.lines)
        builder.put(to!string(window.firstLine + i) ~ ": " ~ line ~ "\n");
    builder.put("\n(Showing lines " ~ to!string(window.firstLine) ~ "-" ~
        to!string(window.lastLine) ~
        (window.hasMore
            ? ". Use offset=" ~ to!string(window.lastLine + 1) ~ " to continue.)"
            : ". End of file.)") ~ "\n");
    import auroraopencode.sourcesnapshot : sourceReadStamp;
    builder.put(sourceReadStamp(path, builder.data));
    return ToolExecution("read", truncateOutput(builder.data), false);
}

private ToolExecution runViewImage(string args, string workspace)
{
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;
    string filePath, attachmentBlob, detail = "auto", sourcePath;
    ImageCrop crop;
    if (value.type != JSONType.object)
        return ToolExecution("view_image", "Error: expected image arguments.", true);
    if (auto f = "filePath" in value.object) if (f.type == JSONType.string) filePath = f.str;
    if (auto f = "attachmentBlob" in value.object) if (f.type == JSONType.string) attachmentBlob = f.str;
    if (auto f = "detail" in value.object) if (f.type == JSONType.string) detail = f.str;
    if (detail != "auto" && detail != "original")
        return ToolExecution("view_image", "Error: detail must be auto or original.", true);
    if ((filePath.length == 0) == (attachmentBlob.length == 0))
        return ToolExecution("view_image", "Error: supply exactly one of filePath or attachmentBlob.", true);
    if (auto f = "crop" in value.object)
    {
        if (f.type != JSONType.object)
            return ToolExecution("view_image", "Error: crop requires x, y, width, and height.", true);
        int[4] dimensions;
        foreach (i, key; ["x", "y", "width", "height"])
        {
            auto v = key in f.object;
            if (v is null || v.type != JSONType.integer || v.integer < 0 || v.integer > 32768)
                return ToolExecution("view_image", "Error: invalid crop coordinates.", true);
            dimensions[i] = cast(int) v.integer;
        }
        if (!dimensions[2] || !dimensions[3])
            return ToolExecution("view_image", "Error: crop dimensions must be positive.", true);
        crop = ImageCrop(dimensions[0], dimensions[1], dimensions[2], dimensions[3]);
    }
    ubyte[] data;
    string label;
    try
    {
        if (attachmentBlob.length)
        {
            import auroraopencode.attachmentstore : AttachmentStore;
            import std.base64 : Base64;
            auto store = AttachmentStore(buildPath(opencodeStateDirectory(), "attachments"));
            data = Base64.decode(store.get(attachmentBlob));
            label = "archived-image";
        }
        else
        {
            const path = resolveToolPath(filePath, workspace);
            if (!exists(path) || !isFile(path))
                return ToolExecution("view_image", "Error: image file not found: " ~ path, true);
            const size = getSize(path);
            if (!size || size > attachmentImageInputMaxBytes)
                return ToolExecution("view_image", "Error: image input must be between 1 byte and 32 MiB.", true);
            data = cast(ubyte[]) read(path);
            label = path;
            sourcePath = path;
        }
        const mimeType = attachmentImageKindForBytes(data);
        if (!mimeType.length)
            return ToolExecution("view_image", "Error: unsupported image format. Expected PNG, JPEG, WebP, or GIF.", true);
        auto image = attachmentImageForInlineData(mimeType, baseName(label),
            data, detail == "original", crop, sourcePath);
        ToolExecution result;
        result.name = "view_image";
        result.output = "Loaded image for visual inspection: " ~ label ~ " (original " ~
            to!string(data.length) ~ " bytes; transmitted " ~ to!string(image.base64Data.length) ~
            " base64 bytes, " ~ image.mimeType ~ "). Original attachmentBlob: " ~ image.originalBlob ~
            ". Original dimensions " ~ to!string(image.originalWidth) ~ "x" ~ to!string(image.originalHeight) ~
            "; transmitted " ~ to!string(image.width) ~ "x" ~ to!string(image.height) ~
            ". Use a crop or detail=original if fine details are unclear.";
        result.images = [image];
        return result;
    }
    catch (Exception error)
        return ToolExecution("view_image", "Error: could not load image: " ~ error.msg, true);
}

private ToolExecution runWrite(string args, string workspace)
{
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;
    string filePath;
    string content;
    if (value.type == JSONType.object)
    {
        if (auto field = "filePath" in value.object)
            if (field.type == JSONType.string)
                filePath = field.str;
        if (auto field = "content" in value.object)
            if (field.type == JSONType.string)
                content = field.str;
    }
    if (filePath.length == 0)
        return ToolExecution("write",
            "Error: write requires `filePath` and `content` arguments.", true);
    const path = resolveToolPath(filePath, workspace);
    string previous;
    const existed = exists(path) && isFile(path);
    if (content.length > safetySnapshotFileLimit || (existed && getSize(path) > safetySnapshotFileLimit))
        return ToolExecution("write", "Error: write is for text files up to 1 MiB. Use copy, move or a streaming program for large files.", true);
    if (existed)
    {
        try previous = readText(path);
        catch (Exception) previous = "";
    }
    try
    {
        import std.path : dirName;
        if (dirName(path).length > 0) mkdirRecurse(dirName(path));
        write(path, content);
    }
    catch (Exception error)
        return ToolExecution("write", "Error: could not write file: " ~
            error.msg, true);
    auto diff = computeTextDiff(existed ? previous : "", content);
    ToolExecution result;
    result.name = "write";
    result.output = (existed ? "Updated " : "Wrote ") ~ path ~ " (" ~
        to!string(content.length) ~ " chars, +" ~ to!string(diff.additions) ~
        " -" ~ to!string(diff.deletions) ~ ").";
    import auroraopencode.sourcesnapshot : sourceSnapshotPrefix, sourceContentHash;
    result.output ~= "\n" ~ sourceSnapshotPrefix ~ sourceContentHash(content) ~ "\n";
    result.additions = diff.additions;
    result.deletions = diff.deletions;
    result.diff = diff.unified;
    return result;
}

/// Fuzzy fallback for `edit`: candidate substrings of `content` that match
/// `find` after ignoring each line's leading/trailing whitespace, so an edit
/// still lands when the model's anchor differs only by indentation or trailing
/// spaces. The returned strings are the exact text in `content`, so the caller
/// replaces them verbatim; the block is rejoined with the newline `content`
/// actually uses so the substring is really present.
private string[] lineTrimmedEditMatches(string content, string find)
{
    import std.string : splitLines;

    string[] matches;
    auto contentLines = splitLines(content);
    auto findLines = splitLines(find);
    if (findLines.length > 0 && findLines[$ - 1].length == 0)
        findLines = findLines[0 .. $ - 1];
    if (findLines.length == 0 || contentLines.length < findLines.length)
        return matches;
    const newline = indexOf(content, "\r\n") >= 0 ? "\r\n" : "\n";
    foreach (i; 0 .. contentLines.length - findLines.length + 1)
    {
        bool matched = true;
        foreach (j; 0 .. findLines.length)
        {
            if (strip(contentLines[i + j]) != strip(findLines[j]))
            {
                matched = false;
                break;
            }
        }
        if (matched)
        {
            auto builder = appender!string();
            foreach (k; i .. i + findLines.length)
            {
                if (k > i) builder.put(newline);
                builder.put(contentLines[k]);
            }
            matches ~= builder.data;
        }
    }
    return matches;
}

/// The D-native `edit` tool: replace an exact `oldString` with `newString` in a
/// file, then report a unified diff. Fails when the anchor is missing or (by
/// default) ambiguous, so edits never silently change the wrong place.
private ToolExecution runEdit(string args, string workspace)
{
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;
    string filePath;
    string oldString;
    string newString;
    bool hasNewString;
    bool replaceAll;
    if (value.type == JSONType.object)
    {
        if (auto field = "filePath" in value.object)
            if (field.type == JSONType.string)
                filePath = field.str;
        if (auto field = "oldString" in value.object)
            if (field.type == JSONType.string)
                oldString = field.str;
        if (auto field = "newString" in value.object)
            if (field.type == JSONType.string)
            {
                newString = field.str;
                hasNewString = true;
            }
        if (auto field = "replaceAll" in value.object)
            if (field.type == JSONType.true_)
                replaceAll = true;
    }
    if (filePath.length == 0 || oldString.length == 0 || !hasNewString)
        return ToolExecution("edit",
            "Error: edit requires `filePath`, `oldString` and `newString`.",
            true);
    if (oldString == newString)
        return ToolExecution("edit",
            "Error: `oldString` and `newString` are identical; nothing to " ~
            "change.", true);
    const path = resolveToolPath(filePath, workspace);
    if (!exists(path) || !isFile(path))
        return ToolExecution("edit", "Error: file not found: " ~ path, true);
    if (getSize(path) > safetySnapshotFileLimit)
        return ToolExecution("edit", "Error: edit is for text files up to 1 MiB. Use a streaming program for large files.", true);
    string previous;
    try previous = readText(path);
    catch (Exception error)
        return ToolExecution("edit", "Error: could not read file: " ~
            error.msg, true);

    // Count occurrences of the anchor.
    size_t occurrences;
    size_t searchFrom;
    while (true)
    {
        const at = previous.indexOf(oldString, searchFrom);
        if (at < 0) break;
        ++occurrences;
        searchFrom = at + oldString.length;
    }
    if (occurrences > 1 && !replaceAll)
        return ToolExecution("edit", "Error: `oldString` appears " ~
            to!string(occurrences) ~ " times in " ~ path ~
            "; add more context to make it unique or set replaceAll=true.",
            true);

    string updated;
    bool fuzzyUsed;
    if (occurrences == 0)
    {
        // Exact anchor missing: accept a whitespace/indentation-tolerant match
        // (still required to be unique unless replaceAll), so a valid edit is
        // not rejected just because the quoted block drifted slightly.
        string[] candidates;
        foreach (candidate; lineTrimmedEditMatches(previous, oldString))
        {
            // A whitespace-only anchor can yield an empty candidate. An empty
            // needle always "matches" at offset 0, so the occurrence loop below
            // would never advance and spin forever, wedging the tool worker and
            // leaving the turn's live tool rows stuck. Such a candidate is not a
            // usable anchor, so drop it.
            if (candidate.length == 0) continue;
            if (previous.indexOf(candidate) < 0) continue;
            bool duplicate;
            foreach (seen; candidates)
                if (seen == candidate)
                {
                    duplicate = true;
                    break;
                }
            if (!duplicate) candidates ~= candidate;
        }
        size_t matchesInFile;
        foreach (candidate; candidates)
        {
            size_t from;
            while (true)
            {
                const at = previous.indexOf(candidate, from);
                if (at < 0) break;
                ++matchesInFile;
                // Always advance: a zero-length needle would otherwise return
                // the same offset every iteration.
                from = at + (candidate.length > 0 ? candidate.length : 1);
            }
        }
        if (matchesInFile == 0)
            return ToolExecution("edit",
                "Error: `oldString` was not found in " ~ path ~ ". Check the " ~
                "exact text (including indentation) or read the file again.",
                true);
        if (matchesInFile > 1 && !replaceAll)
            return ToolExecution("edit", "Error: `oldString` appears " ~
                to!string(matchesInFile) ~ " times in " ~ path ~
                "; add more context to make it unique or set replaceAll=true.",
                true);
        fuzzyUsed = true;
        if (replaceAll)
        {
            updated = previous;
            foreach (candidate; candidates)
                updated = updated.replace(candidate, newString);
        }
        else
        {
            const at = previous.indexOf(candidates[0]);
            updated = previous[0 .. at] ~ newString ~
                previous[at + candidates[0].length .. $];
        }
    }
    else if (replaceAll)
        updated = previous.replace(oldString, newString);
    else
    {
        const at = previous.indexOf(oldString);
        updated = previous[0 .. at] ~ newString ~ previous[at + oldString.length .. $];
    }

    try write(path, updated);
    catch (Exception error)
        return ToolExecution("edit", "Error: could not write file: " ~
            error.msg, true);

    auto diff = computeTextDiff(previous, updated);
    ToolExecution result;
    result.name = "edit";
    result.output = "Edited " ~ path ~
        (fuzzyUsed ? " (whitespace-tolerant match)" : "") ~ " (" ~
        (fuzzyUsed ? "1" : to!string(replaceAll ? occurrences : 1)) ~
        (replaceAll && !fuzzyUsed && occurrences > 1
            ? " replacements" : " replacement") ~
        ", +" ~ to!string(diff.additions) ~ " -" ~ to!string(diff.deletions) ~
        ").";
    import auroraopencode.sourcesnapshot : sourceEditObservation;
    result.output~="\n"~sourceEditObservation(previous,updated);
    result.additions = diff.additions;
    result.deletions = diff.deletions;
    result.diff = diff.unified;
    return result;
}

/// Join patch lines with the newline the patch format uses.
private string joinPatchLines(string[] items)
{
    auto builder = appender!string();
    foreach (index, item; items)
    {
        if (index > 0) builder.put("\n");
        builder.put(item);
    }
    return builder.data;
}

/// Normalize CRLF/CR to LF while retaining a map from each normalized byte
/// offset back to the original string. apply_patch uses this only as a context
/// fallback, so matching ignores line-ending style without rewriting unrelated
/// lines or normalizing an entire mixed-ending file.
private string normalizePatchContext(string input, ref size_t[] offsets)
{
    auto normalized = appender!string();
    size_t index;
    while (index < input.length)
    {
        offsets ~= index;
        if (input[index] == '\r')
        {
            if (index + 1 < input.length && input[index + 1] == '\n')
                ++index;
            normalized.put('\n');
        }
        else
            normalized.put(input[index]);
        ++index;
    }
    offsets ~= input.length;
    return normalized.data;
}

private bool findPatchContextIgnoringNewlines(string content,
    string oldBlock, size_t searchPos, out size_t start, out size_t end)
{
    size_t[] contentOffsets;
    size_t[] unused;
    const normalizedContent = normalizePatchContext(content, contentOffsets);
    const normalizedOld = normalizePatchContext(oldBlock, unused);
    if (normalizedOld.length == 0) return false;
    size_t normalizedFrom;
    while (normalizedFrom < contentOffsets.length &&
        contentOffsets[normalizedFrom] < searchPos)
        ++normalizedFrom;
    const found = normalizedContent.indexOf(normalizedOld, normalizedFrom);
    if (found < 0) return false;
    start = contentOffsets[cast(size_t) found];
    end = contentOffsets[cast(size_t) found + normalizedOld.length];
    return true;
}

/// True when `line` (after trimming) starts with one of the `*** ...`
/// section markers used by the Codex patch format.
private bool isPatchDirective(string line)
{
    const trimmed = strip(line);
    foreach (prefix; ["*** Begin Patch", "*** End Patch", "*** Add File:",
        "*** Update File:", "*** Delete File:", "*** Move to:"])
    {
        if (trimmed.length >= prefix.length &&
            trimmed[0 .. prefix.length] == prefix)
            return true;
    }
    return false;
}

/// Apply a Codex-format patch to one or more files in a single call. The
/// patch is a sequence of `*** Add File:` / `*** Update File:` /
/// `*** Delete File:` sections wrapped in `*** Begin Patch` / `*** End
/// Patch`. This is the multi-file editing workflow: many hunks across many
/// files cost one round instead of one round per edit.
private enum applyPatchFormatHint =
    "\nHint: apply_patch uses Codex patch format: hunks start with `@@` " ~
    "plus an optional context label, and every body line starts with ' ', '+', or '-'. " ~
    "Unified-diff headers such as `@@ -1,2 +1,2 @@` and unprefixed context lines are rejected.";

/// File-section markers inside the diff an `apply_patch` result stores. One
/// line names each patched file and what happened to it; the transcript renders
/// them as separate rows (`appui.d`). Without them every file's hunks arrived
/// as one blob under a single "Patch" header, so a multi-file patch never said
/// which file a hunk belonged to.
public enum string patchDiffAddPrefix = "*** Add File:";
public enum string patchDiffUpdatePrefix = "*** Update File:";
public enum string patchDiffDeletePrefix = "*** Delete File:";
public enum string patchDiffMovePrefix = "*** Move File:";

/// Split one stored patch-diff section marker into its action word and path.
/// Returns false for an ordinary diff line, so a caller can walk a diff and
/// treat only real section headers as file boundaries.
public bool patchDiffSection(string line, out string action, out string path)
{
    action = "";
    path = "";
    const text = strip(line);
    foreach (prefix, verb; [
        patchDiffAddPrefix: "added",
        patchDiffUpdatePrefix: "updated",
        patchDiffDeletePrefix: "deleted",
        patchDiffMovePrefix: "moved",
    ])
    {
        if (!text.startsWith(prefix)) continue;
        const rest = text[prefix.length .. $];
        // Require the separator the writer emitted: a path may itself contain
        // a colon, so only a space or tab terminates the marker.
        if (rest.length == 0 || (rest[0] != ' ' && rest[0] != '\t')) continue;
        path = strip(rest);
        if (path.length == 0) return false;
        action = verb;
        return true;
    }
    return false;
}

unittest
{
    string action, path;
    assert(patchDiffSection("*** Add File: sub/new.txt", action, path) &&
        action == "added" && path == "sub/new.txt");
    assert(patchDiffSection("*** Update File: source/app.d", action, path) &&
        action == "updated" && path == "source/app.d");
    assert(patchDiffSection("*** Delete File: old.txt", action, path) &&
        action == "deleted" && path == "old.txt");
    assert(patchDiffSection("*** Move File: moved/target.txt", action, path) &&
        action == "moved" && path == "moved/target.txt");
    assert(!patchDiffSection("*** Add File:no-separator", action, path));
    assert(!patchDiffSection("+added line", action, path));
    assert(!patchDiffSection("@@ -1,1 +1,1 @@", action, path));
}

private ToolExecution runApplyPatch(string args, string workspace)
{
    import std.string : splitLines;

    struct PatchChange
    {
        string relativePath;
        string path;
        bool beforeExists;
        string before;
        bool afterExists;
        string after;
        bool includeInDiff;
        string diffBefore;
        string diffAfter;
        string sectionPrefix;
    }

    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;
    string patch;
    if (value.type == JSONType.object)
    {
        foreach (key; ["patch", "input", "text"])
        {
            if (auto field = key in value.object)
            {
                if (field.type == JSONType.string && field.str.length > 0)
                {
                    patch = field.str;
                    break;
                }
            }
        }
    }
    if (patch.length == 0)
        return ToolExecution("apply_patch",
            "Error: apply_patch requires a `patch` string.", true);

    patch = patch.replace("\r\n", "\n").replace("\r", "\n");
    auto lines = patch.splitLines();
    if (lines.length > 0 && lines[$ - 1].length == 0)
        lines = lines[0 .. $ - 1];

    // Locate the envelope; be lenient if the model omitted the markers.
    size_t bodyStart = 0;
    size_t bodyEnd = lines.length;
    foreach (index, line; lines)
        if (strip(line) == "*** Begin Patch")
        {
            bodyStart = index + 1;
            break;
        }
    for (size_t index = lines.length; index > 0; --index)
        if (strip(lines[index - 1]) == "*** End Patch")
        {
            bodyEnd = index - 1;
            break;
        }
    if (bodyStart > bodyEnd) bodyStart = bodyEnd;

    PatchChange[] changes;
    string[] failures;

    bool alreadyStaged(string path)
    {
        const comparable = comparableSearchPath(path);
        foreach (change; changes)
            if (comparableSearchPath(change.path) == comparable) return true;
        return false;
    }

    int stagedIndex(string path)
    {
        const comparable = comparableSearchPath(path);
        foreach (i, change; changes)
            if (comparableSearchPath(change.path) == comparable) return cast(int) i;
        return -1;
    }

    void stageChange(string relativePath, string path, bool beforeExists,
        string before, bool afterExists, string after,
        bool includeInDiff = true, string diffBefore = null,
        string diffAfter = null)
    {
        const previous = stagedIndex(path);
        if (previous >= 0)
        {
            changes[previous].after = after;
            changes[previous].diffAfter = diffAfter is null ? after : diffAfter;
            return;
        }
        PatchChange change;
        change.relativePath = relativePath;
        change.path = path;
        change.beforeExists = beforeExists;
        change.before = before;
        change.afterExists = afterExists;
        change.after = after;
        change.includeInDiff = includeInDiff;
        change.diffBefore = diffBefore is null ? before : diffBefore;
        change.diffAfter = diffAfter is null ? after : diffAfter;
        change.sectionPrefix = !beforeExists && afterExists ? patchDiffAddPrefix :
            beforeExists && afterExists ? patchDiffUpdatePrefix :
            patchDiffDeletePrefix;
        changes ~= change;
    }

    size_t cursor = bodyStart;
    while (cursor < bodyEnd)
    {
        const directive = strip(lines[cursor]);
        if (directive.length == 0)
        {
            ++cursor;
            continue;
        }
        if (directive.length >= "*** Add File:".length &&
            directive[0 .. "*** Add File:".length] == "*** Add File:")
        {
            const rel = strip(directive["*** Add File:".length .. $]);
            ++cursor;
            auto builder = appender!string();
            bool first = true;
            while (cursor < bodyEnd && !isPatchDirective(lines[cursor]))
            {
                const raw = lines[cursor];
                if (!first) builder.put("\n");
                first = false;
                builder.put(raw.length > 0 && raw[0] == '+' ? raw[1 .. $] : raw);
                ++cursor;
            }
            if (rel.length == 0)
            {
                failures ~= "Add File: path is empty";
                continue;
            }
            const path = resolveToolPath(rel, workspace);
            try
            {
                if (alreadyStaged(path))
                    failures ~= rel ~ ": duplicate patch section";
                else if (exists(path))
                    failures ~= rel ~ ": path already exists";
                else
                    stageChange(rel, path, false, "", true, builder.data);
            }
            catch (Exception error)
                failures ~= rel ~ ": " ~ error.msg;
            continue;
        }
        if (directive.length >= "*** Delete File:".length &&
            directive[0 .. "*** Delete File:".length] == "*** Delete File:")
        {
            const rel = strip(directive["*** Delete File:".length .. $]);
            ++cursor;
            if (rel.length == 0)
            {
                failures ~= "Delete File: path is empty";
                continue;
            }
            const path = resolveToolPath(rel, workspace);
            try
            {
                if (alreadyStaged(path))
                    failures ~= rel ~ ": duplicate patch section";
                else if (!exists(path) || !isFile(path))
                    failures ~= rel ~ ": file not found";
                else
                    stageChange(rel, path, true, readText(path), false, "");
            }
            catch (Exception error)
                failures ~= rel ~ ": " ~ error.msg;
            continue;
        }
        if (directive.length >= "*** Update File:".length &&
            directive[0 .. "*** Update File:".length] == "*** Update File:")
        {
            const rel = strip(directive["*** Update File:".length .. $]);
            ++cursor;
            string moveRel;
            if (cursor < bodyEnd)
            {
                const next = strip(lines[cursor]);
                if (next.length >= "*** Move to:".length &&
                    next[0 .. "*** Move to:".length] == "*** Move to:")
                {
                    moveRel = strip(next["*** Move to:".length .. $]);
                    ++cursor;
                }
            }
            if (rel.length == 0)
            {
                failures ~= "Update File: path is empty";
                while (cursor < bodyEnd && !isPatchDirective(lines[cursor]))
                    ++cursor;
                continue;
            }
            const path = resolveToolPath(rel, workspace);
            string movePath;
            if (moveRel.length > 0)
                movePath = resolveToolPath(moveRel, workspace);
            const staged = stagedIndex(path);
            if (staged >= 0 && (moveRel.length || !changes[staged].beforeExists ||
                !changes[staged].afterExists || !changes[staged].includeInDiff))
            {
                failures ~= rel ~ ": conflicting patch sections; combine updates before moving or deleting this path";
                while (cursor < bodyEnd && !isPatchDirective(lines[cursor]))
                    ++cursor;
                continue;
            }
            if (moveRel.length > 0 &&
                comparableSearchPath(movePath) == comparableSearchPath(path))
            {
                failures ~= rel ~ ": move destination is the same path";
                while (cursor < bodyEnd && !isPatchDirective(lines[cursor]))
                    ++cursor;
                continue;
            }
            if (moveRel.length > 0 &&
                (alreadyStaged(movePath) || exists(movePath)))
            {
                failures ~= moveRel ~ ": move destination already exists or " ~
                    "is used by another patch section";
                while (cursor < bodyEnd && !isPatchDirective(lines[cursor]))
                    ++cursor;
                continue;
            }
            if (!exists(path) || !isFile(path))
            {
                failures ~= rel ~ ": file not found";
                while (cursor < bodyEnd && !isPatchDirective(lines[cursor]))
                    ++cursor;
                continue;
            }
            string original;
            try original = staged >= 0 ? changes[staged].after : readText(path);
            catch (Exception error)
            {
                failures ~= rel ~ ": " ~ error.msg;
                while (cursor < bodyEnd && !isPatchDirective(lines[cursor]))
                    ++cursor;
                continue;
            }

            string content = original;
            size_t searchPos;
            bool hunkFailed;
            string failReason;
            string[] oldLines;
            string[] newLines;
            size_t hunkNumber;

            void flushHunk()
            {
                if (oldLines.length == 0 && newLines.length == 0) return;
                ++hunkNumber;
                const oldBlock = joinPatchLines(oldLines);
                const newBlock = joinPatchLines(newLines);
                // `content.indexOf` returns `ptrdiff_t` and -1 means "not
                // found". Keep it signed until it is known to be valid: mixing
                // it with the unsigned `searchPos` in one expression makes the
                // result `ulong`, so -1 becomes size_t.max, the `at < 0` test is
                // dead, and the slice below runs off the end into a
                // size_t.max-length concatenation (the msvcr120 `memcpy` access
                // violation). Check the signed result first, then widen.
                size_t at;
                size_t oldEnd;
                if (oldBlock.length == 0)
                {
                    at = searchPos;
                    oldEnd = searchPos;
                }
                else
                {
                    const found = content.indexOf(oldBlock, searchPos);
                    if (found < 0)
                    {
                        if (!findPatchContextIgnoringNewlines(content,
                            oldBlock, searchPos, at, oldEnd))
                        {
                            // Unique earlier context is safe even when hunks
                            // were supplied out of source order. Repeated
                            // earlier context requires a more precise anchor.
                            if (!findPatchContextIgnoringNewlines(content,
                                oldBlock, 0, at, oldEnd))
                            {
                                hunkFailed = true;
                                failReason = "hunk " ~ to!string(hunkNumber) ~
                                    ": patch context not found. Use the current file text as context.";
                                return;
                            }
                            size_t otherAt, otherEnd;
                            if (findPatchContextIgnoringNewlines(content,
                                oldBlock, at + 1, otherAt, otherEnd))
                            {
                                hunkFailed = true;
                                failReason = "hunk " ~ to!string(hunkNumber) ~
                                    ": ambiguous earlier patch context; include more surrounding lines.";
                                return;
                            }
                        }
                    }
                    else
                    {
                        at = cast(size_t) found;
                        oldEnd = at + oldBlock.length;
                    }
                }
                const replacement = content.indexOf("\r\n") >= 0
                    ? newBlock.replace("\n", "\r\n") : newBlock;
                content = content[0 .. at] ~ replacement ~
                    content[oldEnd .. $];
                searchPos = at + replacement.length;
                oldLines.length = 0;
                newLines.length = 0;
            }

            while (cursor < bodyEnd)
            {
                const raw = lines[cursor];
                if (isPatchDirective(raw)) break;
                const header = strip(raw);
                if (header.length >= 2 && header[0 .. 2] == "@@")
                {
                    if (header.length >= 4 && header[0 .. 4] == "@@ -")
                    {
                        hunkFailed = true;
                        failReason = "unified-diff hunk header is not accepted; use Codex '@@' with an optional context label.";
                        break;
                    }
                    flushHunk();
                    if (hunkFailed) break;
                    ++cursor;
                    continue;
                }
                if (raw.length == 0)
                {
                    ++cursor;
                    continue;
                }
                const marker = raw[0];
                if (marker == '\\')
                {
                    ++cursor;
                    continue;
                }
                const text = raw.length > 0 ? raw[1 .. $] : "";
                switch (marker)
                {
                    case ' ':
                        oldLines ~= text;
                        newLines ~= text;
                        break;
                    case '-':
                        oldLines ~= text;
                        break;
                    case '+':
                        newLines ~= text;
                        break;
                    default:
                        hunkFailed = true;
                        failReason = "unexpected patch line: " ~ raw;
                        break;
                }
                if (hunkFailed) break;
                ++cursor;
            }
            if (!hunkFailed) flushHunk();
            if (hunkFailed)
            {
                failures ~= rel ~ ": " ~ failReason;
                while (cursor < bodyEnd && !isPatchDirective(lines[cursor])) ++cursor;
                continue;
            }
            if (moveRel.length == 0)
                stageChange(rel, path, true, original, true, content);
            else
            {
                // Model a move as a source removal plus destination creation so
                // the existing transactional commit/rollback machinery covers
                // both paths. Only the destination contributes a content diff;
                // otherwise a pure rename would appear as deleting and adding
                // every line.
                stageChange(rel, path, true, original, false, "", false);
                stageChange(moveRel, movePath, false, "", true, content, true,
                    original, content);
                changes[$ - 1].sectionPrefix = patchDiffMovePrefix;
            }
            continue;
        }
        failures ~= "unexpected patch line: " ~ lines[cursor];
        ++cursor;
    }

    if (changes.length == 0 && failures.length == 0)
        return ToolExecution("apply_patch",
            "Error: no files were changed; the patch had no sections.", true);

    // A patch is one transaction: every section must validate before the first
    // file is touched. This prevents an early successful section from leaking
    // through when a later hunk has stale context or names a missing file.
    if (failures.length > 0)
    {
        auto rejected = appender!string();
        rejected.put("Patch not applied; validation failed and no files were changed:");
        foreach (failure; failures)
            rejected.put("\n- " ~ failure);
        rejected.put(applyPatchFormatHint);
        return ToolExecution("apply_patch", rejected.data, true);
    }

    string combinedDiff;
    int totalAdditions;
    int totalDeletions;
    foreach (change; changes)
    {
        if (!change.includeInDiff) continue;
        auto diff = computeTextDiff(change.diffBefore, change.diffAfter);
        totalAdditions += diff.additions;
        totalDeletions += diff.deletions;
        // Name the file before its hunks so the transcript can list one entry
        // per patched file with what changed, instead of one undifferentiated
        // run of hunks under the call's single header.
        combinedDiff ~= change.sectionPrefix ~ " " ~ change.relativePath ~ "\n";
        combinedDiff ~= diff.unified;
    }

    bool stateMatches(ref PatchChange change)
    {
        if (exists(change.path) != change.beforeExists) return false;
        if (!change.beforeExists) return true;
        return isFile(change.path) && readText(change.path) == change.before;
    }

    string[] createdDirectories;
    void ensureParent(string path)
    {
        string parent = dirName(path);
        string[] missing;
        while (parent.length > 0 && !exists(parent))
        {
            missing ~= parent;
            const next = dirName(parent);
            if (next == parent) break;
            parent = next;
        }
        if (missing.length > 0)
        {
            mkdirRecurse(dirName(path));
            foreach (directory; missing)
                if (!createdDirectories.canFind(directory))
                    createdDirectories ~= directory;
        }
    }

    size_t attempted;
    string commitFailure;
    foreach (index, ref change; changes)
    {
        try
        {
            if (!stateMatches(change))
            {
                commitFailure = change.relativePath ~
                    ": file changed while the patch was being prepared";
                break;
            }
        }
        catch (Exception error)
        {
            commitFailure = change.relativePath ~ ": " ~ error.msg;
            break;
        }

        attempted = index + 1;
        try
        {
            if (change.afterExists)
            {
                ensureParent(change.path);
                write(change.path, change.after);
            }
            else
                remove(change.path);
        }
        catch (Exception error)
        {
            commitFailure = change.relativePath ~ ": " ~ error.msg;
            break;
        }
    }

    if (commitFailure.length > 0)
    {
        string[] rollbackFailures;
        for (size_t index = attempted; index > 0; --index)
        {
            auto change = changes[index - 1];
            try
            {
                if (change.beforeExists)
                {
                    if (dirName(change.path).length > 0)
                        mkdirRecurse(dirName(change.path));
                    write(change.path, change.before);
                }
                else if (exists(change.path))
                    remove(change.path);
            }
            catch (Exception error)
                rollbackFailures ~= change.relativePath ~ ": " ~ error.msg;
        }
        // Remove newly-created empty directories. Repeated passes also remove
        // parents shared by multiple added files once their children are gone.
        foreach (_; 0 .. createdDirectories.length)
            foreach (directory; createdDirectories)
                if (isDir(directory)) collectException(rmdir(directory));

        auto rejected = appender!string();
        rejected.put("Patch commit failed: " ~ commitFailure ~ ".");
        if (rollbackFailures.length == 0)
            rejected.put(" All attempted file changes were rolled back.");
        else
        {
            rejected.put(" Rollback also failed:");
            foreach (failure; rollbackFailures)
                rejected.put("\n- " ~ failure);
        }
        return ToolExecution("apply_patch", rejected.data, true);
    }

    auto builder = appender!string();
    builder.put("Applied patch to " ~ to!string(changes.length) ~
        (changes.length == 1 ? " path" : " paths") ~ " (+" ~
        to!string(totalAdditions) ~ " -" ~ to!string(totalDeletions) ~ ").");
    ToolExecution result;
    result.name = "apply_patch";
    result.output = builder.data;
    result.additions = totalAdditions;
    result.deletions = totalDeletions;
    result.diff = combinedDiff;
    result.failed = false;
    return result;
}

/// The D-native `update_plan` tool: validate the model's plan submission. The
/// conversation owner merges and renders it; a standalone call has no live plan
/// to reconcile with, so it only reports the submission.
private ToolExecution runUpdatePlan(string args, string workspace)
{
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;
    if (value.type != JSONType.object)
        return ToolExecution("update_plan",
            "Error: update_plan requires a `plan` array.", true);
    if (!("plan" in value.object))
    {
        foreach (key; ["work_items", "work_context", "objective", "constraints", "decisions"])
            if (key in value.object) return ToolExecution("update_plan", "Plan updated; checklist retained. Work records and context will be reconciled with the current task.", false);
        return ToolExecution("update_plan", "Error: provide plan, work_items, work_context or task metadata.", true);
    }
    import auroraopencode.taskflow : planShapeError;
    const shapeError = planShapeError(value);
    if (shapeError.length) return ToolExecution("update_plan", shapeError, true);
    // The conversation owner reconciles the submission against the live plan:
    // it merges omitted rows, cites receipts and records work items. Rendering
    // a numbered list here could assert an order the owner never applied, so a
    // standalone call only reports the submission.
    return ToolExecution("update_plan",
        "Plan patch submitted for validation against the current task.", false);
}

/// The D-native `move` tool: rename one file/directory or move a batch into an
/// existing directory. All collisions are rejected before the first rename.
private ToolExecution runMove(string args, string workspace,
    ToolCancellation cancellation = null, ToolOutputObserver observer = null)
{
    const paths = resolveTransferPaths(args, workspace, "move");
    if (paths.error.length > 0)
        return ToolExecution("move", "Error: " ~ paths.error, true);

    auto outcome = transferFiles(paths.sources, paths.targets, true,
        cancellation is null ? null : &cancellation.cancelled, observer);
    return ToolExecution("move", outcome.output, outcome.failed);
}

private ToolExecution runRename(string args, string workspace)
{
    const paths = resolveRenamePaths(args, workspace);
    if (paths.error.length > 0)
        return ToolExecution("rename", "Error: " ~ paths.error, true);
    try rename(paths.source, paths.target);
    catch (Exception error)
        return ToolExecution("rename", "Error: rename failed: " ~ error.msg,
            true);
    return ToolExecution("rename", "Renamed:\n- " ~ paths.source ~ " -> " ~
        paths.target, false);
}

private ToolExecution runCreateFolder(string args, string workspace)
{
    string validationError;
    const paths = resolveCreateFolderPaths(args, workspace, validationError);
    if (validationError.length > 0)
        return ToolExecution("create_folder", "Error: " ~ validationError,
            true);
    try mkdirRecurse(paths[$ - 1]);
    catch (Exception error)
    {
        string[] cleanupFailures;
        for (size_t index = paths.length; index > 0; --index)
        {
            const path = paths[index - 1];
            try
            {
                if (exists(path) && isDir(path)) rmdir(path);
            }
            catch (Exception cleanupError)
                cleanupFailures ~= path ~ ": " ~ cleanupError.msg;
        }
        auto message = "Error: could not create folder: " ~ error.msg;
        if (cleanupFailures.length > 0)
        {
            message ~= " Cleanup also failed:";
            foreach (failure; cleanupFailures) message ~= "\n- " ~ failure;
        }
        return ToolExecution("create_folder", message, true);
    }
    return ToolExecution("create_folder", "Created folder " ~ paths[$ - 1],
        false);
}

/// The D-native `copy` tool. A partially copied item or batch is removed on
/// failure; source paths are never modified.
private ToolExecution runCopy(string args, string workspace,
    ToolCancellation cancellation = null, ToolOutputObserver observer = null)
{
    const paths = resolveTransferPaths(args, workspace, "copy");
    if (paths.error.length > 0)
        return ToolExecution("copy", "Error: " ~ paths.error, true);

    auto outcome = transferFiles(paths.sources, paths.targets, false,
        cancellation is null ? null : &cancellation.cancelled, observer);
    return ToolExecution("copy", outcome.output, outcome.failed);
}

/// The D-native `remove` tool: deletes a file, or a directory tree. Accepts
/// `path` (or `filePath`, since models often reuse the read/write key).
private ToolExecution runRemove(string args, string workspace)
{
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;
    string pathArg;
    if (value.type == JSONType.object)
    {
        if (auto field = "path" in value.object)
            if (field.type == JSONType.string)
                pathArg = field.str;
        if (pathArg.length == 0)
            if (auto field = "filePath" in value.object)
                if (field.type == JSONType.string)
                    pathArg = field.str;
    }
    if (pathArg.length == 0)
        return ToolExecution("remove",
            "Error: remove requires a `path` argument.", true);
    const path = resolveToolPath(pathArg, workspace);
    if (!exists(path))
        return ToolExecution("remove", "Error: not found: " ~ path, true);
    try
    {
        if (isDir(path))
        {
            rmdirRecurse(path);
            return ToolExecution("remove",
                "Removed directory " ~ path, false);
        }
        if (isFile(path))
        {
            string previous;
            try
            {
                if (getSize(path) <= safetySnapshotFileLimit)
                {
                    const bytes = cast(ubyte[]) read(path, safetySnapshotFileLimit);
                    if (snapshotIsText(bytes)) previous = cast(string) bytes;
                }
            }
            catch (Exception) previous = "";
            auto diff = computeTextDiff(previous, "");
            remove(path);
            ToolExecution result;
            result.name = "remove";
            result.output = "Removed file " ~ path ~ " (+0 -" ~
                to!string(diff.deletions) ~ ").";
            result.deletions = diff.deletions;
            result.diff = diff.unified;
            return result;
        }
        return ToolExecution("remove",
            "Error: not a file or directory: " ~ path, true);
    }
    catch (Exception error)
        return ToolExecution("remove", "Error: could not remove: " ~
            error.msg, true);
}

/// Convert a glob pattern to a regular expression. `**` crosses directory
/// boundaries; `*` stays within one path segment. Path separators are treated
/// as `/` so patterns behave consistently on Windows.
private Regex!(char) globToRegex(string pattern)
{
    string translated;
    size_t index;
    while (index < pattern.length)
    {
        const ch = pattern[index];
        if (ch == '*')
        {
            const isDouble = index + 1 < pattern.length &&
                pattern[index + 1] == '*';
            const isTriple = isDouble && index + 2 < pattern.length &&
                pattern[index + 2] == '*';
            if (isTriple)
            {
                // `***` behaves like `**` at the end; treat as crossing.
                translated ~= `.*`;
                index += 3;
                continue;
            }
            if (isDouble && index + 2 < pattern.length &&
                (pattern[index + 2] == '/' || pattern[index + 2] == '\\'))
            {
                translated ~= `(?:.*/)?`;
                index += 3;
                continue;
            }
            if (isDouble)
            {
                translated ~= `.*`;
                index += 2;
                continue;
            }
            translated ~= `[^/]*`;
            ++index;
            continue;
        }
        if (ch == '?')
        {
            translated ~= `[^/]`;
            ++index;
            continue;
        }
        if (ch == '\\' || ch == '/')
        {
            translated ~= `/`;
            ++index;
            continue;
        }
        switch (ch)
        {
            case '.', '+', '(', ')', '[', ']', '{', '}', '^', '$', '|':
                translated ~= '\\';
                translated ~= ch;
                break;
            default:
                translated ~= ch;
                break;
        }
        ++index;
    }
    return regex("^" ~ translated ~ "$");
}

private ToolExecution runGlob(string args, string workspace, ToolCancellation cancellation = null,
    ToolOutputObserver observer = null)
{
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;
    string pattern;
    string pathArg;
    if (value.type == JSONType.object)
    {
        if (auto field = "pattern" in value.object)
            if (field.type == JSONType.string)
                pattern = field.str;
        if (auto field = "path" in value.object)
            if (field.type == JSONType.string)
                pathArg = field.str;
    }
    if (pattern.length == 0)
        return ToolExecution("glob",
            "Error: glob requires a `pattern` argument.", true);

    const root = pathArg.length > 0
        ? resolveToolPath(pathArg, workspace) : workspace;
    if (pathArg.length > 0 && isWorkspaceAncestor(root, workspace))
        return ToolExecution("glob", "Error: refusing to search a parent of " ~
            "the active workspace. Narrow `path` to the workspace, a " ~
            "subdirectory, or an explicitly named sibling repository.", true);
    if (!exists(root) || !isDir(root))
        return ToolExecution("glob", "Error: search directory not found: " ~
            root, true);
    const normalizedPattern = pattern.replace("\\", "/");
    Regex!(char) re;
    try re = globToRegex(normalizedPattern);
    catch (Exception error)
        return ToolExecution("glob", "Error: invalid pattern: " ~
            error.msg, true);

    long limit = 500, timeoutMs = 10000;
    if (auto field = "limit" in value.object) limit = field.integer;
    if (auto field = "timeout" in value.object) timeoutMs = field.integer;
    if (limit < 1 || limit > 1000 || timeoutMs < 1 || timeoutMs > 600000)
        return ToolExecution("glob", "Error: glob limit must be 1..1000 and timeout 1..600000 ms.", true);
    string[] matches;
    auto progress = new SearchReporter("Finding paths", root, pattern, "path glob", observer);
    progress.report(matches, true);
    bool capped, timedOut, stopped;
    string lastError;
    const deadline = MonoTime.currTime + timeoutMs.msecs;
    bool interrupted()
    {
        if (cancellation !is null && cancellation.cancelled()) stopped = true;
        if (MonoTime.currTime >= deadline) timedOut = true;
        return stopped || timedOut || capped;
    }
    void scan(string directory, size_t depth = 0)
    {
        if (interrupted()) return;
        if (depth > 256) { ++progress.value.errors; lastError = "Folder depth exceeds 256: " ~ directory; return; }
        ++progress.value.directories;
        progress.value.path = directory;
        progress.value.folder = directory;
        progress.report(matches);
        try foreach (entry; dirEntries(directory, SpanMode.shallow))
        {
            if (interrupted()) return;
            ++progress.value.entries;
            progress.value.path = entry.name;
            progress.value.folder = directory;
            progress.report(matches);
            if (entry.isSymlink) { ++progress.value.skippedLinks; continue; }
            if (entry.isFile) ++progress.value.files;
            string relative = entry.name;
            if (relative.length >= root.length &&
                relative[0 .. root.length] == root)
                relative = relative[root.length .. $];
            while (relative.length > 0 && (relative[0] == '\\' ||
                relative[0] == '/'))
                relative = relative[1 .. $];
            const rel = relative.replace("\\", "/");
            if (rel.length && !matchFirst(rel, re).empty)
            {
                matches ~= entry.name;
                progress.value.matches = matches.length;
                if (matches.length >= limit) { capped = true; return; }
            }
            else ++progress.value.skippedFiltered;
            if (entry.isDir) scan(entry.name, depth + 1);
        }
        catch (Exception error) { ++progress.value.errors; lastError = error.msg; }
    }
    scan(root);
    progress.value.terminal = true;
    progress.value.partial = capped || timedOut || stopped || progress.value.errors > 0;
    progress.value.phase = stopped ? "Search stopped — incomplete" : timedOut ? "Search timed out — incomplete" :
        capped ? "Result limit reached — incomplete" : progress.value.errors ? "Search finished with unreadable paths" : "Search complete";
    progress.report(matches, true);
    matches.sort();
    auto builder = appender!string();
    builder.put(searchProgressText(progress.value, false) ~ "\n");
    if (!matches.length) builder.put(progress.value.partial ? "No matches in the paths checked; search is incomplete.\n" : "No matches for: " ~ pattern ~ "\n");
    foreach (match; matches)
        builder.put(match ~ "\n");
    if (capped) builder.put("Results capped at " ~ to!string(limit) ~ "; raise limit or narrow the search.\n");
    if (timedOut) builder.put("Soft deadline reached; narrow path or increase timeout.\n");
    if (lastError.length) builder.put("Last traversal error: " ~ lastError ~ "\n");
    return ToolExecution("glob", truncateOutput(builder.data), stopped || timedOut || (progress.value.errors > 0 && !matches.length));
}

private bool grepIgnoredFile(string filePath)
{
    const ext = toLower(extension(filePath));
    switch (ext)
    {
        case ".exe", ".dll", ".pdb", ".obj", ".lib", ".o", ".a", ".so",
            ".dylib", ".bin", ".zip", ".7z", ".rar", ".gz", ".tar",
            ".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".pdf",
            ".mp3", ".mp4", ".wav", ".woff", ".woff2", ".ttf", ".otf",
            ".db", ".sqlite", ".class", ".jar", ".pyc":
            return true;
        default:
            return false;
    }
}

private string comparableSearchPath(string path)
{
    auto result = buildNormalizedPath(path).replace("\\", "/");
    while (result.length > 1 && result[$ - 1] == '/')
        result = result[0 .. $ - 1];
    version (Windows) result = result.toLower();
    return result;
}


/// Reject the especially dangerous case where a tool expands a project search
/// to one of its parent directories (for example, from one repository to the
/// directory containing every repository). Explicit sibling repositories and
/// precise files remain supported.
private bool isWorkspaceAncestor(string candidate, string workspace)
{
    const root = comparableSearchPath(candidate);
    const project = comparableSearchPath(workspace);
    return root.length > 0 && project.length > root.length &&
        project[0 .. root.length] == root && project[root.length] == '/';
}

/// Run `work` on a disposable daemon thread and wait at most `budget` for it,
/// returning true when it finished in time.
///
private ToolExecution runGrep(string args, string workspace,
    ToolCancellation cancellation = null, ToolOutputObserver observer = null)
{
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;
    string pattern;
    string include;
    string pathArg;
    string mode = "content";
    string outputFormat = "grouped";
    bool literal;
    bool includeGenerated;
    string searchScope = "auto";
    bool caseSensitive = true;
    size_t contextLines;
    size_t maxResults = 200;
    int timeoutMs = 10_000;
    if (value.type == JSONType.object)
    {
        if (auto field = "scope" in value.object)
            if (field.type == JSONType.string) searchScope = field.str;
        if (auto field = "includeGenerated" in value.object)
            includeGenerated = field.type == JSONType.true_;
        if (auto field = "pattern" in value.object)
            if (field.type == JSONType.string)
                pattern = field.str;
        if (auto field = "include" in value.object)
            if (field.type == JSONType.string)
                include = field.str;
        if (auto field = "path" in value.object)
            if (field.type == JSONType.string)
                pathArg = field.str;
        if (auto field = "mode" in value.object)
            if (field.type == JSONType.string)
                mode = toLower(field.str);
        if (auto field = "format" in value.object)
            if (field.type == JSONType.string) outputFormat = toLower(field.str);
        if (auto field = "literal" in value.object)
            literal = field.type == JSONType.true_;
        if (auto field = "caseSensitive" in value.object)
        {
            if (field.type == JSONType.true_) caseSensitive = true;
            else if (field.type == JSONType.false_) caseSensitive = false;
        }
        if (auto field = "context" in value.object)
            if (field.type == JSONType.integer)
            {
                auto requested = field.integer;
                if (requested < 0) requested = 0;
                if (requested > 20) requested = 20;
                contextLines = cast(size_t) requested;
            }
        if (auto field = "limit" in value.object)
            if (field.type == JSONType.integer)
            {
                auto requested = field.integer;
                if (requested < 1) requested = 1;
                if (requested > 1_000) requested = 1_000;
                maxResults = cast(size_t) requested;
            }
        if (auto field = "timeout" in value.object)
            if (field.type == JSONType.integer)
            {
                timeoutMs = cast(int) field.integer;
                if (timeoutMs < 1) timeoutMs = 1;
                if (timeoutMs > 600_000) timeoutMs = 600_000;
            }
    }
    if (searchScope != "auto" && searchScope != "contents")
        return ToolExecution("grep", "Error: scope must be auto or contents.", true);
    if (pattern.length == 0)
        return ToolExecution("grep",
            "Error: grep requires a `pattern` argument.", true);
    if (mode != "content" && mode != "files" && mode != "count")
        return ToolExecution("grep",
            "Error: grep `mode` must be content, files, or count.", true);
    if (outputFormat != "grouped" && outputFormat != "classic")
        return ToolExecution("grep", "Error: grep `format` must be grouped or classic.", true);

    const root = pathArg.length > 0
        ? resolveToolPath(pathArg, workspace) : workspace;
    if (pathArg.length > 0 && isWorkspaceAncestor(root, workspace))
        return ToolExecution("grep", "Error: refusing to search a parent of " ~
            "the active workspace. Narrow `path` to the workspace, a " ~
            "subdirectory, a specific file, or an explicitly named sibling " ~
            "repository.", true);
    if (!exists(root) || (!isDir(root) && !isFile(root)))
        return ToolExecution("grep", "Error: search path not found: " ~ root,
            true);

    const broadRoot = isDir(root) && comparableSearchPath(root) == comparableSearchPath(workspace);
    if (broadRoot && !narrowsSearchInclude(include) && searchScope == "auto")
    {
        auto choices = discoverProjectScopes(root, pattern, cancellation is null ? null : &cancellation.cancelled);
        if (cancellation !is null && cancellation.cancelled())
            return ToolExecution("grep", "Stopped: search scope discovery cancelled.", true);
        if (choices.length)
        {
            JSONValue result;
            result["status"] = "scope_selection";
            result["contentsSearched"] = false;
            result["scope"] = root;
            result["message"] = "Matching project folders found before scanning contents. Choose the relevant path and search there. These are directory hints, not content matches. For a deliberate cross-project content search, set scope=contents.";
            result["suggestedSearches"] = JSONValue.emptyArray;
            foreach (choice; choices)
            {
                auto next = JSONValue(value.object.dup);
                next["path"] = choice;
                next.object.remove("timeout");
                result["suggestedSearches"].array ~= next;
            }
            return ToolExecution("grep", result.toString(), false);
        }
        // Raising a root-wide deadline alone must not turn discovery into a
        // multi-minute monorepo scan. A chosen scope/filter can use more time.
        if (timeoutMs > 10_000) timeoutMs = 10_000;
    }

    Regex!(char) re;
    if (!literal)
    {
        try re = regex(pattern, caseSensitive ? "" : "i");
        catch (Exception error)
            return ToolExecution("grep", "Error: invalid pattern: " ~ error.msg,
                true);
    }
    const comparablePattern = caseSensitive ? pattern : toLower(pattern);

    bool lineMatches(string line)
    {
        if (!literal) return !matchFirst(line, re).empty;
        const candidate = caseSensitive ? line : toLower(line);
        return candidate.indexOf(comparablePattern) >= 0;
    }

    // Return matching lines (`path:line: text`) rather than just file paths, so
    // the model does not have to re-read every hit to see the surrounding code.
    // Files are streamed line-by-line, so a huge file never has to be loaded
    // whole just to find the first match. A match that spans multiple lines is
    // not reported (grep is line-based, matching ripgrep's default behaviour).
    enum size_t maxLineChars = 300;
    enum ulong maxRecursiveFileBytes = 8UL * 1024 * 1024;
    string[] hits;
    string[] previewHits;
    size_t totalMatches;
    size_t matchedFiles;
    bool capped;
    bool stopped;
    bool timedOut;
    bool inventoryLimited;
    auto progress = new SearchReporter("Discovering candidate files", root, pattern,
        (literal ? "literal" : "regex") ~ (caseSensitive ? ", case sensitive" : ", ignore case") ~
        (include.length ? ", include " ~ include : ""), observer);
    string lastError;
    void reportGrepProgress(bool force = false)
    {
        progress.value.matches = totalMatches;
        progress.report(previewHits, force);
    }
    reportGrepProgress(true);
    const deadline = MonoTime.currTime + timeoutMs.msecs;
    bool interrupted()
    {
        if (cancellation !is null && cancellation.cancelled()) stopped = true;
        if (MonoTime.currTime >= deadline) timedOut = true;
        return stopped || timedOut;
    }

    enum size_t maxCandidates = 100_000;
    enum size_t maxCandidatePathBytes = 32 * 1024 * 1024;
    string[] candidates;
    size_t candidatePathBytes;
    bool addCandidate(string filePath, bool explicitFile = false)
    {
        if (include.length && !fileMatchesInclude(baseName(filePath), include))
        { ++progress.value.skippedFiltered; return false; }
        if (!explicitFile)
        {
            if (grepIgnoredFile(filePath)) { ++progress.value.skippedBinary; return false; }
            try
            {
                if (getSize(filePath) > maxRecursiveFileBytes) { ++progress.value.skippedLarge; return false; }
            }
            catch (Exception error) { ++progress.value.errors; lastError = error.msg; return false; }
        }
        if (candidates.length >= maxCandidates || filePath.length > maxCandidatePathBytes - candidatePathBytes)
        { inventoryLimited = true; return true; }
        candidates ~= filePath;
        candidatePathBytes += filePath.length;
        progress.value.candidateFiles = candidates.length;
        return false;
    }

    bool discoverDirectory(string directory, size_t depth = 0)
    {
        if (interrupted()) return true;
        if (depth > 256) { ++progress.value.errors; lastError = "Folder depth exceeds 256: " ~ directory; return false; }
        ++progress.value.directories;
        progress.value.path = directory;
        progress.value.folder = directory;
        reportGrepProgress();
        try
        {
            foreach (entry; dirEntries(directory, SpanMode.shallow))
            {
                if (interrupted()) return true;
                ++progress.value.entries;
                progress.value.path = entry.name;
            progress.value.folder = directory;
                if (entry.isSymlink) ++progress.value.skippedLinks;
                else if (entry.isDir)
                {
                    if (!includeGenerated && generatedSearchDirectory(entry.name)) ++progress.value.skippedDirectories;
                    else if (discoverDirectory(entry.name, depth + 1)) return true;
                }
                else if (entry.isFile && addCandidate(entry.name)) return true;
                reportGrepProgress();
            }
        }
        catch (Exception error) { ++progress.value.errors; lastError = error.msg; }
        return interrupted();
    }

    bool scanFile(string filePath, bool explicitFile = false)
    {
        if (interrupted()) return true;
        bool processed;
        scope (exit)
        {
            if (processed) ++progress.value.processedFiles;
            reportGrepProgress();
        }
        progress.value.path = filePath;
        progress.value.folder = dirName(filePath);
        reportGrepProgress();
        // Files can grow or disappear after discovery. Keep the recursive size
        // policy and count a failed/skipped attempt as processed, with its reason.
        if (!explicitFile)
        {
            try
            {
                if (getSize(filePath) > maxRecursiveFileBytes)
                { ++progress.value.skippedLarge; processed = true; return false; }
            }
            catch (Exception error) { ++progress.value.errors; lastError = error.msg; processed = true; return false; }
        }
        File file;
        try
        {
            file = File(filePath, "rb");
            auto probe = file.rawRead(new ubyte[8192]);
            if (probe.canFind(cast(ubyte) 0))
            {
                ++progress.value.skippedBinary;
                file.close();
                processed = true;
                return false;
            }
            file.seek(0);
        }
        catch (Exception error)
        {
            collectException(file.close());
            ++progress.value.errors; lastError = error.msg; processed = true; return false;
        }
        ++progress.value.files;
        scope (exit) collectException(file.close());
        size_t lineNo;
        size_t fileMatches;
        struct ContextLine
        {
            size_t number;
            string text;
        }
        ContextLine[] before;
        size_t afterRemaining;
        size_t lastEmittedLine;

        void emitLine(size_t number, string display, bool matched)
        {
            if (!lastEmittedLine && outputFormat == "grouped") hits ~= "File: " ~ filePath;
            if (lastEmittedLine > 0 && number > lastEmittedLine + 1)
                hits ~= "--";
            hits ~= (outputFormat == "classic" ? filePath ~ (matched ? ":" : "-") : "") ~ to!string(number) ~
                (matched ? ": " : "- ") ~ display;
            if (matched)
            {
                previewHits ~= filePath ~ ":" ~ to!string(number) ~ ": " ~ display;
                if (previewHits.length > 8) previewHits = previewHits[$ - 8 .. $].dup;
            }
            lastEmittedLine = number;
        }
        try
        {
            foreach (line; file.byLine())
            {
                ++lineNo;
                ++progress.value.lines;
                progress.value.bytes += line.length;
                if ((lineNo & 255) == 0) reportGrepProgress();
                if ((lineNo & 255) == 0 && MonoTime.currTime >= deadline)
                {
                    timedOut = true;
                    return true;
                }
                if ((lineNo & 255) == 0 && cancellation !is null &&
                    cancellation.cancelled())
                {
                    stopped = true;
                    return true;
                }
                string decodedLine = decodeBytesLenient(cast(const(ubyte)[]) line);
                while (decodedLine.length && (decodedLine[$ - 1] == '\r' || decodedLine[$ - 1] == '\n'))
                    decodedLine = decodedLine[0 .. $ - 1];
                const matched = lineMatches(decodedLine);
                string display = decodedLine;
                if (display.length > maxLineChars)
                    display = display[0 .. utf8SafeCut(
                        cast(const(ubyte)[]) display[0 .. maxLineChars])] ~ "…";
                while (display.length > 0 &&
                    (display[$ - 1] == '\n' || display[$ - 1] == '\r'))
                    display = display[0 .. $ - 1];
                if (!matched)
                {
                    if (mode == "content")
                    {
                        if (afterRemaining > 0)
                        {
                            emitLine(lineNo, display, false);
                            --afterRemaining;
                        }
                        else if (contextLines > 0)
                        {
                            before ~= ContextLine(lineNo, display);
                            if (before.length > contextLines)
                                before = before[$ - contextLines .. $];
                        }
                    }
                    continue;
                }

                ++fileMatches;
                ++totalMatches;
                if (mode == "files")
                {
                    processed = true; // This mode needs only the first match.
                    ++matchedFiles;
                    hits ~= filePath;
                    previewHits ~= filePath;
                    if (previewHits.length > 8) previewHits = previewHits[$ - 8 .. $].dup;
                    if (matchedFiles >= maxResults)
                    {
                        capped = true;
                        return true;
                    }
                    return false;
                }
                if (mode == "content")
                {
                    if (fileMatches == 1) ++matchedFiles;
                    foreach (context; before)
                        if (context.number > lastEmittedLine)
                            emitLine(context.number, context.text, false);
                    before.length = 0;
                    emitLine(lineNo, display, true);
                    afterRemaining = contextLines;
                    if (totalMatches >= maxResults)
                    {
                        capped = true;
                        return true;
                    }
                }
            }
        }
        catch (Exception error) { ++progress.value.errors; lastError = error.msg; }
        processed = true;
        if (mode == "count" && fileMatches > 0)
        {
            ++matchedFiles;
            hits ~= filePath ~ ": " ~ to!string(fileMatches) ~
                (fileMatches == 1 ? " matching line" : " matching lines");
            previewHits ~= hits[$ - 1];
            if (previewHits.length > 8) previewHits = previewHits[$ - 8 .. $].dup;
            if (matchedFiles >= maxResults)
            {
                capped = true;
                return true;
            }
        }
        return false;
    }

    const explicitFile = isFile(root);
    if (!interrupted())
    {
        if (explicitFile) addCandidate(root, true);
        else discoverDirectory(root);
    }
    if (!interrupted() && !inventoryLimited)
    {
        progress.value.totalsKnown = true;
        progress.value.phase = "Searching contents";
        progress.value.path = root;
        reportGrepProgress(true);
        foreach (filePath; candidates)
            if (scanFile(filePath, explicitFile)) break;
    }
    progress.value.terminal = true;
    progress.value.partial = timedOut || stopped || capped || inventoryLimited || progress.value.errors > 0;
    progress.value.phase = stopped ? "Search stopped — incomplete" : timedOut ?
        (progress.value.totalsKnown ? "Search paused at soft deadline — incomplete" : "Candidate discovery paused at soft deadline — incomplete") :
        inventoryLimited ? "Candidate discovery limit reached — incomplete" : capped ? "Result limit reached — incomplete" :
        progress.value.errors ? "Search finished with unreadable paths" : "Search complete";
    reportGrepProgress(true);
    const summary = searchProgressText(progress.value, false) ~ "\n";
    if (timedOut)
    {
        auto report = appender!string();
        report.put("Paused: grep reached its " ~ to!string(timeoutMs) ~
            " ms soft deadline after scanning " ~
            to!string(progress.value.directories) ~ " directories, " ~
            to!string(progress.value.files) ~ " files, and " ~
            to!string(progress.value.lines) ~ " lines; found " ~
            to!string(totalMatches) ~ " matches so far. Contents are incomplete. " ~
            "Inspect the partial matches or choose a narrower path/include before retrying. " ~
            "Increasing the deadline alone repeats the same work.\n" ~ summary);
        string[] choices;
        if (isDir(root)) choices = discoverProjectScopes(root, pattern, cancellation is null ? null : &cancellation.cancelled);
        if (!choices.length && isDir(root))
            foreach (folder; ["source", "src", "docs", "tests", "lib", "include"])
                if (exists(buildPath(root, folder)) && isDir(buildPath(root, folder))) choices ~= buildPath(root, folder);
        if (!choices.length && candidates.length)
            choices ~= candidates[0 .. (candidates.length < 3 ? candidates.length : 3)];
        foreach (choice; choices)
        {
            auto next = JSONValue(value.object.dup);
            next["path"] = choice;
            next.object.remove("timeout");
            report.put("Suggested narrower search: " ~ next.toString() ~ "\n");
        }
        foreach (hit; hits) report.put(hit ~ "\n");
        return ToolExecution("grep", truncateOutput(report.data), true);
    }
    if (stopped)
        return ToolExecution("grep", "Stopped: grep cancelled.\n" ~ summary, true);
    auto builder = appender!string();
    builder.put(summary);
    if (inventoryLimited)
        return ToolExecution("grep", summary ~ "Candidate discovery exceeded 100000 files or 32 MiB of paths. " ~
            "Contents were not searched. Narrow `path` or `include` and retry.\n", true);
    if (!totalMatches) builder.put(progress.value.errors ?
        "No matches in the files checked; unreadable paths make this search incomplete.\n" : "No matches for: " ~ pattern ~ "\n");
    foreach (hit; hits)
        builder.put(hit ~ "\n");
    if (mode == "count")
        builder.put("Total: " ~ to!string(totalMatches) ~ " matching " ~
            (totalMatches == 1 ? "line" : "lines") ~ " in " ~
            to!string(matchedFiles) ~
            (matchedFiles == 1 ? " file.\n" : " files.\n"));
    if (capped)
        builder.put("(Results capped at " ~ to!string(maxResults) ~
            (mode == "content" ? " matching lines" : " matching files") ~
            " — raise `limit` or narrow the search.)\n");
    if (lastError.length) builder.put("Last read error: " ~ lastError ~ "\n");
    return ToolExecution("grep", truncateOutput(builder.data), progress.value.errors > 0 && totalMatches == 0);
}

private bool endsWith(string value, string suffix)
{
    return value.length >= suffix.length &&
        value[$ - suffix.length .. $] == suffix;
}

/// True when a file name satisfies the grep `include` filter. The filter is
/// documented as a glob (e.g. `*.d`), but a bare extension or suffix (`d`,
/// `.d`, `main.d`) is also accepted as a convenience. Matching against the
/// name (not the full path) means `*.d` works regardless of directory depth;
/// the previous suffix test only matched a literal `*.d` never found in a name.
private bool fileMatchesInclude(string fileName, string include)
{
    if (include.length == 0) return true;
    import std.path : CaseSensitive, globMatch;
    // Includes are file-name globs, not content regexes. The standard matcher
    // handles brace alternatives and character classes without recompiling a
    // regex for every candidate file.
    return globMatch!(CaseSensitive.yes)(fileName, include) || endsWith(fileName, include);
}

// Optional project-local post-edit automation. A workspace opts in by adding
// `.aurora/hooks.json` with a `postEdit` array. Commands are argv arrays and are
// launched directly; `{workspace}`, `{file}`, and `{files}` are expanded only
// when they occupy a complete argument, avoiding another quoting language.
private struct PostEditHook
{
    string name;
    string[] command;
    int timeoutMs = 120_000;
}

private struct PostEditHookConfig
{
    PostEditHook[] hooks;
    string error;
}

private PostEditHookConfig loadPostEditHooks(string workspace)
{
    PostEditHookConfig config;
    const path = buildPath(workspace, ".aurora", "hooks.json");
    if (!exists(path)) return config;
    JSONValue root;
    try root = parseJSON(readText(path));
    catch (Exception error)
    {
        config.error = path ~ ": " ~ error.msg;
        return config;
    }
    if (root.type != JSONType.object)
    {
        config.error = path ~ ": root must be an object";
        return config;
    }
    auto field = "postEdit" in root.object;
    if (field is null) return config;
    if (field.type != JSONType.array)
    {
        config.error = path ~ ": `postEdit` must be an array";
        return config;
    }
    foreach (index, item; field.array)
    {
        if (item.type != JSONType.object)
        {
            config.error = path ~ ": postEdit[" ~ to!string(index) ~
                "] must be an object";
            return config;
        }
        PostEditHook hook;
        if (auto name = "name" in item.object)
            if (name.type == JSONType.string) hook.name = name.str.strip();
        auto command = "command" in item.object;
        if (command is null || command.type != JSONType.array)
        {
            config.error = path ~ ": postEdit[" ~ to!string(index) ~
                "].command must be a non-empty string array";
            return config;
        }
        foreach (argument; command.array)
        {
            if (argument.type != JSONType.string)
            {
                config.error = path ~ ": postEdit[" ~ to!string(index) ~
                    "].command must contain only strings";
                return config;
            }
            hook.command ~= argument.str;
        }
        if (hook.command.length == 0 || hook.command[0].length == 0)
        {
            config.error = path ~ ": postEdit[" ~ to!string(index) ~
                "].command must not be empty";
            return config;
        }
        if (auto timeout = "timeout" in item.object)
            if (timeout.type == JSONType.integer)
            {
                auto requested = timeout.integer;
                if (requested < 1) requested = 1;
                if (requested > 600_000) requested = 600_000;
                hook.timeoutMs = cast(int) requested;
            }
        if (hook.name.length == 0) hook.name = hook.command[0];
        config.hooks ~= hook;
    }
    return config;
}

private string[] expandPostEditCommand(const ref PostEditHook hook,
    string workspace, const(string)[] targets)
{
    string[] files;
    foreach (target; targets)
        if (exists(target) && isFile(target)) files ~= target;
    string[] argv;
    foreach (argument; hook.command)
    {
        if (argument == "{workspace}") argv ~= workspace;
        else if (argument == "{file}")
        {
            if (files.length > 0) argv ~= files[0];
        }
        else if (argument == "{files}") argv ~= files;
        else argv ~= argument;
    }
    return argv;
}

private void runPostEditHooks(const(PostEditHook)[] hooks, string workspace,
    const(string)[] targets, ToolCancellation cancellation,
    ref ToolExecution result, ToolOutputObserver observer = null)
{
    size_t passed;
    foreach (hook; hooks)
    {
        auto argv = expandPostEditCommand(hook, workspace, targets);
        if (argv.length == 0)
        {
            result.failed = true;
            result.output ~= "\nPost-edit hook '" ~ hook.name ~
                "' had no command after placeholder expansion.";
            break;
        }
        auto outcome = runProcess(argv, workspace, hook.timeoutMs,
            "post-edit hook", cancellation, observer);
        if (outcome[1])
        {
            result.failed = true;
            result.output ~= "\nPost-edit hook '" ~ hook.name ~
                "' failed after the file change succeeded:\n" ~ outcome[0];
            break;
        }
        ++passed;
    }
    if (passed > 0 && passed == hooks.length)
        result.output ~= "\nPost-edit hooks: " ~ to!string(passed) ~
            " passed.";
    result.output = truncateOutput(result.output);
}

/// Execute a single tool call against the workspace directory and record how
/// long it took. The result is a plain-text string ready to be fed back to the
/// model as a `tool` message. A view_image result additionally carries pixels
/// out-of-band so the UI can attach them after the batch's tool messages.
private bool sourceGitResolutionCommand(const OpenCodeToolCall call, const ref JSONValue input)
{
    if (call.name != "run" || input.type != JSONType.object) return false;
    const program = baseName(jsonString(input, "program")).toLower();
    if (program != "git" && program != "git.exe") return false;
    auto values = "args" in input.object;
    if (values is null || values.type != JSONType.array || !values.array.length) return false;
    string[] args;
    foreach (value; values.array)
    {
        if (value.type != JSONType.string) return false;
        args ~= value.str;
    }
    while (args.length >= 3 && args[0] == "-c")
    {
        if (!args[1].startsWith("user.name=") && !args[1].startsWith("user.email=") && args[1] != "core.editor=true") return false;
        args = args[2 .. $];
    }
    if (["add", "status", "diff", "show", "rev-parse", "ls-files"].canFind(args[0])) return true;
    if (args[0] == "stash" && args.length >= 2 && ["apply", "show", "list"].canFind(args[1])) return true;
    if (args[0] == "commit") return args.length == 2 && args[1] == "--no-edit";
    return args.length == 2 && ["merge", "rebase", "cherry-pick", "revert"].canFind(args[0]) &&
        ["--continue", "--abort"].canFind(args[1]);
}

/// The executable a `run` payload names. Empty for shells (whose command line is
/// a program of its own) and for inputs that name no program.
private string commandProgram(const OpenCodeToolCall call, JSONValue input)
{
    if (call.name != "run" || input.type != JSONType.object) return "";
    try return jsonString(input, "program");
    catch (Exception) return "";
}

/// Programs that can rewrite, build or version-control a checkout. A command
/// line that merely hands a repository path to any other program is a read: a
/// viewer, player or converter opening a model or asset under the repository is
/// not a source mutation and may be launched in the background.
private bool sourceMutatingProgram(string program)
{
    // An unknown launcher gets the conservative answer.
    if (program.length == 0) return true;
    auto name = baseName(program).toLower();
    if (name.length > 4 && name[$ - 4 .. $] == ".exe")
        name = name[0 .. $ - 4];
    switch (name)
    {
        case "git": case "dub": case "dmd": case "ldc2": case "ldmd2":
        case "rdmd": case "gdc": case "make": case "cmake": case "ninja":
        case "msbuild": case "cargo": case "rustc": case "go": case "dotnet":
        case "npm": case "npx": case "yarn": case "pnpm": case "node":
        case "python": case "python3": case "py": case "pip": case "pip3":
        case "perl": case "ruby": case "php": case "java": case "mvn":
        case "gradle": case "pwsh": case "powershell": case "bash": case "sh":
        case "zsh": case "cmd": case "cp": case "mv": case "rm": case "del":
            return true;
        default:
            return false;
    }
}

/// How the runner classifies one tool call against the developer checkout.
/// Split out so the classification itself is inspectable (contracts fixtures
/// assert on the flags instead of guessing from a refusal message).
public struct SourceCommandClassification
{
    /// Explicit write targets that resolve inside the checkout.
    string[] targets;
    /// The command runs with its working directory inside the checkout.
    bool workingDir;
    /// The command's own program lives in the checkout.
    bool program;
    /// A build/VCS tool is handed the checkout path.
    bool mutatingTool;

    bool mutation() const
    {
        return targets.length > 0 || workingDir || program || mutatingTool;
    }
}

/// Classify one call against `developerSource`.
///
/// A command that only *reads* a path inside the checkout is not a source
/// mutation: launching a viewer, player or converter on a model or asset that
/// happens to live in the repository writes somewhere else. A command counts as
/// one when its working directory or its own program lives in the checkout, or
/// when a build/VCS tool is pointed at it. Shells stay strict because their
/// command line can do anything.
public SourceCommandClassification classifySourceCommand(string developerSource,
    string operationDir, string workspace, string[] targets,
    in OpenCodeToolCall call, JSONValue input, bool command)
{
    SourceCommandClassification result;
    const sourceIdentity = checkoutIdentity(developerSource);
    foreach (path; targets)
        if (checkoutIdentity(path) == sourceIdentity) result.targets ~= path;
    if (!command) return result;
    result.workingDir = checkoutIdentity(operationDir) == sourceIdentity;
    if (result.workingDir) return result;
    const program = commandProgram(call, input);
    if (program.length > 0)
    {
        // Only a program that really exists inside the checkout makes this a
        // source command. A bare command name resolves against the workspace to
        // a path that names no file at all, so it cannot be a source binary.
        const resolved = resolveToolPath(program, workspace);
        result.program = resolved.length > 0 && exists(resolved) &&
            checkoutIdentity(resolved) == sourceIdentity;
        if (result.program) return result;
    }
    if (sourceMutatingProgram(program))
        // Compare resolved paths instead of raw text: a command line may carry
        // an 8.3 short name, a relative path or mixed separators and still point
        // into the checkout.
        foreach (candidate; jsonPathCandidates(input))
            if (checkoutIdentity(resolveToolPath(candidate, workspace)) ==
                sourceIdentity)
            {
                result.mutatingTool = true;
                break;
            }
    return result;
}

/// Every string in a tool payload that looks like a path, so a command line is
/// judged by what it names instead of by its raw text.
private string[] jsonPathCandidates(JSONValue value)
{
    string[] found;
    switch (value.type)
    {
        case JSONType.object:
            foreach (key, child; value.object)
                found ~= jsonPathCandidates(child);
            break;
        case JSONType.array:
            foreach (child; value.array) found ~= jsonPathCandidates(child);
            break;
        case JSONType.string:
            const text = value.str;
            if (text.indexOf('\\') >= 0 || text.indexOf('/') >= 0 ||
                text.indexOf(':') >= 0)
                found ~= text;
            break;
        default:
            break;
    }
    return found;
}

private ToolExecution runTrackedCheck(string name, string arguments, string workspace,
    ToolCancellation cancellation, ToolOutputObserver observer)
{
    import auroraopencode.verificationrecipe : runVerificationRecipe, VerificationRun;
    import auroraopencode.workspacefingerprint : workspaceFingerprint;
    const observedRoot = checkoutIdentity(workspace);
    const beforeWorkspace = workspaceFingerprint(observedRoot,
        cancellation is null ? null : &cancellation.cancelled);
    auto recipe = runVerificationRecipe(arguments, workspace,
        (JSONValue command) {
            const step = runProgramTool(command.toString(), workspace, cancellation, observer, true);
            return VerificationRun(step.output, step.failed,
                step.verification.exitCode == int.min,
                step.verification.workspace.length ? step.verification.check : "");
        }, cancellation is null ? null : &cancellation.cancelled, observer);
    auto verified = ToolExecution(name, recipe.output, !recipe.passed);
    verified.images = recipe.images;
    verified.verification = VerificationEvidence(recipe.check.length ? recipe.check : "verify:",
        workspace, 0, recipe.passed, recipe.passed ? 0 : 1);
    if (!recipe.passed && beforeWorkspace.length)
    {
        verified.workspaceUnchanged = beforeWorkspace == workspaceFingerprint(observedRoot,
            cancellation is null ? null : &cancellation.cancelled);
        verified.workspaceObservationOnly = verified.workspaceUnchanged;
    }
    return verified;
}

public ToolExecution executeTool(const OpenCodeToolCall call,
    string workspace, ToolCancellation cancellation = null,
    ChangeContext changeContext = ChangeContext.init,
    ToolOutputObserver observer = null)
{
    const started = MonoTime.currTime;
    ToolExecution result;
    try
    {
        if (cancellation !is null && cancellation.cancelled())
            return ToolExecution(call.name, "Stopped: tool cancelled before it started.", true);
        if (changeContext.desktopRestricted && call.name == "computer")
            return ToolExecution(call.name, "Desktop input is disabled by the user's restriction. Continue using source and non-desktop tools.", true);
        import auroraopencode.isolation : isolatedToolError;
        const isolationError = isolatedToolError(call.name, call.arguments, workspace);
        if (isolationError.length) return ToolExecution(call.name, isolationError, true);
        // experimental: planmode - the user armed Plan mode for this
        // conversation, so nothing may change until the plan is approved.
        if (changeContext.planMode && planBlocksTool(call.name, call.arguments))
            return ToolExecution(call.name, planModeRefusal(call.name), true);

        const developerSource = changeContext.developerCaptured ? changeContext.developer.source : developerToolSourceDirectory();
        auto targets = mutationTargetPaths(call, workspace);
        auto leasePaths = targets.dup;
        const control = call.name == "calculate" || call.name == "process" || call.name == "tool_status" ||
            call.name == "update_plan" || call.name == "update_subplan" ||
            call.name == "goal_complete" || call.name == "task" || call.name == "open" ||
            call.name == "retire_images" || call.name == "task_blocker" ||
            call.name == "request_input" || call.name == "assign" ||
            call.name == "ask_user" || call.name == "finish";
        JSONValue input;
        try input = parseJSON(call.arguments); catch (Exception) {}
        auto operationDir = workspace;
        if (input.type == JSONType.object)
        {
            const workdir = jsonString(input, "workdir");
            if (workdir.length) operationDir = resolveToolPath(workdir, workspace);
            foreach (key; ["filePath", "path"])
            {
                const path = jsonString(input, key);
                if (path.length && !targets.length && developerSource.length &&
                    !checkoutObserver(call.name, call.arguments) &&
                    checkoutIdentity(resolveToolPath(path, workspace)) == checkoutIdentity(developerSource))
                    leasePaths ~= developerSource;
            }
        }
        const command = call.name == "run" || call.name == "bash";
        if (!control && (targets.length || command || call.name == "sync" || call.name == "rebuild"))
            leasePaths ~= operationDir;
        else if (!control && !checkoutObserver(call.name, call.arguments) && developerSource.length &&
            checkoutIdentity(operationDir) == checkoutIdentity(developerSource))
            leasePaths ~= developerSource;
        if (developerSource.length && (command || call.name == "sync" || call.name == "rebuild"))
            leasePaths ~= developerSource;
        string[] identities;
        foreach (path; leasePaths)
        {
            const identity = checkoutIdentity(path);
            if (!identities.canFind(identity)) identities ~= identity;
        }
        identities.sort();
        CheckoutLease[] leases;
        scope (exit) foreach_reverse (lease; leases) lease.release();
        foreach (identity; identities)
            // Tool workspaces wait for a live source operation; Stop cancels
            // the wait. Developer UI operations keep their 45-second default.
            leases ~= new CheckoutLease(identity, cancellation is null ? null : &cancellation.cancelled, -1, observer);
        bool sourceMutation;
        string[] sourceTargets;
        SourceCommandClassification sourceClassification;
        if (developerSource.length)
        {
            sourceClassification = classifySourceCommand(developerSource,
                operationDir, workspace, targets, call, input, command);
            sourceTargets = sourceClassification.targets.dup;
            sourceMutation = sourceClassification.mutation();
        }
        if (sourceMutation)
        {
            const backgroundRequested = command &&
                input.type == JSONType.object && jsonBool(input, "background");
            const allowSourceBackground = call.name == "run" &&
                input.type == JSONType.object &&
                jsonBool(input, "allowSourceBackground");
            if (backgroundRequested && !allowSourceBackground)
                return ToolExecution(call.name,
                    "Error: Aurora source commands must run in the foreground so sync waits for the physical operation to finish.", true);
            if (backgroundRequested && allowSourceBackground &&
                (sourceClassification.mutatingTool ||
                    sourceClassification.targets.length > 0))
                return ToolExecution(call.name,
                    "Error: allowSourceBackground is only for non-mutating app launchers; build/VCS commands and source write targets must stay in the foreground.", true);
            if (changeContext.developerCaptured)
            {
                const blocked = sourceEditBlocked(changeContext.developer, sourceTargets, sourceGitResolutionCommand(call, input));
                if (blocked.length) return ToolExecution(call.name, "Error: " ~ blocked, true);
            }
            else if (developerSourceEditCheckHandler !is null)
            {
                const blocked = developerSourceEditCheckHandler(developerSource, sourceTargets,
                    sourceGitResolutionCommand(call, input));
                if (blocked.length)
                    return ToolExecution(call.name, "Error: " ~ blocked, true);
            }
        }
        if (filesystemTool(call.name))
        {
            auto hosted = runFilesystemTool(call, workspace, cancellation, observer);
            hosted.elapsedMs = (MonoTime.currTime - started).total!"msecs";
            return hosted;
        }
        if (call.name == "write" || call.name == "edit" ||
            call.name == "apply_patch" || call.name == "copy" ||
            call.name == "move" || call.name == "rename" ||
            call.name == "create_folder" || call.name == "remove" || call.name == "download" ||
            ((call.name == "archive" || call.name == "data") && targets.length))
        {
            // Multiple conversations may work in one project. Serialize workspace
            // mutations so two tool workers can never write/delete concurrently;
            // context-checked edit/patch calls then detect stale anchors cleanly.
            auto mutationLock = workspaceMutationLock(workspace);
            mutationLock.lock();
            scope (exit) mutationLock.unlock();
            // Stop may arrive while another conversation owns the workspace lock.
            if (cancellation !is null && cancellation.cancelled())
                return ToolExecution(call.name, "Stopped: tool cancelled before the file change.", true);
            const hookConfig = loadPostEditHooks(workspace);
            if (hookConfig.error.length > 0)
                return ToolExecution(call.name,
                    "Error: invalid post-edit hook configuration: " ~
                    hookConfig.error, true);
            string[] journalTargets;
            FileSnapshot[] before;
            if (changeContext.conversationId.length > 0 ||
                hookConfig.hooks.length > 0)
            {
                try
                {
                    journalTargets = mutationTargetPaths(call, workspace);
                    before = snapshotTargets(journalTargets, cancellation, observer);
                }
                catch (Exception error)
                    return ToolExecution(call.name,
                        "Error: could not create the safety snapshot: " ~
                        error.msg, true);
            }
            string pendingIntent;
            if (changeContext.conversationId.length)
                pendingIntent = persistNativeMutationIntent(call, workspace, changeContext, before);
            result = dispatchTool(call, workspace, cancellation, observer, changeContext);
            if (!result.failed && hookConfig.hooks.length > 0)
                runPostEditHooks(hookConfig.hooks, workspace, journalTargets,
                    cancellation, result, observer);
            if (changeContext.conversationId.length > 0)
            {
                try
                {
                    const after = snapshotTargets(journalTargets, cancellation, observer);
                    const transactionId = call.id.length > 0 ? call.id :
                        to!string(Clock.currTime.stdTime);
                    recordMutation(call, workspace, changeContext, before, after,
                        transactionId);
                    if (pendingIntent.length) retireNativeMutationIntent(pendingIntent);
                    foreach (item; after)
                        if (item.omitted.length)
                        {
                            result.output ~= "\nLarge-file contents were not duplicated into history. Automatic restore is unavailable for those paths.";
                            break;
                        }
                }
                catch (Exception error)
                    result.output ~= "\nWarning: the change was made, but its " ~
                        "safety snapshot could not be saved: " ~ error.msg;
            }
        }
        else
            result = dispatchTool(call, workspace, cancellation, observer, changeContext);
    }
    catch (Exception error)
        result = ToolExecution(call.name, "Error: tool execution failed: " ~ error.msg, true);
    // Microsecond precision then round to ms. An in-process edit can finish in
    // well under a millisecond; clamping to 1 keeps the label visible and
    // honest ("<1ms" would just be noise) instead of dropping it as 0.
    const usecs = cast(long) (MonoTime.currTime - started).total!"usecs";
    result.elapsedMs = usecs <= 1000 ? 1 : (usecs + 500) / 1000;
    return result;
}

private bool currentMatchesAfter(const ref ChangeRecord record)
{
    if (record.restoreUnavailable.length) return false;
    const present = exists(record.path);
    if (present != record.afterExists) return false;
    if (!present) return true;
    if (isDir(record.path) != record.afterDirectory) return false;
    if (record.afterDirectory) return true;
    if (!isFile(record.path)) return false;
    if (getSize(record.path) > safetySnapshotFileLimit) return false;
    if (record.afterBlob.length == 0 || !exists(record.afterBlob)) return false;
    return cast(ubyte[]) read(record.path) ==
        cast(ubyte[]) read(record.afterBlob);
}

/// Revert one journal row or every row from the same mutation transaction.
/// The current bytes must exactly match the recorded after-image, so later user
/// edits or another conversation's work can never be overwritten silently.
public ChangeRevertResult revertChangeRecord(string workspace, string recordId,
    bool wholeTransaction, ChangeContext context, bool wholeTurn = false)
{
    ChangeRevertResult result;
    auto mutationLock = workspaceMutationLock(workspace);
    mutationLock.lock();
    scope (exit) mutationLock.unlock();
    try
    {
        auto all = listChangeRecords(workspace);
        ChangeRecord* selected;
        foreach (ref record; all)
            if (record.id == recordId)
            {
                selected = &record;
                break;
            }
        if (selected is null)
        {
            result.message = "Change record was not found.";
            return result;
        }
        ChangeRecord[] targets;
        if (wholeTurn)
        {
            ChangeRecord[string] combined;
            string[] orderedPaths;
            foreach (record; all)
                if (record.conversationId == selected.conversationId &&
                    record.turnId == selected.turnId)
                {
                    if (record.path !in combined)
                    {
                        combined[record.path] = record;
                        combined[record.path].revertOf = record.id;
                        orderedPaths ~= record.path;
                    }
                    else
                    {
                        auto aggregate = &combined[record.path];
                        aggregate.afterExists = record.afterExists;
                        aggregate.afterDirectory = record.afterDirectory;
                        aggregate.afterHash = record.afterHash;
                        aggregate.afterBlob = record.afterBlob;
                        if (record.restoreUnavailable.length) aggregate.restoreUnavailable = record.restoreUnavailable;
                        aggregate.revertOf ~= "|" ~ record.id;
                    }
                }
            foreach (path; orderedPaths) targets ~= combined[path];
        }
        else if (wholeTransaction)
        {
            foreach (record; all)
                if (record.transactionId == selected.transactionId)
                    targets ~= record;
        }
        else
            targets = [*selected];
        foreach (record; targets)
            if (!currentMatchesAfter(record))
            {
                result.conflict = true;
                result.message = "Cannot revert because the path changed " ~
                    "after Aurora recorded it: " ~ record.path;
                return result;
            }

        FileSnapshot[] before;
        string[] paths;
        string[] revertIds;
        ChangeRecord[] directoriesToCreate;
        ChangeRecord[] filesToRestore;
        ChangeRecord[] filesToRemove;
        ChangeRecord[] directoriesToRemove;
        foreach (record; targets)
        {
            before ~= snapshotFile(record.path);
            paths ~= record.path;
            revertIds ~= record.revertOf.length > 0 ? record.revertOf :
                record.id;
            if (record.beforeExists)
            {
                if (record.beforeDirectory)
                    directoriesToCreate ~= record;
                else
                    filesToRestore ~= record;
            }
            else if (record.afterDirectory)
                directoriesToRemove ~= record;
            else
                filesToRemove ~= record;
        }
        sort!((a, b) => a.path.length < b.path.length)(directoriesToCreate);
        foreach (record; directoriesToCreate)
            if (!exists(record.path)) mkdirRecurse(record.path);
        foreach (record; filesToRestore)
        {
            if (record.beforeBlob.length == 0 || !exists(record.beforeBlob))
                throw new Exception("missing before snapshot for " ~ record.path);
            const parent = dirName(record.path);
            if (parent.length > 0) mkdirRecurse(parent);
            write(record.path, read(record.beforeBlob));
        }
        foreach (record; filesToRemove)
            if (exists(record.path) && isFile(record.path)) remove(record.path);
        sort!((a, b) => a.path.length > b.path.length)(directoriesToRemove);
        foreach (record; directoriesToRemove)
            if (exists(record.path) && isDir(record.path)) rmdir(record.path);
        const after = snapshotTargets(paths);
        OpenCodeToolCall revertCall;
        revertCall.id = "revert-" ~ recordId ~ "-" ~
            to!string(Clock.currTime.stdTime);
        revertCall.name = "revert";
        const transactionId = revertCall.id;
        recordMutation(revertCall, workspace, context, before, after,
            transactionId, revertIds);
        result.succeeded = true;
        result.files = cast(int) targets.length;
        result.message = "Reverted " ~ to!string(targets.length) ~
            (targets.length == 1 ? " path." : " paths.");
    }
    catch (Exception error)
        result.message = "Revert failed: " ~ error.msg;
    return result;
}

/// One path a restore would touch, with the action it would take and whether
/// the current bytes still match the recorded after-image. A preview built from
/// these keeps a folder or whole-set restore from being a blind action.
public struct ChangeRestorePath
{
    string path;
    string action;
    bool conflict;
}

private string changeRestoreAction(const ref ChangeRecord record)
{
    if (record.beforeExists)
        return record.beforeDirectory ? "create folder" : "restore";
    if (record.afterDirectory) return "remove folder";
    return record.afterExists ? "delete" : "none";
}

/// Collapse selected journal rows per path (earliest before-image, latest
/// after-image) so restoring a folder or a whole set touches each path once.
private ChangeRecord[] collapseChangeRecords(ChangeRecord[] all,
    const ref bool[string] wanted)
{
    ChangeRecord[string] combined;
    string[] orderedPaths;
    foreach (record; all)
    {
        if (record.id !in wanted) continue;
        if (record.path !in combined)
        {
            combined[record.path] = record;
            combined[record.path].revertOf = record.id;
            orderedPaths ~= record.path;
        }
        else
        {
            auto aggregate = &combined[record.path];
            aggregate.afterExists = record.afterExists;
            aggregate.afterDirectory = record.afterDirectory;
            aggregate.afterHash = record.afterHash;
            aggregate.afterBlob = record.afterBlob;
            if (record.restoreUnavailable.length) aggregate.restoreUnavailable = record.restoreUnavailable;
            aggregate.changeKind = record.changeKind;
            aggregate.revertOf ~= "|" ~ record.id;
        }
    }
    ChangeRecord[] targets;
    foreach (path; orderedPaths) targets ~= combined[path];
    return targets;
}

/// Preview restoring an explicit set of journal rows (a folder of files, a
/// whole turn, or any selection) without changing anything on disk.
public ChangeRestorePath[] planRevertRecords(string workspace,
    string[] recordIds)
{
    auto mutationLock = workspaceMutationLock(workspace);
    mutationLock.lock();
    scope (exit) mutationLock.unlock();
    bool[string] wanted;
    foreach (id; recordIds)
        if (id.length > 0) wanted[id] = true;
    auto targets = collapseChangeRecords(listChangeRecords(workspace), wanted);
    ChangeRestorePath[] plan;
    foreach (ref record; targets)
        plan ~= ChangeRestorePath(record.path, changeRestoreAction(record),
            !currentMatchesAfter(record));
    return plan;
}

/// Restore an explicit set of journal rows in one operation, collapsing repeat
/// edits per path. Paths whose current bytes no longer match the recorded
/// after-image are reported as conflicts; with `skipConflicts` (the default)
/// they are left untouched, so newer edits are kept instead of blocking the
/// rest of the restore.
public ChangeRevertResult revertChangeRecords(string workspace,
    string[] recordIds, ChangeContext context, bool skipConflicts = true)
{
    ChangeRevertResult result;
    auto mutationLock = workspaceMutationLock(workspace);
    mutationLock.lock();
    scope (exit) mutationLock.unlock();
    try
    {
        bool[string] wanted;
        foreach (id; recordIds)
            if (id.length > 0) wanted[id] = true;
        auto collapsed = collapseChangeRecords(listChangeRecords(workspace),
            wanted);
        ChangeRecord[] targets;
        string[] conflicts;
        foreach (ref record; collapsed)
        {
            if (!currentMatchesAfter(record))
            {
                if (!skipConflicts)
                {
                    result.conflict = true;
                    result.message = "Cannot restore because the path changed " ~
                        "after Aurora recorded it: " ~ record.path;
                    return result;
                }
                conflicts ~= record.path;
                continue;
            }
            targets ~= record;
        }
        if (targets.length == 0)
        {
            result.conflict = conflicts.length > 0;
            result.message = conflicts.length > 0 ?
                "Nothing restored: all " ~ to!string(conflicts.length) ~
                " path(s) changed after Aurora recorded them." :
                "Nothing to restore.";
            return result;
        }
        FileSnapshot[] before;
        string[] paths;
        string[] revertIds;
        ChangeRecord[] directoriesToCreate;
        ChangeRecord[] filesToRestore;
        ChangeRecord[] filesToRemove;
        ChangeRecord[] directoriesToRemove;
        foreach (record; targets)
        {
            before ~= snapshotFile(record.path);
            paths ~= record.path;
            revertIds ~= record.revertOf.length > 0 ? record.revertOf :
                record.id;
            if (record.beforeExists)
            {
                if (record.beforeDirectory) directoriesToCreate ~= record;
                else filesToRestore ~= record;
            }
            else if (record.afterDirectory) directoriesToRemove ~= record;
            else filesToRemove ~= record;
        }
        sort!((a, b) => a.path.length < b.path.length)(directoriesToCreate);
        foreach (record; directoriesToCreate)
            if (!exists(record.path)) mkdirRecurse(record.path);
        foreach (record; filesToRestore)
        {
            if (record.beforeBlob.length == 0 || !exists(record.beforeBlob))
                throw new Exception("missing before snapshot for " ~ record.path);
            const parent = dirName(record.path);
            if (parent.length > 0) mkdirRecurse(parent);
            write(record.path, read(record.beforeBlob));
        }
        foreach (record; filesToRemove)
            if (exists(record.path) && isFile(record.path)) remove(record.path);
        sort!((a, b) => a.path.length > b.path.length)(directoriesToRemove);
        foreach (record; directoriesToRemove)
            if (exists(record.path) && isDir(record.path)) rmdir(record.path);
        const after = snapshotTargets(paths);
        OpenCodeToolCall revertCall;
        revertCall.id = "restore-" ~ to!string(Clock.currTime.stdTime);
        revertCall.name = "revert";
        recordMutation(revertCall, workspace, context, before, after,
            revertCall.id, revertIds);
        result.succeeded = true;
        result.files = cast(int) targets.length;
        result.message = "Restored " ~ to!string(targets.length) ~
            (targets.length == 1 ? " path" : " paths");
        if (conflicts.length > 0)
            result.message ~= " (" ~ to!string(conflicts.length) ~
                " kept, changed since recorded)";
        result.message ~= ".";
    }
    catch (Exception error)
        result.message = "Restore failed: " ~ error.msg;
    return result;
}

public string changeRecordDiff(const ref ChangeRecord record)
{
    if (record.restoreUnavailable.length) return record.restoreUnavailable ~
        "\n\nBefore: " ~ record.beforeHash ~ "\nAfter: " ~ record.afterHash;
    try
    {
        if (record.beforeDirectory || record.afterDirectory)
        {
            if (!record.beforeExists && record.afterDirectory)
                return "Folder created: " ~ record.path;
            if (record.beforeDirectory && !record.afterExists)
                return "Folder deleted: " ~ record.path;
            return "Folder changed: " ~ record.path;
        }
        ubyte[] before;
        ubyte[] after;
        if (record.beforeExists && exists(record.beforeBlob))
            before = cast(ubyte[]) read(record.beforeBlob);
        if (record.afterExists && exists(record.afterBlob))
            after = cast(ubyte[]) read(record.afterBlob);
        if (!snapshotIsText(before) || !snapshotIsText(after))
            return "Binary snapshot\n\nBefore: " ~ record.beforeHash ~
                "\nAfter:  " ~ record.afterHash ~
                "\n\nExact bytes are preserved and can be reverted, but a " ~
                "text diff is not available.";
        const diff = computeTextDiff(cast(string) before, cast(string) after);
        return "--- before\n+++ after\n" ~ diff.unified;
    }
    catch (Exception error)
        return "Could not load snapshot diff: " ~ error.msg;
}

/// The host application installs this to run its rebuild-and-relaunch flow.
/// The tool worker thread calls it, so it must only record the request; the
/// application performs the rebuild (which persists state and closes the
/// window) on its own UI thread. Returns false when a rebuild cannot be
/// started: none registered, one already pending, or the running app cannot
/// locate its own package to build.
///
/// `__gshared` is required: the app installs the handler on the UI thread but
/// the tool runs on a worker thread, and a plain module-level variable is
/// thread-local in D, so the worker would otherwise read its own null copy.
public __gshared bool delegate(string reason) rebuildRequestHandler;

/// Read-only host preflight. A nonempty explanation stops the rebuild and is
/// returned to the agent so it can sync and resolve conflicts before retrying.
public __gshared string delegate() rebuildSourceCheckHandler;

/// The host application installs this to run an Aurora-source sync-and-reapply
/// against the folder it has configured. The tool worker thread calls it and
/// blocks on the result, so it returns the outcome text directly: whether the
/// source is up to date, how many upstream commits were applied, or that a
/// conflict needs resolving.
public __gshared string delegate(string arguments) syncRequestHandler;

/// Bridge the model's `rebuild` request to the host application. The tool
/// performs no build itself: `dub` cannot replace the running image, so only
/// the app can drive the detached-helper flow. Returns a clear result either
/// way so the model is never left believing a rebuild happened when it did not.
private ToolExecution runRebuildTool(string arguments, string workspace, ChangeContext context)
{
    if (rebuildRequestHandler is null)
        return ToolExecution("rebuild",
            "Error: the rebuild tool is only available inside the Aurora " ~
            "OpenCode application, where a rebuild handler is registered.", true);
    string reason;
    try
    {
        auto root = parseJSON(arguments);
        if (root.type == JSONType.object)
            if (auto field = "reason" in root.object)
                if (field.type == JSONType.string) reason = field.str;
    }
    catch (Exception) {}
    const developerSource = developerToolSourceDirectory();
    const ownsPackage = isAuroraProject(workspace) ||
        isAuroraProject(buildPath(workspace, "aurora-opencode-pro")) ||
        isAuroraProject(findBuildDirectory(buildPath(workspace, "source-probe.exe")));
    if ((developerSource.length > 0 && !isRebuildWorkspace(workspace, developerSource)) ||
        (!developerSource.length && !ownsPackage))
        return ToolExecution("rebuild",
            "Error: `rebuild` only applies to Aurora OpenCode's own source " ~
            "(the `aurora-opencode-pro` package) that is running this " ~
            "conversation. This workspace is the general Aurora project or " ~
            "another Aurora app, so build and test that project directly " ~
            "instead of rebuilding Aurora OpenCode.", true);
    if (context.developerCaptured)
    {
        const blocked = sourceRebuildBlocked(context.developer);
        if (blocked.length) return ToolExecution("rebuild", "Error: " ~ blocked, true);
    }
    else if (rebuildSourceCheckHandler !is null)
    {
        const blocked = rebuildSourceCheckHandler();
        if (blocked.length > 0)
            return ToolExecution("rebuild", "Error: " ~ blocked, true);
    }
    if (!rebuildRequestHandler(reason))
        return ToolExecution("rebuild",
            "Rebuild was not started: a rebuild is already pending, or the " ~
            "running app is not built from its own source package.", true);
    return ToolExecution("rebuild",
        "Rebuild and relaunch started (this tool runs `dub build`; do not " ~
        "build or restart the app yourself). The app will persist this " ~
        "conversation, close, run `dub build`, relaunch, and continue here. " ~
        "If the build fails to compile, the app relaunches the previous " ~
        "binary and reports the compiler errors in the resumed conversation " ~
        "so you can fix them and call the rebuild tool again.");
}

/// Bridge the model's `sync` request to the host application, which performs
/// the fetch/reapply against the configured Aurora source folder and returns
/// the outcome.
private ToolExecution runSyncTool(string arguments, ChangeContext context)
{
    if (context.developerCaptured)
    {
        const output = syncCapturedSource(context.developer, arguments);
        return ToolExecution("sync", output, output.startsWith("Error:"));
    }
    if (syncRequestHandler is null)
        return ToolExecution("sync",
            "Error: the sync tool is only available inside the Aurora OpenCode " ~
            "application, where a source sync handler is registered.", true);
    const output = syncRequestHandler(arguments);
    return ToolExecution("sync", output, output.startsWith("Error:"));
}

/// Dispatch a tool call. Split out of `executeTool` so the timing wrapper has a
/// single return point and every exit (including the unknown-tool error) is
/// measured.
private ToolExecution dispatchTool(const OpenCodeToolCall call,
    string workspace, ToolCancellation cancellation = null,
    ToolOutputObserver observer = null, ChangeContext context = ChangeContext.init)
{
    switch (call.name)
    {
        case "calculate":
            import auroraopencode.calculator : calculateExpressions;
            try return ToolExecution(call.name, calculateExpressions(call.arguments), false);
            catch (Exception error) return ToolExecution(call.name, "Error: " ~ error.msg, true);
        case "archive":
        case "data":
        case "environment":
        {
            import auroraopencode.archives : archiveOperation;
            import auroraopencode.structureddata : structuredDataOperation;
            import auroraopencode.environmentinspect : environmentInspection;
            auto cancelled = cancellation is null ? null : &cancellation.cancelled;
            auto output = call.name == "archive" ? archiveOperation(call.arguments, workspace, cancelled, observer) :
                call.name == "data" ? structuredDataOperation(call.arguments, workspace, cancelled) :
                environmentInspection(call.arguments, workspace, cancelled);
            auto result = ToolExecution(call.name, output.toString(), false);
            if (call.name == "data")
                if (auto changed = "changed" in output.object)
                    result.workspaceUnchanged = changed.type == JSONType.false_;
            return result;
        }
        case "verify":
            return runTrackedCheck(call.name, call.arguments, workspace, cancellation, observer);
        case "bash":
            return runBash(call.arguments, workspace, cancellation, observer);
        case "run":
            try
            {
                const arguments = parseJSON(call.arguments);
                if (arguments.type == JSONType.object && "check" in arguments.object)
                {
                    import auroraopencode.verificationrecipe : checkedRunRecipe;
                    return runTrackedCheck("run", checkedRunRecipe(arguments).toString(), workspace, cancellation, observer);
                }
            }
            catch (Exception error) { return ToolExecution("run", "Error: " ~ error.msg, true); }
            return runProgramTool(call.arguments, workspace, cancellation, observer);
        case "process":
            return runProcessTool(call.arguments, cancellation, observer);
        case "download":
        case "checksum":
            return runDownloadOrChecksum(call, workspace, cancellation, observer);
        case "tool_status":
            return ToolExecution(call.name, toolStatusHandler is null ?
                "No scheduler diagnostics are available in this host." : toolStatusHandler(), false);
        case "dshell":
            return runDshell(call.arguments, workspace, cancellation, observer);
        case "open":
            return runOpenTool(call.arguments, workspace);
        case "read":
            return runRead(call.arguments, workspace, cancellation, observer);
        case "view_image":
            return runViewImage(call.arguments, workspace);
        case "retire_images":
        {
            const error = retireImagesArgumentsError(call.arguments);
            if (error.length) return ToolExecution(call.name, error, true);
            return ToolExecution(call.name, "Images retired from later requests; originals preserved. Visual summary:\n" ~
                parseJSON(call.arguments)["summary"].str, false);
        }
        case "write":
            return runWrite(call.arguments, workspace);
        case "edit":
            return runEdit(call.arguments, workspace);
        case "apply_patch":
            return runApplyPatch(call.arguments, workspace);
        case "read_history":
            return ToolExecution("read_history", "Reading saved history on this conversation's active branch.", false);
        case "read_plan":
            return ToolExecution("read_plan", "Reading this conversation's durable task state.", false);
        case "update_plan":
            return runUpdatePlan(call.arguments, workspace);
        case "task":
            return ToolExecution("task", "Task transition submitted for validation against user scope and recorded evidence.", false);
        case "goal_complete":
        {
            JSONValue value;
            try value = parseJSON(call.arguments);
            catch (Exception) return ToolExecution(call.name,
                "Error: goal_complete requires valid JSON.", true);
            if (value.type != JSONType.object)
                return ToolExecution(call.name,
                    "Error: goal_complete requires a JSON object.", true);
            const summary = jsonString(value, "summary").strip();
            auto evidence = "evidence" in value.object;
            // Goal ownership and evidence requirements depend on session intent
            // and are validated by settleToolResult before accepting completion.
            if (!summary.length || (evidence !is null && evidence.type != JSONType.array))
                return ToolExecution(call.name,
                    "Error: goal_complete requires a summary and an evidence array when supplied.", true);
            return ToolExecution(call.name,
                "Goal completion recorded: " ~ summary, false);
        }
        case "task_blocker":
        case "request_input":
        {
            import auroraopencode.taskcontinuation : taskBlockerError;
            const error = taskBlockerError(call.arguments, context.planMode);
            if (error.length) return ToolExecution(call.name, "Error: " ~ error, true);
            const args = parseJSON(call.arguments);
            const reason = jsonString(args, "reason");
            const question = jsonString(args, "question");
            return ToolExecution(call.name, "Required information: " ~ reason ~
                (question.length ? "\nRequired input: " ~ question : ""), false);
        }

        case "copy":
            return runCopy(call.arguments, workspace, cancellation, observer);
        case "move":
            return runMove(call.arguments, workspace, cancellation, observer);
        case "rename":
            return runRename(call.arguments, workspace);
        case "create_folder":
            return runCreateFolder(call.arguments, workspace);
        case "remove":
            return runRemove(call.arguments, workspace);
        case "glob":
            return runGlob(call.arguments, workspace, cancellation, observer);
        case "grep":
            return runGrep(call.arguments, workspace, cancellation, observer);
        case "webfetch":
            return runWebFetch(call.arguments, workspace, cancellation, observer);
        // experimental: websearch - delete with source/auroraopencode/websearch.d
        case "websearch":
        {
            auto search = experimentalWebSearchExecute(call.arguments,
                workspace, (string[] argv, string workdir, int timeout) {
                    return runProcess(argv, workdir, timeout, "websearch", cancellation, observer);
                });
            return ToolExecution("websearch", search[0], search[1]);
        }
        case "youtube_transcript":
        {
            auto transcript = youtubeTranscriptExecute(call.arguments, workspace,
                (string[] argv, string workdir, int timeout) {
                    return runProcess(argv, workdir, timeout, "youtube_transcript",
                        cancellation, observer);
                });
            return ToolExecution("youtube_transcript", truncateOutput(transcript[0]),
                transcript[1]);
        }
        case "youtube_download":
        {
            auto download = youtubeDownloadExecute(call.arguments, workspace,
                (string[] argv, string workdir, int timeout) {
                    return runProcess(argv, workdir, timeout, "youtube_download",
                        cancellation, observer);
                });
            return ToolExecution("youtube_download", truncateOutput(download[0]),
                download[1]);
        }
        // experimental: computer use - delete with
        // source/auroraopencode/computeruse.d
        case "screen":
        {
            auto capture = screenCaptureExecute(call.arguments, workspace);
            auto result = ToolExecution("screen", capture.output, capture.failed);
            result.images = capture.images;
            return result;
        }
        case "computer":
        {
            auto control = experimentalComputerUseExecute(call.arguments,
                workspace, observer);
            auto result = ToolExecution("computer", control.output,
                control.failed);
            result.images = control.images;
            return result;
        }
        // experimental: orchestrator - delete with
        // source/auroraopencode/orchestrator.d
        case "assign":
        case "ask_user":
        case "finish":
        {
            auto routing = experimentalOrchestratorExecute(call.name,
                call.arguments);
            return ToolExecution(call.name, routing[0], routing[1]);
        }
        case "rebuild":
            return runRebuildTool(call.arguments, workspace, context);
        case "sync":
            return runSyncTool(call.arguments, context);
        default:
            return ToolExecution(call.name,
                "Error: unknown tool '" ~ call.name ~ "'.", true);
    }
}

private ToolExecution runDownloadOrChecksum(const ref OpenCodeToolCall call,
    string workspace, ToolCancellation cancellation, ToolOutputObserver observer)
{
    const args = parseJSON(call.arguments);
    const pathArg = jsonString(args, "filePath");
    const expected = jsonString(args, "sha256").strip().toLower();
    if (!pathArg.length || !validSha256(expected))
        return ToolExecution(call.name, "Error: filePath is required; sha256, when supplied, must be 64 hexadecimal characters.", true);
    const path = resolveToolPath(pathArg, workspace);
    if (call.name == "checksum")
    {
        const actual = checksumFile(path, cancellation is null ? null : &cancellation.cancelled, observer);
        const mismatch = expected.length > 0 && expected != actual;
        return ToolExecution(call.name, (mismatch ? "Error: SHA-256 mismatch.\n" : "") ~
            "SHA-256: " ~ actual ~ "\n" ~ path ~ (expected.length && !mismatch ? "\nChecksum matched." : ""), mismatch);
    }
    bool resume = true;
    uint timeout = 10000;
    if (auto field = "resume" in args.object) resume = field.boolean;
    if (auto field = "timeout" in args.object)
        if (field.type == JSONType.integer)
            timeout = cast(uint) (field.integer < 1000 ? 1000 : field.integer > 60000 ? 60000 : field.integer);
    auto outcome = downloadFile(jsonString(args, "url"), path, expected, resume,
        cancellation is null ? null : &cancellation.cancelled, observer, timeout);
    return ToolExecution(call.name, outcome.output, outcome.failed);
}

/// Count the lines in a file body without allocating a line array. A single
/// trailing newline does not start a new line, matching `diffLines`.
private int countBodyLines(string text)
{
    if (text.length == 0) return 0;
    int lines = 1;
    foreach (ch; text)
        if (ch == '\n') ++lines;
    if (text[$ - 1] == '\n') --lines;
    return lines;
}

/// Extract a JSON string value for `key` from a possibly-truncated object
/// body. Unlike `parseJSON` this tolerates a value whose closing quote has not
/// streamed yet, so the UI can show a live `+N -M` while a file body is still
/// arriving. Escapes (`\n`, `\t`, `\"`, `\\`, `\/`, `\uXXXX`) are decoded;
/// an incomplete `\u` escape is dropped.
private string extractPartialJsonString(string body, string key, bool* complete = null)
{
    if (complete !is null) *complete = false;
    import std.string : indexOf;
    const needle = "\"" ~ key ~ "\"";
    // A streamed content string can itself contain JSON with the requested
    // key. Only a real top-level argument names the tool's target.
    ptrdiff_t at = -1;
    size_t depth, scan;
    while (scan < body.length)
    {
        const ch = body[scan];
        if (ch == '"')
        {
            const start = scan++;
            while (scan < body.length && body[scan] != '"')
                scan += body[scan] == '\\' && scan + 1 < body.length ? 2 : 1;
            if (scan >= body.length) break;
            ++scan;
            if (depth == 1 && body[start .. scan] == needle)
            {
                auto colon = scan;
                while (colon < body.length && canFind(" \t\r\n", body[colon])) ++colon;
                if (colon < body.length && body[colon] == ':')
                {
                    at = cast(ptrdiff_t) start;
                    break;
                }
            }
            continue;
        }
        if (ch == '{' || ch == '[') ++depth;
        else if ((ch == '}' || ch == ']') && depth) --depth;
        ++scan;
    }
    if (at < 0) return "";
    size_t cursor = cast(size_t) at + needle.length;

    bool skipSpace()
    {
        while (cursor < body.length &&
            (body[cursor] == ' ' || body[cursor] == '\t' ||
             body[cursor] == '\n' || body[cursor] == '\r'))
            ++cursor;
        return cursor < body.length;
    }

    if (!skipSpace() || body[cursor] != ':') return "";
    ++cursor;
    if (!skipSpace() || body[cursor] != '"') return "";
    ++cursor;

    auto builder = appender!string();
    while (cursor < body.length)
    {
        const ch = body[cursor];
        if (ch == '"')
        {
            if (complete !is null) *complete = true;
            break;
        }
        if (ch != '\\')
        {
            builder.put(ch);
            ++cursor;
            continue;
        }
        if (cursor + 1 >= body.length) break;
        const esc = body[cursor + 1];
        switch (esc)
        {
            case 'n': builder.put('\n'); break;
            case 't': builder.put('\t'); break;
            case 'r': builder.put('\r'); break;
            case 'b': builder.put('\b'); break;
            case 'f': builder.put('\f'); break;
            case '"': builder.put('"'); break;
            case '\\': builder.put('\\'); break;
            case '/': builder.put('/'); break;
            case 'u':
                if (cursor + 5 >= body.length)
                {
                    cursor = body.length;
                    continue;
                }
                uint code;
                bool valid = true;
                foreach (k; 0 .. 4)
                {
                    const h = body[cursor + 2 + k];
                    uint digit;
                    if (h >= '0' && h <= '9') digit = h - '0';
                    else if (h >= 'a' && h <= 'f') digit = h - 'a' + 10;
                    else if (h >= 'A' && h <= 'F') digit = h - 'A' + 10;
                    else { valid = false; break; }
                    code = code * 16 + digit;
                }
                if (!valid)
                {
                    cursor = body.length;
                    continue;
                }
                builder.put(cast(dchar) code);
                cursor += 6;
                continue;
            default: builder.put(esc); break;
        }
        cursor += 2;
    }
    return builder.data;
}

/// The value of a string argument, preferring an exact `parseJSON` (the whole
/// tool call has arrived) and falling back to the tolerant partial extractor
/// (still streaming).
/// Optional `complete` distinguishes a closed value from an unfinished path
/// while a later argument (such as file content) is still being streamed.
public string partialStringArg(string argsJson, string key, bool* complete = null)
{
    if (complete !is null) *complete = false;
    JSONValue value;
    try value = parseJSON(argsJson);
    catch (Exception) value = JSONValue.init;
    if (value.type == JSONType.object)
        if (auto field = key in value.object)
            if (field.type == JSONType.string)
            {
                if (complete !is null) *complete = true;
                return field.str;
            }
    return extractPartialJsonString(argsJson, key, complete);
}

/// All argument names accepted by the native patch executor, including while
/// the value is streaming. Share this with every preview and file-path view.
public string applyPatchText(string argsJson)
{
    JSONValue value;
    try value = parseJSON(argsJson);
    catch (Exception)
    {
        foreach (key; ["patch", "input", "text"])
        {
            const text = extractPartialJsonString(argsJson, key);
            if (text.length) return text;
        }
        return "";
    }
    if (value.type == JSONType.object)
        foreach (key; ["patch", "input", "text"])
            if (auto field = key in value.object)
                if (field.type == JSONType.string && field.str.length) return field.str;
    return "";
}

/// The `patch` argument of an `apply_patch` call with the Codex
/// `*** Begin Patch` / `*** End Patch` envelope removed. Tolerates a truncated
/// JSON payload while the arguments are still streaming: the newest line may be
/// incomplete, and showing it as it arrives is exactly what a live preview is
/// for. Empty before the patch text has started.
public string applyPatchBody(string argsJson)
{
    import std.string : splitLines;

    const patch = applyPatchText(argsJson);
    if (patch.length == 0) return "";
    auto body = appender!string();
    foreach (raw; patch.splitLines())
    {
        auto line = raw;
        if (line.length > 0 && line[$ - 1] == '\r') line = line[0 .. $ - 1];
        const text = strip(line);
        // The envelope markers are not part of the diff, and while the payload
        // streams the newest one can be a partial marker (`*`, `*** En`). Drop
        // those instead of previewing a stray `*` row.
        if (text.length > 0 && "*** Begin Patch".startsWith(text)) continue;
        if (text.length > 0 && "*** End Patch".startsWith(text)) break;
        body.put(line);
        body.put('\n');
    }
    return body.data;
}

/// Count the added and removed lines a streamed `apply_patch` body already
/// carries. Codex patch format marks a body line with ' ', '+' or '-', so the
/// change counts grow with the text instead of waiting for the tool to run.
public bool applyPatchDiffCounts(string body, out int additions,
    out int deletions)
{
    import std.string : splitLines;

    additions = 0;
    deletions = 0;
    foreach (line; body.splitLines())
    {
        if (line.length == 0) continue;
        if (line[0] == '+') ++additions;
        else if (line[0] == '-') ++deletions;
    }
    return additions > 0 || deletions > 0;
}

/// Best-effort additions/deletions for a file-mutating tool whose arguments
/// are still streaming (or have just arrived). `write` reports the line count
/// of the partial `content` as additions; `edit` diffs the partial
/// `oldString`/`newString`; `apply_patch` counts the Codex patch's own
/// added/removed lines. Returns false when there is nothing meaningful to
/// show yet, or for tools that do not produce a diff. The exact diff replaces
/// this preview once the tool executes.
public bool previewToolDiff(string toolName, string argsJson,
    out int additions, out int deletions)
{
    additions = 0;
    deletions = 0;
    if (toolName == "write")
    {
        const content = partialStringArg(argsJson, "content");
        if (content.length == 0) return false;
        additions = countBodyLines(content);
        return additions > 0;
    }
    if (toolName == "edit")
    {
        const oldText = partialStringArg(argsJson, "oldString");
        const newText = partialStringArg(argsJson, "newString");
        if (oldText.length == 0 && newText.length == 0) return false;
        auto diff = computeTextDiff(oldText, newText);
        additions = diff.additions;
        deletions = diff.deletions;
        return additions > 0 || deletions > 0;
    }
    if (toolName == "apply_patch")
    {
        // The batch editing tool: its body is a Codex patch, so the streamed
        // '+'/'-' lines are the change and the row can count them live the same
        // way an edit's newString is counted. Without this an `apply_patch` row
        // showed no counters at all while the patch streamed, so the transcript
        // looked frozen behind its Thinking header until the tool had run.
        return applyPatchDiffCounts(applyPatchBody(argsJson), additions,
            deletions);
    }
    return false;
}

/// The unified diff a file-mutating tool's arguments already imply, for a row
/// whose tool has not reported a diff yet (an in-flight call, or a restored
/// message that lost its stored diff). `edit` diffs `oldString` against
/// `newString`; `write` renders the partial `content` as pure additions;
/// `apply_patch` returns the Codex patch body as it has streamed so far. Empty
/// for tools that do not edit, or when there is nothing to show yet.
public string previewToolDiffText(string toolName, string argsJson)
{
    if (toolName == "edit")
    {
        const oldText = partialStringArg(argsJson, "oldString");
        const newText = partialStringArg(argsJson, "newString");
        if (oldText.length == 0 && newText.length == 0) return "";
        return computeTextDiff(oldText, newText).unified;
    }
    if (toolName == "apply_patch")
    {
        const body = applyPatchBody(argsJson);
        int additions, deletions;
        if (!applyPatchDiffCounts(body, additions, deletions)) return "";
        return body;
    }
    if (toolName == "write")
    {
        import std.string : splitLines;

        const content = partialStringArg(argsJson, "content");
        if (content.length == 0) return "";
        auto builder = appender!string();
        foreach (line; content.splitLines())
        {
            builder.put("+");
            builder.put(line);
            builder.put("\n");
        }
        return builder.data;
    }
    return "";
}

/// Number of body lines a file-mutating tool's streamed arguments already
/// carry. The live row refreshes when this grows, so each line that arrives
/// becomes visible instead of waiting for the next 512-byte argument bucket:
/// an `apply_patch` can stream many context lines whose `+N -M` counters never
/// change, yet the reader should still see the body advance line by line.
/// Zero for tools that do not stream a body.
public int previewToolLineCount(string toolName, string argsJson)
{
    if (toolName == "write")
        return countBodyLines(partialStringArg(argsJson, "content"));
    if (toolName == "edit")
        return countBodyLines(partialStringArg(argsJson, "newString"));
    if (toolName == "apply_patch")
        return countBodyLines(applyPatchBody(argsJson));
    return 0;
}

/// The D-native `dshell` tool: a tiny shell implemented in D that covers the
/// commands the model most often reaches for (pwd, ls/dir, stat) so it never
/// needs to invoke bash/cmd/powershell for plain directory introspection.
private ToolExecution runDshell(string args, string workspace,
    ToolCancellation cancellation = null, ToolOutputObserver observer = null)
{
    JSONValue value;
    try value = parseJSON(args);
    catch (Exception) value = JSONValue.init;
    string command;
    string path;
    bool recursive;
    string pattern;
    double seconds = 1.0;
    if (value.type == JSONType.object)
    {
        if (auto field = "command" in value.object)
            if (field.type == JSONType.string)
                command = field.str;
        if (auto field = "path" in value.object)
            if (field.type == JSONType.string)
                path = field.str;
        if (auto field = "recursive" in value.object)
            if (field.type == JSONType.true_)
                recursive = true;
        if (auto field = "pattern" in value.object)
            if (field.type == JSONType.string)
                pattern = field.str;
        if (auto field = "seconds" in value.object)
        {
            if (field.type == JSONType.float_)
                seconds = field.floating;
            else if (field.type == JSONType.integer)
                seconds = cast(double) field.integer;
            else if (field.type == JSONType.string)
            {
                try seconds = to!double(field.str);
                catch (Exception) {}
            }
        }
    }
    if (command.length == 0)
        return ToolExecution("dshell",
            "Error: dshell requires a `command` (where, list, info, or sleep).",
            true);

    const resolved = path.length > 0
        ? resolveToolPath(path, workspace) : workspace;

    switch (command)
    {
        case "where":
        case "pwd":
            return ToolExecution("dshell",
                "<path>" ~ workspace ~ "</path>", false);
        case "list":
        case "ls":
        case "dir":
            return dshellList(value, workspace, observer);
        case "info":
        case "stat":
            return dshellStat(resolved, workspace);
        case "sleep":
        case "wait":
            return dshellSleep(seconds, cancellation);
        default:
            return ToolExecution("dshell",
                "Error: unknown dshell command '" ~ command ~
                "' (expected where, list, info, or sleep).", true);
    }
}

/// Upper bound on a single `sleep`/`wait`, so a stray or runaway duration cannot
/// wedge the conversation. Polling the cancellation token below bounds the wait
/// further: a stop request during the pause returns promptly.
private enum double dshellSleepMaxSeconds = 300.0;

/// `dshell sleep`/`wait`: pause for the requested number of seconds. Worked in
/// 100 ms slices so a cancelled conversation stops waiting instead of blocking
/// until the full duration elapses.
private ToolExecution dshellSleep(double seconds, ToolCancellation cancellation)
{
    auto builder = appender!string();
    if (seconds <= 0)
        return ToolExecution("dshell", "Slept 0s; nothing to wait for.", false);
    const requested = seconds;
    const capped = seconds > dshellSleepMaxSeconds
        ? dshellSleepMaxSeconds : seconds;
    const totalMs = cast(long) (capped * 1000.0 + 0.5);
    long sleptMs;
    while (sleptMs < totalMs)
    {
        if (cancellation !is null && cancellation.cancelled())
            return ToolExecution("dshell",
                "Sleep interrupted after " ~ formatSleepSeconds(sleptMs) ~ ".", true);
        const step = totalMs - sleptMs < 100 ? totalMs - sleptMs : 100;
        Thread.sleep(msecs(step));
        sleptMs += step;
    }
    builder.put("Slept " ~ formatSleepSeconds(totalMs));
    if (requested > dshellSleepMaxSeconds)
        builder.put(" (requested " ~ to!string(requested) ~ "s, capped at " ~
            to!string(dshellSleepMaxSeconds) ~ "s)");
    builder.put(".");
    return ToolExecution("dshell", builder.data, false);
}

/// Render a millisecond count as a compact seconds string for sleep output
/// (`0.1s`, `1.5s`, `300s`).
private string formatSleepSeconds(long milliseconds)
{
    return to!string(milliseconds / 1000.0) ~ "s";
}

private string directoryScanResumeHint(string cursor)
{
    return cursor.length == 0 ? "" :
        "\nThe last checkpoint is preserved. Resume with dshell " ~
        `{"command":"list","cursor":"` ~ cursor ~ `"}. ` ~
        "Only the unfinished batch is retried.";
}

private string directoryScanFile(string cursor)
{
    import std.uuid : UUID;
    // Never allow a model-provided cursor to become an arbitrary file path.
    if (cursor.length != 36) throw new Exception("Invalid directory scan cursor.");
    auto id = UUID(cursor);
    if (id.toString() != cursor) throw new Exception("Invalid directory scan cursor.");
    return buildPath(opencodeStateDirectory(), "directory-scans", cursor ~ ".json");
}

private string saveDirectoryScan(JSONValue state)
{
    import std.uuid : randomUUID;
    const encoded = state.toString();
    if (encoded.length > 32 * 1024 * 1024)
        throw new Exception("Directory scan checkpoint exceeds 32 MiB; narrow the path.");
    const folder = buildPath(opencodeStateDirectory(), "directory-scans");
    mkdirRecurse(folder);
    // Limit retained checkpoints as well as their age. Old cursor retries may
    // expire under sustained discovery; the newest continuation stays available.
    struct RetainedCheckpoint { string path; long stamp; ulong bytes; }
    RetainedCheckpoint[] retained;
    ulong retainedBytes;
    foreach (entry; dirEntries(folder, SpanMode.shallow))
    {
        if (!entry.isFile) continue;
        if (Clock.currTime - entry.timeLastModified > 24.hours)
            collectException(remove(entry.name));
        else
        {
            retained ~= RetainedCheckpoint(entry.name, entry.timeLastModified.stdTime, entry.size);
            retainedBytes += entry.size;
        }
    }
    retained.sort!((a, b) => a.stamp < b.stamp);
    foreach (i, entry; retained)
    {
        if (retained.length - i < 512 && retainedBytes + encoded.length <= 128 * 1024 * 1024) break;
        // Separate filesystem hosts can prune the same old cursor concurrently.
        collectException(remove(entry.path));
        retainedBytes -= entry.bytes;
    }
    // Checkpoints are immutable. Killing a helper while it writes the next
    // one cannot destroy the input cursor or skip unreported results.
    const cursor = randomUUID().toString();
    const path = directoryScanFile(cursor);
    write(path ~ ".tmp", encoded);
    rename(path ~ ".tmp", path);
    return cursor;
}

private string startDirectoryScan(JSONValue args, string workspace)
{
    JSONValue state;
    state["workspace"] = workspace;
    string path = workspace;
    if (auto field = "path" in args.object)
        if (field.type == JSONType.string && field.str.length > 0)
            path = resolveToolPath(field.str, workspace);
    state["path"] = path;
    state["pattern"] = "";
    if (auto field = "pattern" in args.object) state["pattern"] = *field;
    state["recursive"] = false;
    if (auto field = "recursive" in args.object) state["recursive"] = *field;
    state["scanned"] = 0L;
    state["matched"] = 0L;
    JSONValue task;
    task["path"] = path;
    task["expand"] = true;
    task["directory"] = true;
    state["pending"] = JSONValue([task]);
    return saveDirectoryScan(state);
}

private ToolExecution dshellList(JSONValue args, string workspace, ToolOutputObserver observer = null)
{
    string cursor;
    if (auto field = "cursor" in args.object) cursor = field.str;
    if (cursor.length == 0) cursor = startDirectoryScan(args, workspace);
    const checkpoint = directoryScanFile(cursor);
    if (!exists(checkpoint))
        return ToolExecution("dshell", "Error: directory scan cursor is missing or expired; start a new list.", true);
    if (Clock.currTime - timeLastModified(checkpoint) > 24.hours)
        return ToolExecution("dshell", "Error: directory scan cursor expired; start a new list.", true);
    if (getSize(checkpoint) > 32 * 1024 * 1024)
        return ToolExecution("dshell", "Error: directory scan checkpoint is too large.", true);
    auto state = parseJSON(readText(checkpoint));
    if (state["workspace"].str != workspace)
        return ToolExecution("dshell", "Error: directory scan cursor belongs to another workspace.", true);
    const path = state["path"].str;
    const pattern = state["pattern"].str;
    const recursive = state["recursive"].boolean;
    long limit = 200, yieldMs = 1000;
    if (auto field = "limit" in args.object) limit = field.integer;
    if (auto field = "yieldMs" in args.object) yieldMs = field.integer;
    if (limit < 1 || limit > 200 || yieldMs < 10 || yieldMs > 5000)
        return ToolExecution("dshell", "Error: list limit must be 1..200 and yieldMs must be 10..5000.", true);
    Regex!(char) patternRegex;
    if (pattern.length > 0)
    {
        try patternRegex = globToRegex(pattern.replace("\\", "/"));
        catch (Exception error)
            return ToolExecution("dshell", "Error: invalid list pattern: " ~
                error.msg, true);
    }
    auto pending = state["pending"].array.dup;
    string[] entries;
    size_t inspected, outputBytes;
    auto progress = new SearchReporter("Listing paths", path, pattern, recursive ? "recursive" : "one folder", observer);
    static foreach (field; ["directories", "files", "skippedFiltered", "skippedLinks"])
        if (auto count = field in state.object) __traits(getMember, progress.value, field) = cast(ulong) count.integer;
    progress.value.entries = cast(ulong) state["scanned"].integer;
    progress.value.matches = cast(ulong) state["matched"].integer;
    progress.value.pending = pending.length;
    progress.report(entries, true);
    const deadline = MonoTime.currTime + yieldMs.msecs;
    try
    {
        while (pending.length > 0 && entries.length < limit &&
            inspected < 2000 && (inspected == 0 || MonoTime.currTime < deadline))
        {
            const task = pending[$ - 1];
            const name = task["path"].str;
            progress.value.path = name;
            progress.value.entries = cast(ulong) state["scanned"].integer;
            progress.value.matches = cast(ulong) state["matched"].integer;
            progress.value.pending = pending.length;
            progress.report(entries);
            if (task["expand"].boolean)
            {
                // Snapshot one shallow directory so continuation does not
                // re-walk previously scanned subtrees or depend on iterator order.
                JSONValue[] children;
                ++progress.value.directories;
                foreach (entry; dirEntries(name, SpanMode.shallow))
                {
                    progress.value.phase = "Discovering folder entries";
                    progress.value.path = name;
                    progress.value.pending = pending.length + children.length;
                    progress.report(entries);
                    JSONValue child;
                    child["path"] = entry.name;
                    child["directory"] = entry.isDir;
                    child["expand"] = false;
                    child["descend"] = recursive && entry.isDir && !entry.isSymlink;
                    if (entry.isSymlink) ++progress.value.skippedLinks;
                    children ~= child;
                }
                children.sort!((a, b) => a["path"].str > b["path"].str);
                pending.length -= 1;
                pending ~= children;
                progress.value.phase = "Listing paths";
                ++inspected;
                continue;
            }
            string relative = name;
            if (relative.length >= path.length &&
                relative[0 .. path.length] == path)
                relative = relative[path.length .. $];
            while (relative.length > 0 && (relative[0] == '\\' ||
                relative[0] == '/'))
                relative = relative[1 .. $];
            relative = relative.replace("\\", "/");
            string line;
            if (pattern.length == 0 || !matchFirst(relative, patternRegex).empty)
            {
                string size = "-";
                if (!task["directory"].boolean)
                    try size = to!string(getSize(name));
                    catch (Exception) size = "?";
                line = (task["directory"].boolean ? "[d] " : "[f] ") ~
                    name ~ "  (" ~ size ~ " bytes)\n";
                // Leave the whole entry for the next page. Continuation must
                // never get truncated off the end of a large tool result.
                if (outputBytes + line.length > 30_000 && entries.length > 0) break;
                if (line.length > 30_000)
                    throw new Exception("A directory entry exceeds the output limit; narrow the path.");
            }
            pending.length -= 1;
            ++inspected;
            state["scanned"] = state["scanned"].integer + 1;
            if (!task["directory"].boolean) ++progress.value.files;
            if (line.length > 0)
            {
                entries ~= line;
                outputBytes += line.length;
                state["matched"] = state["matched"].integer + 1;
            }
            else ++progress.value.skippedFiltered;
            if (task["descend"].boolean)
            {
                JSONValue descend;
                descend["path"] = name;
                descend["expand"] = true;
                pending ~= descend;
            }
        }
    }
    catch (Exception error)
    {
        ++progress.value.errors;
        progress.value.terminal = progress.value.partial = true;
        progress.value.phase = "Directory search failed — incomplete";
        progress.report(entries, true);
        return ToolExecution("dshell", "Error: could not list directory: " ~
            error.msg ~ "\n" ~ searchProgressText(progress.value, false) ~ directoryScanResumeHint(cursor), true);
    }
    progress.value.entries = cast(ulong) state["scanned"].integer;
    progress.value.matches = cast(ulong) state["matched"].integer;
    progress.value.pending = pending.length;
    progress.value.terminal = true;
    progress.value.partial = pending.length > 0;
    progress.value.phase = pending.length ? "Search paused at checkpoint — more entries remain" : "Search complete";
    progress.report(entries, true);
    entries.sort();
    auto builder = appender!string();
    builder.put("<path>" ~ path ~ "</path>\n");
    builder.put("<entries>\n");
    foreach (entry; entries)
        builder.put(entry);
    builder.put("</entries>\n");
    builder.put("Scanned " ~ to!string(state["scanned"].integer) ~
        " entries; found " ~ to!string(state["matched"].integer) ~ " matches so far.\n");
    if (pending.length > 0)
    {
        static foreach (field; ["directories", "files", "skippedFiltered", "skippedLinks"])
            state[field] = cast(long) __traits(getMember, progress.value, field);
        state["pending"] = JSONValue(pending);
        string next;
        try next = saveDirectoryScan(state);
        catch (Exception error)
            return ToolExecution("dshell", "Error: could not save directory scan checkpoint: " ~
                error.msg ~ directoryScanResumeHint(cursor), true);
        builder.put("Paused at a checkpoint; more entries remain.\n<continuation>" ~
            next ~ "</continuation>\nContinue with dshell " ~
            `{"command":"list","cursor":"` ~ next ~ `"}.` ~
            " Stop here if the discovered paths answer the question.\n");
    }
    else builder.put("Scan complete.\n");
    return ToolExecution("dshell", builder.data, false);
}

private ToolExecution dshellStat(string path, string workspace)
{
    if (!exists(path))
        return ToolExecution("dshell", "Error: not found: " ~ path, true);
    auto builder = appender!string();
    builder.put("<path>" ~ path ~ "</path>\n");
    builder.put(isDir(path) ? "<type>directory</type>\n"
        : isFile(path) ? "<type>file</type>\n" : "<type>other</type>\n");
    version (Windows)
    {
        import core.sys.windows.windows : GetDiskFreeSpaceExW, ULARGE_INTEGER;
        ULARGE_INTEGER available, total, free;
        const folder = isDir(path) ? path : dirName(path);
        if (GetDiskFreeSpaceExW(folder.toUTF16z, &available, &total, &free))
            builder.put("<volume_available_bytes>" ~ to!string(available.QuadPart) ~
                "</volume_available_bytes>\n<volume_total_bytes>" ~ to!string(total.QuadPart) ~
                "</volume_total_bytes>\n");
    }
    if (isFile(path))
    {
        try builder.put("<size>" ~ to!string(getSize(path)) ~
            " bytes</size>\n");
        catch (Exception) {}
        try builder.put("<modified>" ~ to!string(timeLastModified(path)) ~
            "</modified>\n");
        catch (Exception) {}
    }
    return ToolExecution("dshell", builder.data, false);
}
