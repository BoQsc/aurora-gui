module shell_command_log_test;

import auroraopencode.core : OpenCodeToolCall, setOpencodeStateDirectoryForTesting;
import auroraopencode.shellcommands : ShellCommandInfo, detectShellCommand,
    logShellCommand, shellCommandLogName, shellCommandLogPath,
    shellCommandLogPreviousName, shellCommandLogRotationBytes;
import auroraopencode.tools : executeTool;
import core.thread : Thread;
import core.time : msecs;
import std.array : replicate;
import std.conv : to;
import std.exception : collectException;
import std.file : exists, getSize, mkdirRecurse, readText, rmdirRecurse,
    tempDir, write;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath;
import std.string : indexOf, splitLines;
import std.stdio : writeln;
import std.uuid : randomUUID;

private OpenCodeToolCall makeCall(string name, string args)
{
    OpenCodeToolCall call;
    call.id = "shell-log-test";
    call.name = name;
    call.arguments = args;
    return call;
}

private JSONValue[] readRecords(string path)
{
    JSONValue[] records;
    if (!exists(path)) return records;
    foreach (line; readText(path).splitLines())
    {
        if (line.length == 0) continue;
        auto value = parseJSON(line);
        assert(value.type == JSONType.object);
        records ~= value;
    }
    return records;
}

private JSONValue findRecord(JSONValue[] records, string tool,
    string command, bool background)
{
    foreach (record; records)
    {
        auto foundTool = "tool" in record.object;
        auto foundCommand = "command" in record.object;
        auto foundBackground = "background" in record.object;
        if (foundTool is null || foundCommand is null ||
            foundBackground is null) continue;
        if (foundTool.type != JSONType.string ||
            foundCommand.type != JSONType.string) continue;
        if (foundTool.str != tool || foundCommand.str != command) continue;
        if ((foundBackground.type == JSONType.true_) == background)
            return record;
    }
    assert(false, "missing shell log record for " ~ tool ~ ": " ~ command);
    return JSONValue.init;
}

private void checkDetection()
{
    ShellCommandInfo info;
    assert(detectShellCommand(["powershell.exe", "-NoLogo", "-NoProfile",
        "-NonInteractive", "-Command", "Write-Output ps-ok"], info));
    assert(info.kind == "powershell" && info.program == "powershell.exe");
    assert(info.command == "Write-Output ps-ok");
    assert(info.args.length == 5);

    assert(detectShellCommand(["pwsh.exe", "-Command", "1 + 1"], info));
    assert(info.kind == "pwsh" && info.command == "1 + 1");

    assert(detectShellCommand(["cmd.exe", "/d", "/s", "/c", "echo", "ok"],
        info));
    assert(info.kind == "cmd" && info.program == "cmd.exe");
    assert(info.command == "echo ok");

    assert(detectShellCommand([`C:\repo\tools\build.CMD`, "/quiet", "x"],
        info));
    assert(info.kind == "batch" && info.program == `C:\repo\tools\build.CMD`);
    assert(info.command == "/quiet x");

    assert(detectShellCommand(["powershell.bat"], info));
    assert(info.kind == "batch");

    assert(!detectShellCommand(["git", "status"], info));
    assert(!detectShellCommand(["python.exe", "-c", "pass"], info));
    assert(!detectShellCommand([], info));

    version (Windows)
    {
        assert(detectShellCommand([`C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe`,
            "-Command", "Get-Date"], info));
        assert(info.kind == "powershell" && info.command == "Get-Date");
        assert(detectShellCommand([`C:\Windows\System32\cmd.exe`,
            "/d", "/c", "echo", "path"], info));
        assert(info.kind == "cmd" && info.command == "echo path");
    }
}

version (Windows)
private void checkLaunches(string workspace, string logPath)
{
    auto cmdResult = executeTool(makeCall("bash",
        `{"command":"echo log-cmd-ok","shell":"cmd"}`), workspace);
    assert(!cmdResult.failed, "cmd failed: " ~ cmdResult.output);
    assert(cmdResult.output.indexOf("log-cmd-ok") >= 0);

    auto psResult = executeTool(makeCall("bash",
        `{"command":"Write-Output log-ps-ok","shell":"powershell"}`),
        workspace);
    assert(!psResult.failed, "powershell failed: " ~ psResult.output);
    assert(psResult.output.indexOf("log-ps-ok") >= 0);

    auto runResult = executeTool(makeCall("run",
        `{"program":"cmd.exe","args":["/d","/c","echo","log-run-ok"]}`),
        workspace);
    assert(!runResult.failed, "run failed: " ~ runResult.output);

    auto background = executeTool(makeCall("run",
        `{"program":"cmd.exe","args":["/d","/c","echo","log-bg-ok"],"background":true}`),
        workspace);
    assert(!background.failed,
        "background run failed: " ~ background.output);
    const marker = background.output.indexOf("processId: ");
    assert(marker >= 0, "no background process id: " ~ background.output);
    auto idBody = background.output[marker + 11 .. $];
    const lineEnd = idBody.indexOf('\n');
    const processId = lineEnd >= 0 ? idBody[0 .. lineEnd] : idBody;
    string status;
    foreach (_; 0 .. 60)
    {
        auto statusResult = executeTool(makeCall("process",
            `{"action":"status","processId":"` ~ processId ~ `"}`),
            workspace);
        assert(!statusResult.failed, statusResult.output);
        status = statusResult.output;
        if (status.indexOf("status: exited") >= 0) break;
        Thread.sleep(msecs(100));
    }
    assert(status.indexOf("status: exited") >= 0,
        "background command did not exit: " ~ status);
    auto removed = executeTool(makeCall("process",
        `{"action":"remove","processId":"` ~ processId ~ `"}`), workspace);
    assert(!removed.failed, removed.output);

    auto records = readRecords(logPath);
    assert(records.length == 4,
        "expected 4 shell records, got " ~ to!string(records.length));

    auto cmdRecord = findRecord(records, "bash", "echo log-cmd-ok", false);
    assert(cmdRecord["kind"].str == "cmd");
    assert(cmdRecord["program"].str == "cmd.exe");
    assert(cmdRecord["args"].type == JSONType.array);
    assert(cmdRecord["args"].array.length == 4);
    assert(cmdRecord["workdir"].str == workspace);
    assert(cmdRecord["time"].str.length > 0);
    assert(cmdRecord["commandLine"].str.indexOf("echo log-cmd-ok") >= 0);
    assert(cmdRecord["pid"].type == JSONType.integer &&
        cmdRecord["pid"].integer > 0);

    auto psRecord = findRecord(records, "bash", "Write-Output log-ps-ok", false);
    assert(psRecord["kind"].str == "powershell");
    assert(psRecord["program"].str == "powershell.exe");

    auto runRecord = findRecord(records, "run", "echo log-run-ok", false);
    assert(runRecord["kind"].str == "cmd");

    auto bgRecord = findRecord(records, "run", "echo log-bg-ok", true);
    assert(bgRecord["kind"].str == "cmd");

    auto nonShell = executeTool(makeCall("run",
        `{"program":"where.exe","args":["cmd.exe"]}`), workspace);
    assert(!nonShell.failed, "where.exe failed: " ~ nonShell.output);
    assert(readRecords(logPath).length == records.length,
        "a non-shell program was written to the shell command log");
}
else
private void checkLaunches(string workspace, string logPath)
{
    assert(logShellCommand(["cmd.exe", "/d", "/c", "echo", "log-cmd-ok"],
        workspace, "bash", false));
    auto records = readRecords(logPath);
    assert(records.length == 1);
    assert(findRecord(records, "bash", "echo log-cmd-ok", false)["kind"].str == "cmd");
}

private Thread concurrentWorker(int workerId, bool[] results, string workspace)
{
    return new Thread({
        foreach (step; 0 .. 5)
        {
            const index = workerId * 5 + step;
            results[index] = logShellCommand(
                ["cmd.exe", "/d", "/c", "echo",
                    "parallel-" ~ to!string(workerId) ~ "-" ~ to!string(step)],
                workspace, "parallel", step % 2 == 0);
        }
    });
}

private void checkConcurrentAppends(string workspace, string logPath)
{
    const before = readRecords(logPath).length;
    auto results = new bool[20];
    Thread[] workers;
    foreach (worker; 0 .. 4)
        workers ~= concurrentWorker(worker, results, workspace);
    foreach (thread; workers) thread.start();
    foreach (thread; workers) thread.join();
    foreach (ok; results) assert(ok, "concurrent shell log append failed");
    auto records = readRecords(logPath);
    assert(records.length == before + 20,
        "concurrent appends produced " ~ to!string(records.length - before) ~
        " records instead of 20");
    assert(findRecord(records, "parallel", "echo parallel-3-4", true)["kind"].str == "cmd");
}

private void checkRotation(string workspace, string logPath)
{
    const directory = buildPath(workspace, "..", "state", "logs");
    const previous = buildPath(directory, shellCommandLogPreviousName);
    const fillerLength = cast(size_t)(shellCommandLogRotationBytes + 1);
    write(logPath, replicate("x", fillerLength));
    write(previous, "old-previous");
    assert(logShellCommand(["cmd.exe", "/d", "/c", "echo", "after-rotate"],
        workspace, "rotate", true));
    assert(exists(previous), "oversized shell log was not rotated");
    assert(getSize(previous) == fillerLength,
        "rotation did not preserve the previous record file");
    auto rotated = readRecords(logPath);
    assert(rotated.length == 1,
        "new shell log should contain only the post-rotation record");
    assert(rotated[0]["command"].str == "echo after-rotate");
    assert(rotated[0]["tool"].str == "rotate");
    assert(rotated[0]["background"].type == JSONType.true_);
}

int main()
{
    checkDetection();

    const root = buildPath(tempDir(), "aurora-shell-log-test-" ~
        randomUUID().toString());
    const workspace = buildPath(root, "workspace");
    const state = buildPath(root, "state");
    mkdirRecurse(workspace);
    mkdirRecurse(state);
    scope (exit)
    {
        if (exists(root)) collectException(rmdirRecurse(root));
    }
    setOpencodeStateDirectoryForTesting(state);
    const logPath = shellCommandLogPath();
    assert(logPath == buildPath(state, "logs", shellCommandLogName));

    checkLaunches(workspace, logPath);
    checkConcurrentAppends(workspace, logPath);
    checkRotation(workspace, logPath);

    writeln("shell command logging test passed.");
    return 0;
}
