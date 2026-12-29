module auroraopencode.supportlog;

// Persistent lifecycle diagnostics for machines that freeze or restart.
//
// The emergency watchdog already reports a freeze while the process is alive.
// This module keeps a small on-disk snapshot of the current run so the next
// launch can tell whether the previous process ended cleanly (or whether the
// machine itself booted again), and packages a bounded, redacted support report
// that a user can send from another computer.

import auroraopencode.core : opencodeStateDirectory;
import auroraopencode.logging : flushLogs, logError, logInfo;
import auroraopencode.uipriority : demoteBackgroundThread;
import core.sync.mutex : Mutex;
import core.thread : Thread;
import std.algorithm : startsWith;
import std.array : appender;
import std.conv : to;
import std.datetime : Clock, SysTime;
import std.file : append, exists, getSize, mkdirRecurse, readText, remove,
    rename, thisExePath, write;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : baseName, buildPath;
import std.process : Config, execute, thisProcessID;
import std.regex : regex, replaceAll;
import std.stdio : File;
import std.string : indexOf;

version (Windows)
{
    extern (Windows) ulong GetTickCount64();
}

public struct SupportUploadResult
{
    bool uploaded;
    string url;
    string localPath;
    string error;
}

/// Command runner used by the channel uploader; injectable for tests.
public alias SupportCommandRunner = int delegate(string[] args, out string output);

private enum string forgeUrl = "https://forge.boqsc.eu";
private enum string channelFileName = "support-channel.json";
private enum string remoteReportName = "support-latest.txt";
private enum size_t stateTailBytes = 16 * 1024;
private enum size_t lifecycleTailBytes = 128 * 1024;
private enum size_t emergencyTailBytes = 128 * 1024;
private enum size_t crashTailBytes = 64 * 1024;
private enum size_t errorsTailBytes = 384 * 1024;
private enum size_t maxLifecycleBytes = 2 * 1024 * 1024;

private __gshared Mutex _lock;
private __gshared Mutex _uploadLock;
private __gshared bool _begun;
private __gshared bool _ended;
private __gshared bool _cleanExit;
private __gshared string _runId;
private __gshared SysTime _startedAt;
private __gshared SysTime _lastSnapshotAt;
private __gshared bool _haveSnapshot;
private __gshared string _lastHeartbeatAt;
private __gshared long _lastHeartbeatUnix;
private __gshared SysTime _lastBeatTime;
private __gshared bool _haveBeat;
private __gshared string _context = "";
private __gshared string _lastActivity = "";
private __gshared string _phase = "starting";
private __gshared string _reason = "";
private __gshared bool _freezeActive;
private __gshared SysTime _freezeStartedAt;
private __gshared string _lastSupportReportPath;

shared static this()
{
    _lock = new Mutex();
    _uploadLock = new Mutex();
}

private string logsDir()
{
    return buildPath(opencodeStateDirectory(), "logs");
}

public string runStatePath()
{
    return buildPath(logsDir(), "session-state.json");
}

public string lifecycleLogPath()
{
    return buildPath(logsDir(), "lifecycle.log");
}

private string lastUncleanPath()
{
    return buildPath(logsDir(), "last-unclean-session.json");
}

private string uploadLogPath()
{
    return buildPath(logsDir(), "support-uploads.log");
}

private string channelUrlFile()
{
    return buildPath(logsDir(), "support-channel-url.txt");
}

public string supportChannelConfigPath()
{
    return buildPath(opencodeStateDirectory(), channelFileName);
}

private string iso(SysTime time)
{
    return time.toISOExtString();
}

private string currentIso()
{
    return iso(Clock.currTime);
}

private ulong machineUptimeSeconds()
{
    version (Windows)
    {
        try return GetTickCount64() / 1000;
        catch (Throwable) return 0;
    }
    else
        return 0;
}

private long bootTimeUnix(SysTime now)
{
    const uptime = machineUptimeSeconds();
    return uptime > 0 ? now.toUnixTime() - cast(long) uptime : 0;
}

private string jsonString(string value)
{
    auto out_ = appender!string();
    out_.put('"');
    foreach (ch; value)
    {
        switch (ch)
        {
            case '\\': out_.put("\\\\"); break;
            case '"': out_.put("\\\""); break;
            case '\n': out_.put("\\n"); break;
            case '\r': out_.put("\\r"); break;
            case '\t': out_.put("\\t"); break;
            default:
                if (cast(ubyte) ch < 0x20)
                    out_.put("\\u00" ~ to!string(cast(ubyte) ch, 16));
                else
                    out_.put(ch);
                break;
        }
    }
    out_.put('"');
    return out_.data;
}

private string jsonFieldString(const ref JSONValue value, string key)
{
    if (value.type != JSONType.object) return "";
    auto field = key in value.object;
    if (field is null || field.type != JSONType.string) return "";
    return field.str;
}

private long jsonFieldLong(const ref JSONValue value, string key)
{
    if (value.type != JSONType.object) return 0;
    auto field = key in value.object;
    if (field is null) return 0;
    if (field.type == JSONType.integer) return field.integer;
    if (field.type == JSONType.uinteger) return cast(long) field.uinteger;
    return 0;
}

private bool jsonFieldBool(const ref JSONValue value, string key)
{
    if (value.type != JSONType.object) return false;
    auto field = key in value.object;
    return field !is null && field.type == JSONType.true_;
}

private void writeStateLocked(SysTime now, SysTime lastBeat, bool haveBeat,
    string context, string activity, string phase, string reason, bool clean)
{
    try
    {
        mkdirRecurse(logsDir());
        string exeText;
        try exeText = thisExePath();
        catch (Throwable) {}
        const heartbeatAt = haveBeat ? iso(lastBeat) : "";
        const heartbeatUnix = haveBeat ? lastBeat.toUnixTime() : 0;
        const age = haveBeat
            ? (now - lastBeat).total!"seconds" : -1.0;
        auto text = appender!string();
        text.put("{\n");
        text.put("  \"runId\": " ~ jsonString(_runId) ~ ",\n");
        text.put("  \"pid\": " ~ to!string(thisProcessID()) ~ ",\n");
        text.put("  \"startedAt\": " ~ jsonString(iso(_startedAt)) ~ ",\n");
        text.put("  \"updatedAt\": " ~ jsonString(iso(now)) ~ ",\n");
        text.put("  \"buildTimestamp\": " ~
            jsonString(__TIMESTAMP__) ~ ",\n");
        text.put("  \"compilerVersion\": " ~
            jsonString(to!string(__VERSION__)) ~ ",\n");
        text.put("  \"executable\": " ~ jsonString(exeText) ~ ",\n");
        text.put("  \"lastUiHeartbeatAt\": " ~ jsonString(heartbeatAt) ~ ",\n");
        text.put("  \"lastUiHeartbeatUnix\": " ~ to!string(heartbeatUnix) ~ ",\n");
        text.put("  \"heartbeatAgeSeconds\": " ~ to!string(age) ~ ",\n");
        text.put("  \"uiContext\": " ~ jsonString(context) ~ ",\n");
        text.put("  \"lastActivity\": " ~ jsonString(activity) ~ ",\n");
        text.put("  \"phase\": " ~ jsonString(_freezeActive ? "frozen" : phase) ~ ",\n");
        text.put("  \"reason\": " ~ jsonString(_freezeActive ? _reason : reason) ~ ",\n");
        text.put("  \"cleanExit\": " ~ (clean ? "true" : "false") ~ ",\n");
        text.put("  \"machineUptimeSeconds\": " ~
            to!string(machineUptimeSeconds()) ~ ",\n");
        text.put("  \"bootTimeUnix\": " ~ to!string(bootTimeUnix(now)) ~ "\n");
        text.put("}\n");
        const target = runStatePath();
        // A fixed `.tmp` name collides when two app instances run at once:
        // one renames or deletes the other's half-written file and every
        // watchdog tick logged a full FileException stack. Scope the temp name
        // to this process so concurrent instances never share it.
        const temporary = target ~ ".tmp-" ~ to!string(thisProcessID());
        write(temporary, text.data);
        try rename(temporary, target);
        catch (Exception)
        {
            if (exists(target)) remove(target);
            rename(temporary, target);
        }
    }
    catch (Throwable error)
    {
        try logError("lifecycle: could not write session state: " ~
            error.toString());
        catch (Throwable) {}
    }
}

private void appendLifecycleLocked(string message)
{
    try
    {
        mkdirRecurse(logsDir());
        const path = lifecycleLogPath();
        if (exists(path) && getSize(path) >= maxLifecycleBytes)
        {
            const previous = path ~ ".previous";
            if (exists(previous)) remove(previous);
            rename(path, previous);
        }
        auto file = File(path, "a");
        file.write(iso(Clock.currTime) ~ " run=" ~ _runId ~
            " pid=" ~ to!string(thisProcessID()) ~ " " ~ message ~ "\n");
        file.flush();
    }
    catch (Throwable) {}
}

/// Snapshot the machine boot time and current run, and report if the previous
/// run ended without a clean exit (or if the machine appears to have rebooted).
public void beginRunLifecycle()
{
    string previousSummary;
    string previousMeta;
    bool previousUnclean;
    bool bootChanged;
    string startMeta;
    synchronized (_lock)
    {
        if (_begun) return;
        try
        {
            mkdirRecurse(logsDir());
            const statePath = runStatePath();
            const now = Clock.currTime;
            const currentBoot = bootTimeUnix(now);
            string previousRaw;
            if (exists(statePath))
            {
                try previousRaw = readText(statePath);
                catch (Exception error)
                    previousRaw = "";
                if (previousRaw.length)
                {
                    try
                    {
                        auto parsed = parseJSON(previousRaw);
                        const clean = jsonFieldBool(parsed, "cleanExit");
                        const oldRun = jsonFieldString(parsed, "runId");
                        const oldPid = jsonFieldLong(parsed, "pid");
                        const oldUpdated = jsonFieldString(parsed, "updatedAt");
                        const oldHeartbeat = jsonFieldString(parsed,
                            "lastUiHeartbeatAt");
                        const oldActivity = jsonFieldString(parsed,
                            "lastActivity");
                        const oldContext = jsonFieldString(parsed, "uiContext");
                        const oldPhase = jsonFieldString(parsed, "phase");
                        const oldReason = jsonFieldString(parsed, "reason");
                        const oldBoot = jsonFieldLong(parsed, "bootTimeUnix");
                        const oldUptime = jsonFieldLong(parsed,
                            "machineUptimeSeconds");
                        previousMeta = "run=" ~ oldRun ~ " pid=" ~
                            to!string(oldPid) ~ " cleanExit=" ~
                            (clean ? "true" : "false") ~
                            " updatedAt=" ~ oldUpdated ~
                            " heartbeat=" ~ oldHeartbeat ~
                            " phase=" ~ oldPhase ~
                            " reason=" ~ oldReason ~
                            " activity=" ~ oldActivity ~
                            " context=" ~ oldContext ~
                            " bootTimeUnix=" ~ to!string(oldBoot) ~
                            " uptimeSeconds=" ~ to!string(oldUptime);
                        if (oldBoot > 0 && currentBoot > 0)
                            bootChanged = oldBoot > currentBoot + 5 ||
                                currentBoot > oldBoot + 5;
                        if (!clean)
                        {
                            previousUnclean = true;
                            previousSummary = previousMeta ~
                                (bootChanged
                                    ? " (machine boot time changed: possible system restart)"
                                    : " (same machine boot session)");
                            write(lastUncleanPath(), previousRaw);
                        }
                        else
                            previousSummary = previousMeta;
                    }
                    catch (Exception error)
                    {
                        previousUnclean = true;
                        previousSummary = "unreadable session-state.json: " ~
                            error.msg;
                        write(lastUncleanPath(), previousRaw);
                    }
                }
            }
            else
            {
                previousSummary = "none";
            }
            _runId = "run-" ~ to!string(now.toUnixTime()) ~ "-" ~
                to!string(thisProcessID());
            _startedAt = now;
            _lastSnapshotAt = now;
            _haveSnapshot = false;
            _cleanExit = false;
            _ended = false;
            _freezeActive = false;
            _lastHeartbeatAt = "";
            _lastHeartbeatUnix = 0;
            _lastBeatTime = SysTime.init;
            _haveBeat = false;
            _context = "starting";
            _lastActivity = "startup";
            _phase = "running";
            _reason = "";
            _begun = true;
            writeStateLocked(now, SysTime.init, false, _context,
                _lastActivity, _phase, _reason, false);
            startMeta = "run started build=" ~ __TIMESTAMP__ ~
                " previous=" ~ previousSummary;
            appendLifecycleLocked(startMeta);
        }
        catch (Throwable error)
        {
            previousSummary = "lifecycle error: " ~ error.toString();
            _begun = true;
        }
    }
    if (previousUnclean)
    {
        try logError("lifecycle: previous run ended without a clean exit: " ~
            previousSummary);
        catch (Throwable) {}
        autoShareIncidentIfChannel();
    }
    if (startMeta.length)
    {
        try logInfo("lifecycle: " ~ startMeta);
        catch (Throwable) {}
    }
}

/// Watchdog snapshot: records the last UI heartbeat/activity without blocking
/// the UI thread. Writes are throttled unless the state changed or a freeze is
/// active.
public void writeRunSnapshot(SysTime lastBeat, bool haveBeat, string context,
    string activity)
{
    try
    {
        synchronized (_lock)
        {
            if (!_begun) return;
            const now = Clock.currTime;
            const oldPhase = _phase;
            const oldReason = _reason;
            const oldActivity = _lastActivity;
            const oldContext = _context;
            const oldHeartbeat = _lastHeartbeatUnix;
            _lastHeartbeatAt = haveBeat ? iso(lastBeat) : "";
            _lastHeartbeatUnix = haveBeat ? lastBeat.toUnixTime() : 0;
            _lastBeatTime = lastBeat;
            _haveBeat = haveBeat;
            _context = context;
            _lastActivity = activity;
            if (!_freezeActive)
            {
                _phase = "running";
                _reason = "";
            }
            const changed = oldPhase != _phase || oldReason != _reason ||
                oldActivity != _lastActivity || oldContext != _context ||
                oldHeartbeat != _lastHeartbeatUnix;
            const elapsed = (now - _lastSnapshotAt).total!"msecs";
            if (!changed && _haveSnapshot && elapsed < 2_000) return;
            writeStateLocked(now, lastBeat, haveBeat, context, activity,
                _phase, _reason, _cleanExit);
            _lastSnapshotAt = now;
            _haveSnapshot = true;
        }
    }
    catch (Throwable) {}
}

/// Record a confirmed freeze/emergency and update the durable snapshot
/// immediately. Also wakes the optional background support-channel upload.
public void noteFreezeDetected(string reason, SysTime lastBeat, bool haveBeat,
    string context, string activity)
{
    string summary;
    try
    {
        synchronized (_lock)
        {
            if (!_begun) return;
            const now = Clock.currTime;
            _freezeActive = true;
            _freezeStartedAt = now;
            _phase = "frozen";
            _reason = reason;
            _lastHeartbeatAt = haveBeat ? iso(lastBeat) : "";
            _lastHeartbeatUnix = haveBeat ? lastBeat.toUnixTime() : 0;
            _lastBeatTime = lastBeat;
            _haveBeat = haveBeat;
            _context = context;
            _lastActivity = activity;
            writeStateLocked(now, lastBeat, haveBeat, context, activity,
                _phase, _reason, false);
            _lastSnapshotAt = now;
            _haveSnapshot = true;
            summary = "freeze detected: " ~ reason;
            appendLifecycleLocked(summary);
        }
    }
    catch (Throwable) {}
    if (summary.length)
        try logInfo("lifecycle: " ~ summary);
        catch (Throwable) {}
    autoShareIncidentIfChannel();
}

/// Clear the frozen state after the UI ticks again.
public void noteFreezeRecovered(string context, string activity)
{
    string summary;
    try
    {
        synchronized (_lock)
        {
            if (!_begun) return;
            const wasFrozen = _freezeActive;
            _freezeActive = false;
            _phase = "running";
            _reason = "";
            _context = context;
            _lastActivity = activity;
            const now = Clock.currTime;
            writeStateLocked(now, _lastBeatTime, _haveBeat, context, activity,
                _phase, _reason, false);
            _lastSnapshotAt = now;
            _haveSnapshot = true;
            if (wasFrozen)
            {
                const frozenFor = _freezeStartedAt.stdTime == 0
                    ? 0.0 : (now - _freezeStartedAt).total!"seconds";
                summary = "ui heartbeat recovered after freeze (" ~
                    to!string(frozenFor) ~ " s)";
                appendLifecycleLocked(summary);
            }
        }
    }
    catch (Throwable) {}
    if (summary.length)
        try logInfo("lifecycle: " ~ summary);
        catch (Throwable) {}
}

/// Mark the run as cleanly exited on normal process return.
public void markRunCleanExit(string reason)
{
    try
    {
        synchronized (_lock)
        {
            if (!_begun || _ended) return;
            _ended = true;
            _cleanExit = true;
            _freezeActive = false;
            _phase = "exiting";
            _reason = reason;
            const now = Clock.currTime;
            writeStateLocked(now, _lastBeatTime, _haveBeat, _context, _lastActivity,
                _phase, reason, true);
            _lastSnapshotAt = now;
            _haveSnapshot = true;
            appendLifecycleLocked("clean exit: " ~ reason);
        }
    }
    catch (Throwable) {}
    try flushLogs(500);
    catch (Throwable) {}
}

/// Reset module statics between isolated tests.
public void resetSupportLifecycleForTesting()
{
    synchronized (_lock)
    {
        _begun = false;
        _ended = false;
        _cleanExit = false;
        _runId = "";
        _startedAt = SysTime.init;
        _lastSnapshotAt = SysTime.init;
        _haveSnapshot = false;
        _lastHeartbeatAt = "";
        _lastHeartbeatUnix = 0;
        _lastBeatTime = SysTime.init;
        _haveBeat = false;
        _context = "";
        _lastActivity = "";
        _phase = "starting";
        _reason = "";
        _freezeActive = false;
        _freezeStartedAt = SysTime.init;
    }
}

private string tailText(string path, size_t limit)
{
    try
    {
        if (!exists(path)) return "(missing)\n";
        const size = getSize(path);
        if (size == 0) return "(empty)\n";
        const start = size > limit ? size - limit : 0;
        auto file = File(path, "rb");
        if (start > 0) file.seek(start);
        auto buffer = new ubyte[cast(size_t)(size - start)];
        auto got = file.rawRead(buffer);
        string text = cast(string) buffer[0 .. got.length];
        if (start > 0)
        {
            const newline = text.indexOf('\n');
            text = newline >= 0 ? text[newline .. $] : "";
        }
        return text.length ? text : "(empty)\n";
    }
    catch (Exception error)
    {
        return "(unreadable: " ~ error.msg ~ ")\n";
    }
}

private string redactSupportText(string text)
{
    try
    {
        text = text.replaceAll(regex(
            `(?i)\b(?:sk-|fsk_|gh[pousr]_|github_pat_)[A-Za-z0-9_-]{8,}`),
            "[REDACTED]");
        text = text.replaceAll(regex(
            `\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}`),
            "[REDACTED]");
        text = text.replaceAll(regex(
            `(?i)(?:api[_-]?key|password|passwd|secret|access[_-]?token|auth[_-]?token)[\w-]*\s*[:=]\s*(?:"[^"]*"|'[^']*'|[^\s,;<>]+)`),
            "[REDACTED]");
        text = text.replaceAll(regex(
            `(?i)Bearer\s+[A-Za-z0-9_+/=.~-]{8,}`), "[REDACTED]");
        text = text.replaceAll(regex(
            `(?i)(https?://)[^/\s@]+:[^/\s@]+@`), "[REDACTED]@");
    }
    catch (Throwable) {}
    return text;
}

/// Build a small local support report containing lifecycle, freeze, crash and
/// error-log tails. Chat contents and channel credentials are not included.
public string writeSupportReport()
{
    try
    {
        const dir = logsDir();
        mkdirRecurse(dir);
        const now = Clock.currTime;
        string exeText;
        try exeText = thisExePath();
        catch (Throwable) {}
        auto out_ = appender!string();
        out_.put("Aurora OpenCode support report\n");
        out_.put("generated: " ~ iso(now) ~ "\n");
        out_.put("buildTimestamp: " ~ __TIMESTAMP__ ~ "\n");
        out_.put("compilerVersion: " ~ to!string(__VERSION__) ~ "\n");
        out_.put("executable: " ~ exeText ~ "\n");
        out_.put("machineUptimeSeconds: " ~
            to!string(machineUptimeSeconds()) ~ "\n");
        out_.put("bootTimeUnix: " ~ to!string(bootTimeUnix(now)) ~ "\n");
        out_.put("chatContents: not included\n");
        out_.put("note: common credential patterns are redacted; review before sharing.\n");
        out_.put("\n=== session-state.json ===\n");
        out_.put(redactSupportText(tailText(runStatePath(), stateTailBytes)));
        out_.put("\n=== last-unclean-session.json ===\n");
        out_.put(redactSupportText(tailText(lastUncleanPath(), stateTailBytes)));
        out_.put("\n=== lifecycle.log ===\n");
        out_.put(redactSupportText(tailText(lifecycleLogPath(), lifecycleTailBytes)));
        out_.put("\n=== emergency.log ===\n");
        out_.put(redactSupportText(tailText(
            buildPath(dir, "emergency.log"), emergencyTailBytes)));
        out_.put("\n=== native-crash.log ===\n");
        out_.put(redactSupportText(tailText(
            buildPath(dir, "native-crash.log"), crashTailBytes)));
        out_.put("\n=== errors.log ===\n");
        out_.put(redactSupportText(tailText(
            buildPath(dir, "errors.log"), errorsTailBytes)));
        const path = buildPath(dir, "support-" ~
            to!string(now.toUnixTime()) ~ "-" ~ to!string(thisProcessID()) ~
            ".txt");
        write(path, out_.data);
        _lastSupportReportPath = path;
        try logInfo("support report written: " ~ path);
        catch (Throwable) {}
        return path;
    }
    catch (Throwable error)
    {
        try logError("support report failed: " ~ error.toString());
        catch (Throwable) {}
        return "";
    }
}

public string lastSupportReportPath()
{
    return _lastSupportReportPath;
}

private int runCurl(string[] args, out string output)
{
    auto result = execute(args, null, Config.suppressConsole);
    output = result.output;
    return result.status;
}

private void appendUploadLog(string line)
{
    try
    {
        mkdirRecurse(logsDir());
        auto file = File(uploadLogPath(), "a");
        file.write(iso(Clock.currTime) ~ " " ~ line ~ "\n");
        file.flush();
    }
    catch (Throwable) {}
}

private bool validChannel(string id, string key)
{
    if (!id.startsWith("fg_") || id.length != 19) return false;
    if (!key.startsWith("fsk_") || key.length < 8) return false;
    foreach (ch; id[3 .. $])
        if (!(ch >= '0' && ch <= '9') && !(ch >= 'a' && ch <= 'f'))
            return false;
    return true;
}

/// Build and publish the latest support report. With no existing channel this
/// creates a per-install Forge channel; future freeze/restart incidents reuse
/// it automatically. The report contains no chat text or channel credentials.
public SupportUploadResult shareSupportReport(string reportPath = "",
    SupportCommandRunner runner = null, bool createChannel = true)
{
    SupportUploadResult result;
    _uploadLock.lock();
    scope (exit) _uploadLock.unlock();
    try
    {
        if (runner is null)
            runner = delegate int(string[] args, out string output)
            {
                return runCurl(args, output);
            };
        result.localPath = reportPath.length ? reportPath : writeSupportReport();
        if (result.localPath.length == 0 || !exists(result.localPath))
            throw new Exception("support report could not be written");
        const configPath = supportChannelConfigPath();
        string channelId, key;
        if (exists(configPath))
        {
            try
            {
                auto parsed = parseJSON(readText(configPath));
                channelId = jsonFieldString(parsed, "id");
                key = jsonFieldString(parsed, "key");
            }
            catch (Exception) {}
        }
        if (!validChannel(channelId, key))
        {
            if (!createChannel)
                throw new Exception("support channel is not configured");
            string created;
            const status = runner(["curl.exe", "--fail", "--silent",
                "--show-error", "--max-time", "30", "--request", "POST",
                forgeUrl ~ "/api/key"], created);
            if (status != 0)
                throw new Exception("could not create support channel (curl exit " ~
                    to!string(status) ~ ")");
            auto parsed = parseJSON(created);
            channelId = jsonFieldString(parsed, "id");
            key = jsonFieldString(parsed, "key");
            if (!validChannel(channelId, key))
                throw new Exception("support channel response was invalid");
            mkdirRecurse(opencodeStateDirectory());
            write(configPath, "{\n  \"id\": \"" ~ channelId ~
                "\",\n  \"key\": \"" ~ key ~ "\"\n}\n");
        }
        string response;
        const uploadStatus = runner(["curl.exe", "--fail", "--silent",
            "--show-error", "--max-time", "60", "--request", "POST",
            "--header", "Authorization: Bearer " ~ key,
            "--header", "Content-Type: text/plain",
            "--data-binary", "@" ~ result.localPath,
            forgeUrl ~ "/api/files?path=" ~ remoteReportName], response);
        if (uploadStatus != 0)
            throw new Exception("support upload failed (curl exit " ~
                to!string(uploadStatus) ~ ")");
        result.url = forgeUrl ~ "/~/" ~ channelId ~ "/" ~ remoteReportName;
        string verified;
        const verifyStatus = runner(["curl.exe", "--fail", "--silent",
            "--show-error", "--location", "--max-time", "30", result.url],
            verified);
        if (verifyStatus != 0 || verified.length == 0)
            throw new Exception("uploaded support log could not be publicly verified");
        result.uploaded = true;
        try
        {
            mkdirRecurse(logsDir());
            write(channelUrlFile(), forgeUrl ~ "/~/" ~ channelId ~ "/\n");
        }
        catch (Throwable) {}
        appendUploadLog("uploaded " ~ result.url ~ " local=" ~
            result.localPath);
        try logInfo("support log uploaded: " ~ result.url);
        catch (Throwable) {}
    }
    catch (Exception error)
    {
        result.error = error.msg;
        appendUploadLog("failed: " ~ error.msg ~ " local=" ~ result.localPath);
        try logError("support log upload failed: " ~ error.msg);
        catch (Throwable) {}
    }
    return result;
}

/// Once the user has explicitly created/shared a support channel, future
/// freeze and unclean-restart incidents refresh its `support-latest.txt` on a
/// daemon thread without blocking startup or the watchdog.
private void autoShareIncidentIfChannel()
{
    try
        if (!exists(supportChannelConfigPath())) return;
    catch (Throwable)
        return;
    auto worker = new Thread({
        demoteBackgroundThread();
        auto result = shareSupportReport("", null, false);
        if (!result.uploaded)
            appendUploadLog("auto upload failed: " ~ result.error ~
                " local=" ~ result.localPath);
    });
    worker.isDaemon = true;
    try worker.start();
    catch (Throwable) {}
}