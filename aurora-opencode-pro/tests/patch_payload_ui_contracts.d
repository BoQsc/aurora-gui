module patch_payload_ui_contracts;

import aurora;
import aurora.widgets.contextmenu : dismissContextMenus;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core;
import auroraopencode.tools : executeTool, applyPatchText;
import auroraopencode.logging : setLogDirectory, flushLogs;
import core.thread : Thread;
import core.time : MonoTime, seconds, msecs;
import std.conv : to;
import std.file : tempDir, getcwd, mkdirRecurse, write, readText;
import std.json : JSONValue;
import std.path : buildPath, buildNormalizedPath;
import std.stdio : writeln;
import std.string : indexOf;

int main()
{
    const workspace = buildPath(tempDir(), "aurora-patch-payload-" ~ to!string(MonoTime.currTime.ticks));
    const artifacts = buildPath(getcwd(), "patch-payload-artifacts");
    mkdirRecurse(workspace); mkdirRecurse(artifacts);
    setOpencodeStateDirectoryForTesting(buildPath(workspace, "state"));
    setLogDirectory(buildPath(artifacts, "logs")); scope (exit) flushLogs();
    Settings settings; settings.workspace = workspace; settings.baseUrl = "http://127.0.0.1:9";
    settings.quickTitle = false; saveSettings(settings);
    WindowOptions options; options.width = 1200; options.height = 800;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window); root.isolateClipboardForTesting(true); window.setRoot(root);
    scope (exit) root.shutdownClient();
    auto driver = new UiTestDriver(window);
    void pump() { window.onNativeTick(0.02); root.projectTranscriptForTesting(); assert(driver.paint()); }
    const ready = MonoTime.currTime + 8.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < ready) { pump(); Thread.sleep(5.msecs); }
    assert(!root.startupPendingForTesting()); root.pauseToolContinuationForTesting();
    void hoverResult(string expected)
    {
        driver.moveTo(Point(5, 5)); pump();
        auto bubbles = root.toolBubblesForTesting(); assert(bubbles.length == 1);
        const header = bubbles[0].toolHeaderRect();
        driver.moveTo(bubbles[0].localToGlobal(Point(header.x + 20, header.y + 8))); pump();
        assert(root.pathTooltipTextForTesting().indexOf(expected) >= 0,
            "Patch tooltip lost its actual file: " ~ root.pathTooltipTextForTesting());
    }
    void revealResult(string expected)
    {
        root.captureExplorerRevealForTesting(); root.openToolBubbleContextMenuForTesting(0); assert(driver.paint());
        assert(root.invokeOpenContextMenuItemForTesting("Open folder"), "Patch result lost its file menu");
        assert(buildNormalizedPath(root.lastExplorerRevealPathForTesting()) == expected,
            "Patch folder action did not select its exact target");
        dismissContextMenus(root); pump();
    }

    string lastDiff, lastOutput, lastPath;
    foreach (field; ["patch", "input", "text"])
    {
        const relative = field ~ "/run_cli_control_test.py";
        const target = buildNormalizedPath(buildPath(workspace, relative));
        mkdirRecurse(buildPath(workspace, field));
        string oldText, newText, patch = "*** Begin Patch\n*** Update File: " ~ relative ~ "\n@@\n";
        foreach (i; 0 .. 9) { oldText ~= "old " ~ to!string(i) ~ "\n"; newText ~= "new " ~ to!string(i) ~ "\n"; }
        foreach (i; 0 .. 9) patch ~= "-old " ~ to!string(i) ~ "\n";
        foreach (i; 0 .. 9) patch ~= "+new " ~ to!string(i) ~ "\n";
        patch ~= "*** End Patch\n";
        write(target, oldText);
        JSONValue args; args[field] = patch;
        const arguments = args.toString();
        assert(applyPatchText(arguments) == patch);
        assert(applyPatchText(arguments[0 .. $ - 2]) == patch, "Streaming lost the accepted patch field");
        OpenCodeToolCall call; call.id = "native-" ~ field; call.name = "apply_patch"; call.arguments = arguments;
        const result = executeTool(call, workspace);
        assert(!result.failed && readText(target) == newText, result.output);
        assert(result.additions == 9 && result.deletions == 9, "Display repair changed native patch receipts");

        root.newChatForTesting(); root.addConversationForTesting(["user"], ["Patch the file"]);
        root.appendToolMessageForTesting("apply_patch", result.output, arguments,
            result.additions, result.deletions, result.diff, 787);
        root.expandToolGroupsForTesting(); pump();
        const headers = root.toolResultHeaderTextsForTesting();
        assert(headers.length == 1 && headers[0] == "Patch  run_cli_control_test.py", to!string(headers));
        hoverResult(target); revealResult(target);
        root.persistForTesting(); root.reloadSessionsForTesting(); root.expandToolGroupsForTesting(); pump();
        assert(root.toolResultHeaderTextsForTesting() == headers, "Reload lost the patch filename");
        hoverResult(target);
        if (field == "input") window.saveScreenshot(buildPath(artifacts, "input-patch-file.ppm"));

        root.newChatForTesting(); root.addConversationForTesting(["user", "assistant"], ["Patch the file", ""]);
        call.id = "stream-" ~ field; call.arguments = arguments[0 .. $ - 2];
        root.injectToolProgressForTesting([call]); root.expandToolGroupsForTesting(); pump();
        const labels = root.liveToolRowTextsForTesting();
        assert(labels.length == 1 && labels[0].indexOf("run_cli_control_test.py") >= 0,
            "Live patch hid the target for " ~ field ~ ": " ~ to!string(labels));
        auto live = root.liveToolRowForTesting(call.id); assert(live !is null);
        driver.moveTo(Point(5, 5)); pump();
        live = root.liveToolRowForTesting(call.id);
        driver.moveTo(live.localToGlobal(Point(20, 12))); pump();
        assert(root.pathTooltipTextForTesting().indexOf(target) >= 0, "Live patch lost its absolute path");
        lastDiff = result.diff; lastOutput = result.output; lastPath = target;
        writeln("PASS native ", field, " patch (+9 -9): filename, hover, file reveal, streaming and restored history");
    }

    root.newChatForTesting(); root.addConversationForTesting(["user"], ["Restore a patch result"]);
    root.appendToolMessageForTesting("apply_patch", lastOutput, "{}", 9, 9, lastDiff, 787);
    root.expandToolGroupsForTesting(); pump();
    assert(root.toolResultHeaderTextsForTesting()[0] == "Patch  run_cli_control_test.py");
    hoverResult(lastPath); revealResult(lastPath);
    root.newChatForTesting(); root.addConversationForTesting(["user"], ["Restore an older hunk"]);
    root.appendToolMessageForTesting("apply_patch", "Applied patch", "{}", 1, 1,
        "@@ -1 +1 @@\n-old\n+some_filename.py\n");
    root.expandToolGroupsForTesting(); pump();
    assert(root.toolResultHeaderTextsForTesting()[0] == "Patch", "A hunk invented a file identity");
    assert(applyPatchText(`{"metadata":{"input":"not a patch"},"text":"*** Begin Patch\n`) == "*** Begin Patch\n");
    writeln("PASS actual diff markers recover missing arguments; unidentified legacy hunks stay unidentified; zero live provider requests");
    return 0;
}
