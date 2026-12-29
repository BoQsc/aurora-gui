module opencodelite.command;

import aurorahost.text_preview : previewText;
import core.sys.windows.windows;
import core.stdc.string : memmove;
import opencodelite.http : Cancellation;
import opencodelite.settings : defaultSettingsPath;
import std.conv : to;
import std.datetime : Clock;
import std.datetime.stopwatch : StopWatch;
import std.exception : enforce;
import std.file : exists, mkdirRecurse, remove, write;
import std.path : buildPath, dirName;
import std.string : indexOf, lastIndexOf, replace, strip;
import std.utf : toUTF16, toUTF16z, toUTF8, validate;

private void removeIfExists(string path) nothrow
{
    try
    {
        if (exists(path))
            remove(path);
    }
    catch (Exception)
    {
    }
}

private string sanitizeCommandOutput(const(ubyte)[] bytes)
{
    auto text = cast(string) bytes;
    try
    {
        validate(text);
        return text;
    }
    catch (Exception)
    {
        char[] cleaned;
        cleaned.reserve(text.length);
        foreach (char ch; text)
            cleaned ~= ((cast(ubyte) ch) < 0x80 ? ch : '?');
        return cast(string) cleaned;
    }
}

// Keep both the start of the command output and the newest diagnostics.
// Drain continuously: no growing log file and no blocked child on a full pipe.
private struct OutputTail
{
    ubyte[8000] data;
    size_t used;
    bool clipped;

    void append(const(ubyte)[] chunk)
    {
        enum head = 4800;
        if (chunk.length > data.length - used)
        {
            clipped = true;
            const keep = data.length - head;
            if (used < head)
            {
                data[used .. head] = chunk[0 .. head - used];
                chunk = chunk[head - used .. $];
            }
            if (chunk.length >= keep)
            {
                data[head .. $] = chunk[$ - keep .. $];
                used = data.length;
                return;
            }
            const n = keep - chunk.length;
            memmove(&data[head], &data[used - n], n);
            used = head + n;
        }
        data[used .. used + chunk.length] = chunk[];
        used += chunk.length;
    }

    string text()
    {
        if (!clipped) return sanitizeCommandOutput(data[0 .. used].idup).strip;
        return sanitizeCommandOutput(data[0 .. 4800].idup).strip ~
            "\n…[middle truncated]…\n" ~ sanitizeCommandOutput(data[4800 .. used].idup).strip;
    }
}

string runWorkspaceCommand(string root, string command, int timeoutSeconds,
    Cancellation cancellation, scope void delegate(string) outputLine = null)
{
    enforce(command.length && command.length <= 16000 && command.indexOf('\0') < 0,
        "Supply a command of at most 16 KB.");
    if (timeoutSeconds <= 0) timeoutSeconds = 30;
    if (timeoutSeconds > 120) timeoutSeconds = 120;
    const directory = dirName(defaultSettingsPath());
    if (!exists(directory)) mkdirRecurse(directory);
    const batch = buildPath(directory, "command-" ~ to!string(Clock.currTime.stdTime) ~
        "-" ~ to!string(GetCurrentThreadId()) ~ ".cmd");
    scope (exit) removeIfExists(batch);
    const body = command.replace("\r\n", "\n").replace("\n", "\r\n");
    write(batch, "@echo off\r\n@chcp 65001 >nul\r\n" ~ body ~ "\r\n");

    // The job owns the entire approved command tree, even if Lite closes
    // while a child build is running. It does not sandbox filesystem access.
    auto job = CreateJobObjectW(null, null);
    enforce(job !is null, "Could not create the command job.");
    scope (exit) CloseHandle(job);
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits;
    enum killOnClose = 0x2000;
    limits.BasicLimitInformation.LimitFlags = killOnClose;
    enforce(SetInformationJobObject(job, JOBOBJECTINFOCLASS.JobObjectExtendedLimitInformation,
        &limits, limits.sizeof), "Could not enable command cleanup.");

    auto security = SECURITY_ATTRIBUTES(SECURITY_ATTRIBUTES.sizeof, null, TRUE);
    HANDLE reader, writer;
    enforce(CreatePipe(&reader, &writer, &security, 65536), "Could not capture command output.");
    scope (exit)
    {
        CloseHandle(reader);
        if (writer !is null) CloseHandle(writer);
    }
    enforce(SetHandleInformation(reader, HANDLE_FLAG_INHERIT, 0), "Could not secure the output pipe.");
    auto input = CreateFileW("NUL"w.ptr, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
        &security, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
    enforce(input != INVALID_HANDLE_VALUE, "Could not open command input.");
    scope (exit) CloseHandle(input);
    STARTUPINFOW startup;
    startup.cb = startup.sizeof;
    startup.dwFlags = STARTF_USESTDHANDLES;
    startup.hStdInput = input;
    startup.hStdOutput = startup.hStdError = writer;
    PROCESS_INFORMATION process;
    wchar[512] system;
    const n = GetSystemDirectoryW(system.ptr, system.length);
    enforce(n && n < system.length, "Windows system directory unavailable.");
    const shell = buildPath(toUTF8(system[0 .. n]), "cmd.exe");
    auto line = toUTF16("cmd.exe /d /s /c \"\"" ~ batch ~ "\"\"\0").dup;
    enforce(CreateProcessW(toUTF16z(shell), line.ptr, null, null, TRUE,
        CREATE_NO_WINDOW | CREATE_SUSPENDED, null, toUTF16z(root), &startup, &process),
        "Could not start cmd.exe in the workspace.");
    scope (exit) { CloseHandle(process.hThread); CloseHandle(process.hProcess); }
    CloseHandle(writer);
    writer = null;
    if (!AssignProcessToJobObject(job, process.hProcess) ||
        ResumeThread(process.hThread) == DWORD.max)
    {
        TerminateProcess(process.hProcess, 1);
        throw new Exception("Could not supervise the command. No command was run.");
    }

    StopWatch watch;
    watch.start();
    OutputTail output;
    long nextProgress;
    bool exited;
    while (true)
    {
        const elapsed = watch.peek.total!"msecs";
        const canceled = cancellation !is null && cancellation.requested();
        if (canceled || elapsed >= timeoutSeconds * 1000L)
        {
            TerminateJobObject(job, 1);
            WaitForSingleObject(process.hProcess, 2000);
            return (canceled ? "Command canceled." : "Command timed out after " ~
                to!string(timeoutSeconds) ~ "s.") ~ "\n" ~ output.text();
        }
        DWORD available, count;
        if (PeekNamedPipe(reader, null, 0, null, &available, null) && available)
        {
            ubyte[16384] bytes;
            if (ReadFile(reader, bytes.ptr, available > bytes.length ?
                    cast(DWORD) bytes.length : available, &count, null) && count)
            {
                output.append(bytes[0 .. count]);
                if (outputLine !is null && elapsed >= nextProgress)
                {
                    auto recent = output.text();
                    const last = recent.lastIndexOf('\n');
                    if (last >= 0) recent = recent[last + 1 .. $];
                    if (recent.length) outputLine(previewText(recent.replace("\r", " "), 160));
                    nextProgress = elapsed + 250;
                }
                continue;
            }
        }
        if (exited) break;
        exited = WaitForSingleObject(process.hProcess, 25) == WAIT_OBJECT_0;
        if (exited) TerminateJobObject(job, 1); // No detached background commands.
    }
    DWORD code;
    enforce(GetExitCodeProcess(process.hProcess, &code), "Could not read the command exit code.");
    return "Exit code: " ~ to!string(code) ~ "\n" ~ output.text();
}
