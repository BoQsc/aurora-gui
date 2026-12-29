module ui_tool_freeze_contracts;

// The window thread must stay responsive while tools are running: one service
// pass must return to paint/input instead of draining an unbounded burst of
// tool events, and a huge streamed tool body must only cost the tail preview
// rather than splitting megabytes of output on every progress snapshot.

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core;
import core.thread : Thread;
import core.time : MonoTime, seconds, msecs;
import std.array : appender;
import std.conv : to;
import std.file : mkdirRecurse, write;
import std.path : absolutePath, buildPath;
import std.stdio : writeln;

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

int main()
{
    const workspace = absolutePath("ui-tool-freeze-" ~ to!string(MonoTime.currTime.ticks));
    mkdirRecurse(workspace);
    setOpencodeStateDirectoryForTesting(buildPath(workspace, "state"));
    Settings settings; settings.workspace = workspace; settings.baseUrl = "http://127.0.0.1:9";
    settings.quickTitle = false; saveSettings(settings);
    WindowOptions options; options.width = 1200; options.height = 800;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window); window.setRoot(root);
    scope (exit) { root.shutdownClient(); window.close(); }
    auto driver = new UiTestDriver(window);
    void pump()
    {
        window.onNativeTick(0.02);
        root.projectTranscriptForTesting();
        assert(driver.paint());
        Thread.sleep(2.msecs);
    }
    const ready = MonoTime.currTime + 5.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < ready) pump();
    assert(!root.startupPendingForTesting());

    // The foreground service pass must stop at its time budget after making
    // progress, leaving the rest of the drained events for the next frame.
    root.newChatForTesting();
    root.pauseToolContinuationForTesting();
    root.addConversationForTesting(["user"], ["Service budget"]);
    foreach (_; 0 .. 5) pump();
    assert(root.pendingServiceEventsForTesting() == 0);
    root.setServiceExecutionBudgetForTesting(1);
    foreach (i; 0 .. 6) root.queueStatusEventForTesting("budget " ~ to!string(i));
    root.tickTree(0.02);
    const remaining = root.pendingServiceEventsForTesting();
    assert(remaining == 5,
        "foreground service pass did not yield after one event: remaining=" ~
        to!string(remaining));
    root.setServiceExecutionBudgetForTesting(0);
    const drainDeadline = MonoTime.currTime + 3.seconds;
    while (root.pendingServiceEventsForTesting() > 0 &&
        MonoTime.currTime < drainDeadline)
        root.tickTree(0.02);
    assert(root.pendingServiceEventsForTesting() == 0,
        "deferred service events never drained");
    auto status = cast(Label) findById(root, "oc-status");
    assert(status !is null && status.text() == "Could not refresh models: budget 5",
        "deferred service events were lost or reordered");
    writeln("PASS foreground service pass yields at the budget and drains its deferred events");

    // A huge streamed tool body updates only the tail preview; the UI thread
    // must not split the whole body on every progress snapshot.
    root.newChatForTesting();
    root.pauseToolContinuationForTesting();
    root.addConversationForTesting(["user"], ["Stream a huge tool body"]);
    auto call = OpenCodeToolCall("huge-body", "write",
        `{"filePath":"big.txt","content":"x"}`);
    root.appendToolRequestBatchForTesting([call]);
    root.seedPendingToolBatchForTesting([call]);
    root.rebuildForTesting();
    pump();
    assert(root.liveToolRowForTesting(call.id) !is null,
        "live tool row was not built");
    enum linesCount = 1_500_000;
    auto builder = appender!string();
    builder.reserve(linesCount * 12);
    foreach (i; 0 .. linesCount)
    {
        builder.put("line ");
        builder.put(to!string(i));
        builder.put('\n');
    }
    const huge = builder.data;
    const started = MonoTime.currTime;
    root.injectToolOutputForTesting(call.id, huge);
    const elapsedUs = (MonoTime.currTime - started).total!"usecs";
    writeln("huge_detail_bytes=", huge.length, " apply_us=", elapsedUs);
    assert(elapsedUs < 100_000,
        "streamed tool body update stalled the UI thread: " ~
        to!string(elapsedUs) ~ " us");
    const visible = root.liveToolRowVisibleLinesForTesting()[0];
    assert(visible.length == 8,
        "output preview did not keep the newest eight lines: " ~
        to!string(visible.length));
    assert(visible[0] == "line " ~ to!string(linesCount - 8),
        "output preview did not start at the newest visible tail line");
    assert(visible[$ - 1] == "line " ~ to!string(linesCount - 1),
        "output preview did not end at the newest streamed line");
    writeln("PASS huge streamed tool body keeps a bounded tail preview on the UI thread");
    return 0;
}
