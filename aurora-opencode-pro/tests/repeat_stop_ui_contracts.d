module repeat_stop_ui_contracts;

import aurora;
import auroraopencode.core;
import auroraopencode.appui;
import auroraopencode.toolprogresspolicy : toolRepeatStopAt;
import auroraopencode.tools : runFilesystemHelperMode;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.file : mkdirRecurse, write, tempDir;
import std.path : absolutePath, buildPath;
import std.conv : to;
import std.string : indexOf;
import std.stdio : writeln;

int main(string[] arguments)
{
    const helper = runFilesystemHelperMode(arguments); if (helper >= 0) return helper;
    const directory = absolutePath(buildPath(tempDir(),
        "aurora-repeat-stop-" ~ to!string(MonoTime.currTime.ticks)));
    const workspace = buildPath(directory, "sandbox");
    const state = buildPath(directory, "state");
    mkdirRecurse(workspace);
    write(buildPath(workspace, "note.txt"), "hello from the repeat fixture\n");
    setOpencodeStateDirectoryForTesting(state);
    Settings settings;
    settings.baseUrl = "http://127.0.0.1:9/v1"; settings.apiKey = "fixture";
    settings.workspace = workspace; settings.toolsEnabled = true;
    settings.legacyTools = false; settings.quickTitle = false;
    saveSettings(settings);
    WindowOptions options; options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window); window.setRoot(root);
    scope(exit) root.shutdownClient();
    void pump()
    {
        window.onNativeTick(0.05); root.projectTranscriptForTesting();
        Thread.sleep(2.msecs);
    }
    auto deadline = MonoTime.currTime + 5.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < deadline) pump();
    assert(!root.startupPendingForTesting());
    root.pauseToolContinuationForTesting();

    enum string argumentsJson = `{"filePath":"note.txt"}`;

    // An identical batch repeated to the bound is not executed again. The
    // newest result is already recorded, so another round would only re-send
    // the whole transcript. The turn settles with the unfinished task intact
    // and Continue available for a different approach.
    root.newChatForTesting();
    root.addConversationForTesting(["user"],
        ["Read the note without repeating forever"]);
    root.setTaskStateForTesting("Read the note", "active", "not_required");
    root.addConversationForTesting(["assistant"], [""]);
    OpenCodeToolCall stopped = OpenCodeToolCall("stop-read", "read", argumentsJson);
    root.setRepeatedToolBatchForTesting(stopped, toolRepeatStopAt - 1);
    const before = root.toolMessageCountForTesting();
    root.injectToolCallsForTesting([stopped]);
    assert(root.toolMessageCountForTesting() == before + 1,
        "the stopped batch did not record a skipped result");
    assert(root.lastToolResultForTesting().indexOf("Tool call skipped") >= 0,
        "the repeated batch executed instead of stopping: " ~
        root.lastToolResultForTesting());
    assert(root.toolRepeatCountForTesting() == toolRepeatStopAt,
        "the stop did not observe the repeat bound");
    assert(root.pendingToolResultsForTesting() == 0,
        "the stopped batch left a tool result pending");
    assert(root.turnStatusForTesting() == "completed",
        "the stop did not settle the turn: " ~ root.turnStatusForTesting());
    assert(root.taskStatusForTesting() == "active",
        "the stop discarded the unfinished task");
    assert(root.sessionCanContinueForTesting(),
        "the stop left no Continue affordance for a fresh attempt");
    foreach (_; 0 .. 5) pump();
    assert(root.toolMessageCountForTesting() == before + 1,
        "the stopped batch executed again after settling");
    assert(root.pendingToolResultsForTesting() == 0);
    writeln("PASS an identical tool batch stops at the bound instead of running forever");

    // A conversation must not inherit the previous repeat budget: its first
    // legitimate identical call still executes.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["Read the note once"]);
    root.setTaskStateForTesting("Read the note", "active", "not_required");
    root.addConversationForTesting(["assistant"], [""]);
    OpenCodeToolCall fresh = OpenCodeToolCall("fresh-read", "read", argumentsJson);
    const freshBefore = root.toolMessageCountForTesting();
    root.injectToolCallsForTesting([fresh]);
    const freshDeadline = MonoTime.currTime + 10.seconds;
    while ((root.toolMessageCountForTesting() < freshBefore + 1 ||
        root.pendingToolResultsForTesting() > 0) &&
        MonoTime.currTime < freshDeadline) pump();
    assert(root.toolMessageCountForTesting() == freshBefore + 1,
        "the fresh chat did not execute its first call: " ~
        root.lastToolResultForTesting());
    assert(root.lastToolResultForTesting().indexOf("Tool call skipped") < 0,
        "the new chat inherited the previous repeat budget: " ~
        root.lastToolResultForTesting());
    assert(root.lastToolResultForTesting().indexOf("hello from the repeat fixture") >= 0,
        "the fresh read did not return the fixture contents: " ~
        root.lastToolResultForTesting());
    assert(root.toolRepeatCountForTesting() == 1,
        "the new chat did not restart the repeat count: " ~
        to!string(root.toolRepeatCountForTesting()));
    writeln("PASS a new conversation restarts the repeat budget instead of stopping its first call");

    window.close();
    return 0;
}
