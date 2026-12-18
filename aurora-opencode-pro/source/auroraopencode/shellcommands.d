module auroraopencode.shellcommands;

import auroraopencode.core : opencodeStateDirectory;
import core.sync.mutex : Mutex;
import std.algorithm : endsWith, startsWith;
import std.array : join;
import std.datetime : Clock;
import std.exception : collectException;
import std.file : exists, getSize, mkdirRecurse, remove, rename;
import std.json : JSONValue;
import std.path : baseName, buildPath;
import std.process : thisProcessID;
import std.stdio : File;
import std.string : indexOf, strip, toLower;

/// Append-only JSON Lines journal for shell launches, one object per command.
/// Kept beside the other application logs so a replacement tool can inspect
/// the real PowerShell, pwsh, cmd.exe, and .bat/.cmd invocations.
public enum shellCommandLogName = "shell-commands.jsonl";
public enum shellCommandLogPreviousName = "shell-commands.previous.jsonl";
public enum ulong shellCommandLogRotationBytes = 8UL * 1024 * 1024;

public struct ShellCommandInfo
{
    string kind;
    string program;
    string[] args;
    string command;
    string commandLine;
}

public string shellCommandLogPath()
{
    return buildPath(buildPath(opencodeStateDirectory(), "logs"),
        shellCommandLogName);
}

/// Detect a PowerShell, cmd.exe, or batch-script argv. Non-shell programs
/// return false so the log stays focused on the commands to replace.
public bool detectShellCommand(string[] argv, out ShellCommandInfo info)
{
    if (argv.length == 0 || argv[0].length == 0) return false;
    const name = baseName(argv[0]).toLower();
    string stem = name;
    if (name.endsWith(".exe") && name.length > 4) stem = name[0 .. $ - 4];
    if (name.endsWith(".bat") || name.endsWith(".cmd"))
        info.kind = "batch";
    else if (stem == "powershell")
        info.kind = "powershell";
    else if (stem == "pwsh")
        info.kind = "pwsh";
    else if (stem == "cmd")
        info.kind = "cmd";
    else
        return false;

    info.program = argv[0];
    info.args = argv.length > 1 ? argv[1 .. $].dup : null;
    info.commandLine = join(argv, " ");
    if (info.kind == "powershell" || info.kind == "pwsh")
        info.command = powerShellPayload(info.args);
    else if (info.kind == "cmd")
        info.command = cmdPayload(info.args);
    else
        info.command = info.args.length ? join(info.args, " ") : "";
    return true;
}

private bool isPowerShellCommandOption(string arg, out string attached)
{
    attached = "";
    const lower = arg.strip.toLower;
    if (lower == "-command" || lower == "/command" ||
        lower == "-c" || lower == "/c")
        return true;
    foreach (prefix; ["-command:", "/command:", "-c:", "/c:"])
        if (lower.startsWith(prefix))
        {
            const colon = arg.indexOf(':');
            if (colon >= 0) attached = arg[colon + 1 .. $];
            return true;
        }
    return false;
}

private string powerShellPayload(string[] args)
{
    foreach (index, arg; args)
    {
        string attached;
        if (!isPowerShellCommandOption(arg, attached)) continue;
        if (attached.length) return attached;
        if (index + 1 < args.length) return join(args[index + 1 .. $], " ");
        return "";
    }
    return args.length ? join(args, " ") : "";
}

private bool isCmdCommandSwitch(string arg)
{
    const lower = arg.strip.toLower;
    return lower == "/c" || lower == "/k" || lower == "-c" || lower == "-k";
}

private string cmdPayload(string[] args)
{
    foreach (index, arg; args)
        if (isCmdCommandSwitch(arg))
            return index + 1 < args.length
                ? join(args[index + 1 .. $], " ") : "";
    return args.length ? join(args, " ") : "";
}

private __gshared Mutex _shellCommandLogMutex;
shared static this()
{
    _shellCommandLogMutex = new Mutex();
}

/// Append one structured launch record when `argv` targets a shell or batch
/// script. Logging is best-effort and never changes process-launch behavior.
public bool logShellCommand(string[] argv, string workdir, string toolName,
    bool background)
{
    ShellCommandInfo info;
    if (!detectShellCommand(argv, info)) return false;
    try
    {
        JSONValue record;
        record["time"] = Clock.currTime.toLocalTime.toISOExtString();
        record["event"] = "shell-command";
        record["kind"] = info.kind;
        record["tool"] = toolName;
        record["background"] = background;
        record["program"] = info.program;
        auto args = JSONValue.emptyArray;
        foreach (arg; info.args) args.array ~= JSONValue(arg);
        record["args"] = args;
        record["command"] = info.command;
        record["commandLine"] = info.commandLine;
        record["workdir"] = workdir;
        record["pid"] = cast(long) thisProcessID;
        appendShellCommandRecord(record.toString());
        return true;
    }
    catch (Exception)
    {
        return false;
    }
}

private void appendShellCommandRecord(string record)
{
    synchronized (_shellCommandLogMutex)
    {
        const directory = buildPath(opencodeStateDirectory(), "logs");
        if (!exists(directory)) mkdirRecurse(directory);
        const path = buildPath(directory, shellCommandLogName);
        if (exists(path) && getSize(path) >= shellCommandLogRotationBytes)
        {
            const previous = buildPath(directory, shellCommandLogPreviousName);
            if (exists(previous)) remove(previous);
            rename(path, previous);
        }
        auto file = File(path, "a");
        scope (exit) collectException(file.close());
        file.writeln(record);
        file.flush();
    }
}
