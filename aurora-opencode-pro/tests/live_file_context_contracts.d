module live_file_context_contracts;

import aurora;
import aurora.widgets.popup : currentTransientPopup;
import aurora.widgets.contextmenu : ContextMenu, dismissContextMenus;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core;
import auroraopencode.tools : executeTool, partialStringArg;
import auroraopencode.logging : setLogDirectory, flushLogs;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.conv : to;
import std.file : tempDir, getcwd, mkdirRecurse, write, exists, readText;
import std.json : JSONValue;
import std.path : buildPath, buildNormalizedPath;
import std.stdio : writeln;
import std.string : indexOf;

OpenCodeToolCall call(string id, string name, string args)
{
    OpenCodeToolCall result; result.id = id; result.name = name; result.arguments = args;
    return result;
}

int main()
{
    const state = buildPath(getcwd(), "live-file-state");
    const workspace = buildPath(tempDir(), "aurora-live-file-context-" ~ to!string(MonoTime.currTime.ticks));
    const existing = buildNormalizedPath(buildPath(workspace, "source", "message view.d"));
    const fresh = buildNormalizedPath(buildPath(workspace, "generated", "sub", "new file.d"));
    mkdirRecurse(buildPath(workspace, "source")); mkdirRecurse(state);
    write(existing, "original");
    setOpencodeStateDirectoryForTesting(state); setLogDirectory(buildPath(state, "logs"));
    scope (exit) flushLogs();
    bool complete;
    assert(partialStringArg(`{"filePath":"source/message`, "filePath", &complete) == "source/message" && !complete);
    assert(partialStringArg(`{"filePath":"source/message view.d","content":"still streaming`,
        "filePath", &complete) == "source/message view.d" && complete);
    assert(partialStringArg(`{"filePath":"a\\b\"c.d","content":"`, "filePath", &complete) == `a\b"c.d` && complete);
    assert(partialStringArg(`{"content":"embedded \"filePath\":\"wrong.d\"`, "filePath", &complete) == "" && !complete);
    assert(partialStringArg(`{"metadata":{"filePath":"wrong.d"},"filePath":"source/message view.d","content":"`,
        "filePath", &complete) == "source/message view.d" && complete);

    Settings settings; settings.workspace = workspace; settings.baseUrl = "http://127.0.0.1:9/v1";
    settings.quickTitle = false; saveSettings(settings);
    WindowOptions options; options.width = 1100; options.height = 760;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window); root.isolateClipboardForTesting(true); window.setRoot(root);
    scope (exit) root.shutdownClient();
    auto driver = new UiTestDriver(window);
    void pump() { window.onNativeTick(0.02); root.projectTranscriptForTesting(); assert(driver.paint()); }
    const ready = MonoTime.currTime + 8.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < ready) { pump(); Thread.sleep(5.msecs); }
    assert(!root.startupPendingForTesting()); root.pauseToolContinuationForTesting();
    void start() { root.newChatForTesting(); root.addConversationForTesting(["user", "assistant"], ["Write the file", ""]); }
    Widget show(OpenCodeToolCall value)
    {
        root.injectToolProgressForTesting([value]); root.expandToolGroupsForTesting(); pump();
        auto row = root.liveToolRowForTesting(value.id); assert(row !is null);
        return row;
    }
    void hover(Widget row)
    {
        driver.moveTo(Point(5, 5)); pump();
        driver.moveTo(row.localToGlobal(Point(30, 12))); root.tickTree(0.02); assert(driver.paint());
    }
    int contextPress;
    void openFolder(Widget row, string expected, string label = "Open folder")
    {
        // Invoking the captured action does not send the pointer press that a
        // real menu-item click would. Avoid synthesizing a right double-click
        // at the opener when immediately testing another item.
        const x = row.bounds().width - 40 + (++contextPress % 2) * 20;
        const point = row.localToGlobal(Point(x, 12));
        const hit = root.hitTest(point);
        root.captureExplorerRevealForTesting(); driver.click(point, MouseButton.right); assert(driver.paint());
        auto menu = cast(ContextMenu) currentTransientPopup(root);
        string[] labels;
        if (menu !is null) foreach (item; menu.items()) labels ~= to!string(item.label);
        assert(root.invokeOpenContextMenuItemForTesting(label), "The live row has no folder action: " ~ label ~
            " actual=" ~ to!string(labels) ~ " row=" ~ to!string(row.localToGlobal(Point(0, 0))) ~
            " hit=" ~ (hit is null ? "null" : hit.classinfo.name ~ ":" ~ hit.id()));
        assert(root.lastExplorerRevealPathForTesting() == expected,
            "Folder action targeted " ~ root.lastExplorerRevealPathForTesting() ~ " instead of " ~ expected);
        dismissContextMenus(root); pump();
    }

    start();
    auto pending = call("existing-write", "write", `{"filePath":"source/message view.d","content":"still streaming`);
    auto row = show(pending); hover(row);
    assert(root.isPathTooltipOpenForTesting());
    assert(root.pathTooltipTextForTesting().indexOf(existing) >= 0);
    assert(root.pathTooltipTextForTesting().indexOf("Existing file at start") >= 0);
    assert(root.liveToolRowTextsForTesting()[0].indexOf("Updating") >= 0);
    window.saveScreenshot(buildPath(state, "live-existing-file.ppm"));
    openFolder(row, existing); // The file is selected, rather than just opening its directory.
    root.rebuildForTesting(); root.expandToolGroupsForTesting(); pump();
    row = root.liveToolRowForTesting(pending.id); hover(row);
    assert(root.pathTooltipTextForTesting().indexOf(existing) >= 0, "Rebuild lost the live path: text=" ~
        root.pathTooltipTextForTesting() ~ " bounds=" ~ to!string(row.bounds()) ~ " origin=" ~
        to!string(row.localToGlobal(Point(0, 0))) ~ " labels=" ~ to!string(root.liveToolRowTextsForTesting()));
    driver.moveTo(Point(5, 5)); pump(); assert(!root.isPathTooltipOpenForTesting());
    writeln("PASS streamed writes expose their full path and existing-file status; real hover and right-click reveal select the exact file");

    start();
    auto creating = call("new-write", "write", `{"filePath":"generated/sub/new file.d","content":"still streaming`);
    row = show(creating); hover(row);
    assert(root.pathTooltipTextForTesting().indexOf(fresh) >= 0);
    assert(root.pathTooltipTextForTesting().indexOf("New file at start") >= 0);
    assert(root.liveToolRowTextsForTesting()[0].indexOf("Creating") >= 0);
    window.saveScreenshot(buildPath(state, "live-new-file.ppm"));
    assert(!exists(fresh)); openFolder(row, workspace); // Missing parent folders reveal the nearest existing ancestor.

    JSONValue args; args["filePath"] = "generated/sub/new file.d"; args["content"] = "created";
    auto written = executeTool(call("real-write", "write", args.toString()), workspace);
    assert(!written.failed && readText(fresh) == "created", written.output);
    creating.arguments = args.toString(); row = show(creating);
    assert(root.liveToolRowTextsForTesting()[0].indexOf("Creating") >= 0,
        "A repaint changed a new write into an update after the file appeared");
    openFolder(row, fresh); // Once it exists, the same live action now selects the new file.
    writeln("PASS new targets work before parent folders exist; the original operation stays Creating and later reveals the actual file");

    start(); row = show(call("second-write", "write", args.toString()));
    assert(root.liveToolRowTextsForTesting()[0].indexOf("Updating") >= 0, "A subsequent write reused stale new-file state");
    hover(row); assert(root.pathTooltipTextForTesting().indexOf("Existing file at start") >= 0);
    root.captureExplorerRevealForTesting(); driver.click(row.localToGlobal(Point(30, 12)), MouseButton.right); assert(driver.paint());
    assert(root.invokeOpenContextMenuItemForTesting("Copy absolute path")); dismissContextMenus(root); pump();

    start();
    root.injectToolResultForTesting("write", written.output, false, args.toString());
    root.expandToolGroupsForTesting(); pump();
    assert(root.toolResultHeaderTextsForTesting()[0].indexOf("Created") == 0);
    args["content"] = "updated";
    auto updated = executeTool(call("real-update", "write", args.toString()), workspace);
    assert(!updated.failed && readText(fresh) == "updated", updated.output);
    root.injectToolResultForTesting("write", updated.output, false, args.toString()); pump();
    assert(root.toolResultHeaderTextsForTesting()[1].indexOf("Updated") == 0);
    root.persistForTesting(); root.reloadSessionsForTesting(); root.expandToolGroupsForTesting(); pump();
    const headers = root.toolResultHeaderTextsForTesting();
    assert(headers.length == 2 && headers[0].indexOf("Created") == 0 && headers[1].indexOf("Updated") == 0);
    writeln("PASS actual write receipts distinguish Created from Updated and survive reload; later operations observe fresh file state");

    start(); row = show(call("incomplete-path", "write", `{"filePath":"generated/sub/unfinished`)); hover(row);
    assert(!root.isPathTooltipOpenForTesting(), "An incomplete path acquired a false filesystem target");
    row = show(call("editing", "edit", `{"filePath":"source/message view.d","oldString":"original","newString":"`));
    hover(row); assert(root.pathTooltipTextForTesting().indexOf(existing) >= 0); openFolder(row, existing);
    start();
    JSONValue patchArgs;
    patchArgs["patch"] = "*** Begin Patch\n*** Update File: source/message view.d\n@@\n-original\n+updated\n" ~
        "*** Update File: generated/sub/new file.d\n@@\n-updated\n+patched\n*** Add File: unfinished";
    const patchJson = patchArgs.toString();
    row = show(call("multiple-patch", "apply_patch", patchJson[0 .. $ - 2])); hover(row);
    assert(root.pathTooltipTextForTesting().indexOf(existing) >= 0 && root.pathTooltipTextForTesting().indexOf(fresh) >= 0);
    assert(root.pathTooltipTextForTesting().indexOf("unfinished") < 0, "An incomplete patch path became actionable");
    openFolder(row, existing, "Open folder · " ~ existing);
    row = root.liveToolRowForTesting("multiple-patch");
    openFolder(row, fresh, "Open folder · " ~ fresh);
    writeln("PASS partial multi-file patches reveal each exact target; embedded content and unfinished paths cannot impersonate arguments");
    writeln("PASS unfinished path strings stay unclaimed; edits expose the same exact-path actions; zero live provider requests");
    return 0;
}
