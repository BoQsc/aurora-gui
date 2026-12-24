module support_channel_contracts;

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core : opencodeTheme, setOpencodeStateDirectoryForTesting;
import auroraopencode.supportlog;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.algorithm : canFind;
import std.array : join;
import std.conv : to;
import std.datetime : Clock;
import std.file : exists, mkdirRecurse, readText, write;
import std.path : buildPath;
import std.process : environment;
import std.stdio : stdout, writeln;

private void say(string text)
{
    writeln(text);
    stdout.flush();
}

private void require(bool ok, string message)
{
    if (ok) return;
    say("FAIL " ~ message);
    throw new Exception(message);
}

int main()
{
    const state = buildPath(environment.get("TEMP", "."),
        "aurora-support-contracts-" ~ to!string(Clock.currTime.stdTime));
    mkdirRecurse(state);
    setOpencodeStateDirectoryForTesting(state);
    const logs = buildPath(state, "logs");
    mkdirRecurse(logs);
    write(buildPath(logs, "errors.log"),
        "normal startup line\napiKey=supersecret123\nsk-abcdefghijklmnop1234\n");

    resetSupportLifecycleForTesting();
    beginRunLifecycle();
    writeRunSnapshot(Clock.currTime, true, "main-window", "streaming turn");
    noteFreezeDetected("test freeze", Clock.currTime, true, "main-window",
        "streaming turn");
    noteFreezeRecovered("main-window", "recovered");
    require(exists(runStatePath()), "session-state.json was not written");
    require(exists(lifecycleLogPath()), "lifecycle.log was not written");

    // Simulate the process dying without a clean exit, then starting again.
    resetSupportLifecycleForTesting();
    beginRunLifecycle();
    const unclean = buildPath(logs, "last-unclean-session.json");
    require(exists(unclean), "unclean previous run was not recorded");
    const uncleanText = readText(unclean);
    require(uncleanText.canFind("\"cleanExit\": false"),
        "unclean snapshot did not preserve cleanExit=false");
    const lifecycle = readText(lifecycleLogPath());
    require(lifecycle.canFind("freeze detected: test freeze"),
        "lifecycle log lost the freeze event");
    require(lifecycle.canFind("previous run ended without a clean exit") ||
        lifecycle.canFind("freeze detected"),
        "lifecycle log is missing startup/recovery evidence");

    const reportPath = writeSupportReport();
    require(reportPath.length > 0 && exists(reportPath),
        "support report was not written");
    const report = readText(reportPath);
    require(report.canFind("=== session-state.json ==="),
        "support report is missing session state");
    require(report.canFind("=== lifecycle.log ===") &&
        report.canFind("=== emergency.log ===") &&
        report.canFind("=== errors.log ==="),
        "support report is missing a diagnostic log section");
    require(report.canFind("[REDACTED]"),
        "credential patterns were not redacted");
    require(!report.canFind("supersecret123") &&
        !report.canFind("sk-abcdefghijklmnop1234"),
        "support report leaked a credential");
    require(report.canFind("chatContents: not included"),
        "support report did not state chat exclusion");

    string[] calls;
    int fake(string[] args, out string output)
    {
        const command = args.join(" ");
        calls ~= command;
        if (command.canFind("/api/key"))
        {
            output = `{"id":"fg_0123456789abcdef","key":"fsk_testsecret123"}`;
            return 0;
        }
        if (command.canFind("/api/files?path="))
        {
            output = "";
            return 0;
        }
        if (command.canFind("https://forge.boqsc.eu/~/"))
        {
            output = "Aurora OpenCode support report\n";
            return 0;
        }
        output = "unexpected command";
        return 1;
    }
    auto uploaded = shareSupportReport(reportPath, &fake, true);
    require(uploaded.uploaded, "sharing failed: " ~ uploaded.error);
    require(uploaded.url ==
        "https://forge.boqsc.eu/~/fg_0123456789abcdef/support-latest.txt",
        "unexpected support URL: " ~ uploaded.url);
    require(exists(supportChannelConfigPath()),
        "support channel was not persisted");
    require(calls.length == 3, "expected create, upload, and verify calls");
    require(calls[0].canFind("/api/key"), "channel create call missing");
    require(calls[1].canFind("fsk_testsecret123"),
        "upload did not use the channel key");
    require(calls[2].canFind(uploaded.url),
        "upload was not verified at the public URL");

    calls = null;
    auto reused = shareSupportReport(reportPath, &fake, false);
    require(reused.uploaded, "reused-channel sharing failed: " ~ reused.error);
    require(calls.length == 2, "existing channel should skip creation");
    require(!calls[0].canFind("/api/key"), "existing channel was recreated");

    int failRunner(string[] args, out string output)
    {
        output = "";
        return 7;
    }
    auto failed = shareSupportReport(reportPath, &failRunner, false);
    require(!failed.uploaded && failed.error.length > 0,
        "share failure was not reported");

    WindowOptions options;
    options.width = 1000;
    options.height = 700;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window);
    window.setRoot(root);
    scope (exit) { root.shutdownClient(); window.close(); }
    auto driver = new UiTestDriver(window);
    const deadline = MonoTime.currTime + 15.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < deadline)
    {
        root.tickTree(0.02);
        root.projectTranscriptForTesting();
        driver.paint();
        Thread.sleep(2.msecs);
    }
    require(!root.startupPendingForTesting(), "startup did not finish");
    require(root.supportButtonsPresentForTesting(),
        "Settings Support controls are missing");
    root.clickSupportSaveForTesting();
    require(root.supportStatusTextForTesting().canFind(
        "Support report saved:"), "Save support report did not update status");
    root.supportShareForTesting = delegate()
    {
        SupportUploadResult result;
        result.uploaded = true;
        result.url = "https://forge.boqsc.eu/~/fg_0123456789abcdef/support-latest.txt";
        result.localPath = reportPath;
        return result;
    };
    root.clickSupportShareForTesting();
    const shareDeadline = MonoTime.currTime + 5.seconds;
    while (MonoTime.currTime < shareDeadline &&
        !root.supportStatusTextForTesting().canFind("Support log shared"))
    {
        root.tickTree(0.02);
        driver.paint();
        Thread.sleep(2.msecs);
    }
    require(root.supportStatusTextForTesting().canFind("Support log shared") &&
        root.supportStatusTextForTesting().canFind("support-latest.txt"),
        "Support log share did not complete or show the URL: " ~
        root.supportStatusTextForTesting());
    say("PASS support_channel_contracts");
    return 0;
}
