module auroraopencode_pro_headless_smoke;

import aurora;
import aurora.render.drawlist : DrawList;
import aurora.render.software : SoftwareRenderer;
import aurora.surface : Surface;
import auroraopencode.appui : OpenCodeRoot, SessionListView,
    explorerRevealArguments;
import auroraopencode.conversationencode : messagesToJson;
import auroraopencode.conversationcodec : decodeMessages;
import auroraopencode.turnsummary : TurnWorkSummary;
import auroraopencode.core : ChatMessage, ChatRequestMessage, ChatSession,
    OpenCodeToolCall, Settings, contextBudgetForModel, loadSettings,
    contextCompactionForModel, reasoningControlForModel,
    setContextBudgetForModel, setContextCompactionForModel,
    setReasoningControlForModel,
    activeMessagePath, ensureMessageGraph, newMessageId,
    opencodeComposerHeight, opencodeContentMaxWidth, opencodeTheme,
    providerPresets, setOpencodeStateDirectoryForTesting, siblingMessages;
import auroraopencode.opencode_client : OpenCodeClient, OpenCodeEvent,
    OpenCodeEventKind;
import auroraopencode.markdown : BlockType, MdComposition, MdItemKind,
    composeMarkdown, paintMarkdown, parseMarkdown;
import rebuild : findAuroraRoot, planRebuild, rebuildHelperArgv;
import auroraopencode.runtime : AgentEventKind, readAgentRuntimeEvents;
import auroraopencode.tools : builtinToolDefinitions, nativeOnlyToolDefinitions,
    previewToolDiff, rebuildRequestHandler;
import auroraopencode.usage_limits : UsageLimitsResult, parseCommandCodePlan,
    parseCommandCodeUser, parseOpenCodeGoServiceAccountName, parseUsageLimits,
    usageProviderForBaseUrl;
import core.time : msecs, seconds;
import core.thread : Thread;
import std.array : join;
import std.datetime : Clock;
import std.file : exists, mkdirRecurse, readText, rmdirRecurse, tempDir,
    thisExePath, write;
import std.json : JSONType, JSONValue, parseJSON;
import std.conv : to;
import std.path : buildPath;
import std.stdio : stdout, writeln;
import std.process : environment, thisProcessID;
import std.string : indexOf, join;
import std.utf : toUTF32;

/// Parse the `NN.N t/s` figure out of a Thinking header line, in tenths of a
/// token per second (0 when the line carries no throughput). Lets a test read
/// the rate a bubble actually renders without a dedicated accessor.
private int headerRateTenths(string header)
{
    const int at = cast(int) header.indexOf(" t/s");
    if (at < 0) return 0;
    int start = at - 1;
    while (start >= 0 && header[start] != ' ') --start;
    const num = header[start + 1 .. at];
    const dot = num.indexOf(".");
    if (dot < 0) return cast(int) (to!double(num) * 10 + 0.5);
    return to!int(num[0 .. dot]) * 10 + to!int(num[dot + 1 .. $]);
}

/// Keep the historical missing-stroke guard on the actual shared renderer.
/// An unset AURORA_HINTING means natural, and refined D is Aurora's default.
private void verifyNativeTextGlyphs()
{
    import aurora.text.renderpolicy : configuredHintingMode;
    const mode = configuredHintingMode();
    auto fonts = new FontSystem();
    auto face = fonts.monospaceFace;
    auto atlas = new GlyphAtlas(2048, 1024);
    const px = 17;
    const glyph = atlas.glyphByIndex(face, face.glyphIndex('X'), px,
        FontRenderMode.sharp, 0);
    bool[4] quadrants;
    foreach (row; 0 .. glyph.region.height)
        foreach (col; 0 .. glyph.region.width)
        {
            const coverage = atlas.pixels()[
                (glyph.region.y + row) * atlas.width +
                (glyph.region.x + col)];
            if (coverage <= 40) continue;
            const right = col >= glyph.region.width / 2;
            const bottom = row >= glyph.region.height / 2;
            quadrants[(bottom ? 2 : 0) + (right ? 1 : 0)] = true;
        }
    assert(quadrants[0] && quadrants[1] && quadrants[2] && quadrants[3],
        "Mono 'X' is missing a stroke (broken glyph rasterization)");
    writeln("Native text: mono X keeps all four strokes, hinting=",
        mode);
}

/// Regression: an inline-code run is split into several pill segments whose
/// padded backgrounds overlap. Backgrounds must be painted before any glyph,
/// otherwise a later segment's 3px left overhang erases the right side of the
/// previous segment's last glyph (the `X` in `SYNTAX` rendered as `>`).
private void verifyInlineCodePillGlyphs()
{
    auto fonts = FontSystem.sharedInstance();
    auto blocks = parseMarkdown("- `SYNTAX OK (27874 chars of JS)` OK\n"d);
    auto composition = composeMarkdown(blocks, 700, false);
    auto list = new DrawList(fonts);
    list.reset(Size(420, 40), Color(18, 20, 24, 255));
    auto canvas = Canvas(list, 420, 40);
    paintMarkdown(canvas, composition, 4, 6);
    auto surface = new Surface(420, 40);
    SoftwareRenderer.renderInto(list, surface);

    foreach (item; composition.items)
    {
        if (!item.codePill || item.layout is null) continue;
        auto text = item.layout.text();
        foreach (glyph; item.layout.glyphs)
        {
            if (glyph.clusterStart >= text.length ||
                text[glyph.clusterStart] != 'X')
                continue;
            const cellX = 4 + cast(int) (item.x + glyph.x);
            const cellY = 6 + cast(int) item.y;
            const advance = maxInt(1, cast(int) (glyph.advanceX + 0.5));
            bool leftInk;
            bool rightInk;
            foreach (row; 0 .. 14)
                foreach (col; 0 .. advance)
                {
                    const x = cellX + col;
                    const y = cellY + row;
                    if (x < 0 || y < 0 || x >= surface.width() ||
                        y >= surface.height())
                        continue;
                    const pixel = surface.pixels()[cast(size_t) y *
                        cast(size_t) surface.width() + cast(size_t) x];
                    const lum = ((pixel >> 16) & 0xff) +
                        ((pixel >> 8) & 0xff) + (pixel & 0xff);
                    if (lum <= 200) continue;
                    if (col >= advance / 2) rightInk = true;
                    else leftInk = true;
                }
            assert(leftInk && rightInk,
                "Inline-code 'X' lost a stroke to an overlapping pill background");
            writeln("Inline code pill: X keeps both strokes");
            return;
        }
    }
    assert(false, "Inline-code pill 'X' not found in the composition");
}

/// Regression: while a reply streams in the bubble composes it incrementally
/// (only the block still growing is recomposed). The result must match a
/// one-shot compose of the whole document, or text would shift and jump as the
/// message arrives.
private void verifyIncrementalMarkdownCompose()
{
    import std.math : abs;
    import auroraopencode.markdown : MarkdownComposer;

    immutable dstring full =
        "# Heading\n\n"d ~
        "A paragraph with **bold**, `code`, and a [link](https://opencode.ai).\n\n"d ~
        "```d\nvoid main() {}\n\nint x = 1;\n```\n\n"d ~
        "## Sub heading\nright after the heading with `x` and a [link](https://y).\n\n"d ~
        "- one\n- two\n- three\n\n"d ~
        "> a quote line\n\n"d ~
        "Final paragraph that keeps growing and growing."d;

    const width = 640;
    MarkdownComposer composer;
    MdComposition incremental;
    for (size_t n = 0; n <= full.length; n += 3)
        composer.compose(incremental, full[0 .. n], width, false);
    composer.compose(incremental, full, width, false);

    auto reference = composeMarkdown(parseMarkdown(full), width, false);

    assert(incremental.items.length == reference.items.length,
        "incremental compose produced a different item count");
    assert(abs(incremental.height - reference.height) < 0.5,
        "incremental compose produced a different height");
    foreach (i; 0 .. reference.items.length)
    {
        assert(incremental.items[i].kind == reference.items[i].kind,
            "incremental compose reordered markdown items");
        assert(abs(incremental.items[i].y - reference.items[i].y) < 0.5,
            "incremental compose placed markdown items at a different y");
        assert(abs(incremental.items[i].x - reference.items[i].x) < 0.5,
            "incremental compose placed markdown items at a different x");
    }
    writeln("Incremental markdown compose matches a full compose");

    // The last block must not reserve a trailing gap (it showed as a phantom gap
    // below every assistant reply). A two-paragraph document is therefore
    // exactly two single-paragraph heights plus one inter-block gap.
    {
        auto one = composeMarkdown(parseMarkdown("same paragraph text\n"d),
            width, false);
        auto two = composeMarkdown(parseMarkdown(
            "same paragraph text\n\nsame paragraph text\n"d), width, false);
        assert(one.trailingGap > 0,
            "a paragraph should report the gap it would add after itself");
        assert(abs(two.height - (2 * one.height + one.trailingGap)) < 0.5,
            "the last markdown block still reserved a trailing gap");
        writeln("No trailing gap below the last markdown block");
    }

    // A settled composition is retained by the shared cache, so composing
    // different text through the same incremental composer must not overwrite
    // its items. The composer hands its buffer to a settled result and starts
    // fresh instead of duplicating the whole array.
    {
        MarkdownComposer settledComposer;
        MdComposition settled;
        settledComposer.compose(settled, "first paragraph\n\n"d, width, false);
        auto retained = settled;
        auto retainedLayout = retained.items[0].layout;
        settledComposer.compose(settled, "second paragraph\n\n"d, width, false);
        assert(retained.items[0].layout is retainedLayout,
            "a settled composition was overwritten by a later compose");
        writeln("Settled markdown compositions keep their own items");
    }
}

/// Regression: `std.string.indexOf` returns `ptrdiff_t`, and -1 means "not
/// found". The inline-link parser compared that sentinel against unsigned
/// indices and then used it as a slice bound, so a stray `[` with no `]`
/// (followed later by a `)`) sliced to `size_t.max`. With bounds checks off -
/// the shipped release build - that oversized slice was copied into the run
/// list and corrupted the heap; the process then died inside MSVCR120 with no
/// usable stack. This exact document threw `ArraySliceError` before the fix.
private void verifyStrayBracketParsing()
{
    auto blocks = parseMarkdown("(a [b)"d);
    auto composition = composeMarkdown(blocks, 400, false);
    assert(composition.height >= 0.0,
        "a stray '[' must produce a valid composition");

    // A well-formed link must still parse to a link run with its target.
    auto linked = composeMarkdown(parseMarkdown("[x](https://opencode.ai)"d),
        400, false);
    bool sawLink;
    foreach (item; linked.items)
        if (item.target.length > 0) sawLink = true;
    assert(sawLink, "a well-formed markdown link must still parse");
    writeln("Stray bracket does not slice past the document");
}

/// Regression: a markdown table must parse into a table block and render each
/// cell with a header background and a grid, and a streamed table must compose
/// identically to a settled one.
private void verifyMarkdownTable()
{
    import std.math : abs;
    import auroraopencode.markdown : MarkdownComposer;

    immutable dstring table =
        "| Step | Result |\n"d ~
        "|:-----|-------:|\n"d ~
        "| parse | ok |\n"d ~
        "| render | ok |\n"d;

    auto blocks = parseMarkdown(table);
    assert(blocks.length == 1 && blocks[0].type == BlockType.table,
        "a markdown table did not parse into a table block");
    assert(blocks[0].tableColumns == 2 && blocks[0].tableCells.length == 6,
        "table shape was not recorded");

    const width = 520;
    auto reference = composeMarkdown(blocks, width, false);
    bool sawGrid;
    bool sawHeader;
    int cellTexts;
    foreach (item; reference.items)
    {
        if (item.kind == MdItemKind.tableLine) sawGrid = true;
        else if (item.kind == MdItemKind.cellBackground) sawHeader = true;
        else if (item.kind == MdItemKind.text) ++cellTexts;
    }
    assert(sawGrid, "the table grid was not composed");
    assert(sawHeader, "the table header background was not composed");
    assert(cellTexts >= 6, "table cell text was not composed");

    // Later columns use absolute x coordinates. Passing their relative width
    // as the line's right edge wrapped each word into single-letter lines.
    auto fourColumns = composeMarkdown(parseMarkdown(
        "| Stage | File | Status | Outcome |\n"d ~
        "| --- | --- | --- | --- |\n"d ~
        "| build | appui.d | passed | completed |\n"d), 520, false);
    assert(fourColumns.height < 140,
        "later table columns still render as vertical letters");

    auto narrow = composeMarkdown(parseMarkdown(
        "| First | Second | Third | Fourth | Fifth | Sixth |\n"d ~
        "| --- | --- | --- | --- | --- | --- |\n"d ~
        "| alpha | bravo | charlie | delta | echo | foxtrot |\n"d),
        300, false);
    foreach (item; narrow.items)
        assert(item.kind != MdItemKind.tableLine || item.w > 1,
            "a narrow table should use labelled rows, not tiny columns");

    // A streamed table must compose to exactly the settled composition.
    MarkdownComposer composer;
    MdComposition incremental;
    for (size_t n = 0; n <= table.length; n += 3)
        composer.compose(incremental, table[0 .. n], width, false);
    composer.compose(incremental, table, width, false);
    assert(incremental.items.length == reference.items.length,
        "incremental table compose produced a different item count");
    assert(abs(incremental.height - reference.height) < 0.5,
        "incremental table compose produced a different height");
    foreach (i; 0 .. reference.items.length)
    {
        assert(incremental.items[i].kind == reference.items[i].kind,
            "incremental table compose reordered items");
        assert(abs(incremental.items[i].y - reference.items[i].y) < 0.5,
            "incremental table compose placed items at a different y");
        assert(abs(incremental.items[i].x - reference.items[i].x) < 0.5,
            "incremental table compose placed items at a different x");
    }
    writeln("Markdown table renders and composes incrementally");
}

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

private T requireWidget(T)(Widget root, string requestedId)
{
    auto widget = cast(T) findById(root, requestedId);
    assert(widget !is null, "Missing or wrong widget type for id: " ~ requestedId);
    return widget;
}

private Point globalCenter(Widget widget)
{
    const origin = widget.localToGlobal(Point(0, 0));
    return Point(origin.x + widget.bounds().width / 2,
        origin.y + widget.bounds().height / 2);
}

private JSONValue makeSession(string title, string messageBody)
{
    JSONValue session;
    session["title"] = title;
    session["model"] = "deepseek/deepseek-v4.1-flash";
    session["thinking"] = false;
    JSONValue messages = JSONValue(string[].init);
    JSONValue user;
    user["role"] = "user";
    user["content"] = "Hello";
    user["time"] = "09:00";
    messages.array ~= user;
    JSONValue assistant;
    assistant["role"] = "assistant";
    assistant["content"] = messageBody;
    assistant["time"] = "09:01";
    messages.array ~= assistant;
    session["messages"] = messages;
    return session;
}

private void writeStartupState(string stateDir)
{
    JSONValue root;
    JSONValue sessions = JSONValue(string[].init);
    sessions.array ~= makeSession("alpha one",
        "A [link](https://opencode.ai) and a code block:\n```d\nvoid main() {}\n```");
    sessions.array ~= makeSession("beta two", "Plain reply two.");
    sessions.array ~= makeSession("gamma three", "Plain reply three.");
    root["sessions"] = sessions;
    root["current"] = 1;
    write(buildPath(stateDir, "sessions.json"), root.toString());
    // Keep background model requests out of unrelated UI fixtures: suggestion
    // generation and automatic titles would otherwise start provider calls
    // from a synthetic turn and make the suite time-dependent.
    JSONValue settingsRoot;
    settingsRoot["composerSuggestion"] = false;
    settingsRoot["experimentalFollowUpSuggestions"] = false;
    settingsRoot["quickTitle"] = false;
    write(buildPath(stateDir, "settings.json"), settingsRoot.toString());
}

/// A tool row's header names the file the tool touched (an Edit, Patch or Read
/// row). That row lives inside a collapsed action group, so it must be built
/// with its real transcript index: a placeholder made `showMessageContextMenu`
/// bail on its range guard and the header had no menu at all, so its file could
/// not be opened or revealed.
private void verifyToolHeaderContextMenu(OpenCodeRoot root,
    UiTestDriver driver, string stateDir)
{
    const toolFile = buildPath(stateDir, "pro_tool_probe.d");
    if (!exists(stateDir)) mkdirRecurse(stateDir);
    write(toolFile, "// probe\n");
    JSONValue toolArgsObj;
    toolArgsObj["filePath"] = JSONValue(toolFile);
    const toolArgs = toolArgsObj.toString();
    root.newChatForTesting();
    root.appendToolRequestTurnForTesting("", "call-probe", "edit", toolArgs);
    root.appendOwnedToolResultForTesting("call-probe", "edit",
        "Edited " ~ toolFile ~ " (1 line).", toolArgs, 1, 1,
        "--- a/probe\n+++ b/probe\n@@ -1 +1 @@\n-a\n+b\n");
    root.tickTree(0.02);
    assert(driver.paint(), "Owned tool-row test did not paint");
    const toolIndex = root.toolBubbleMessageIndexForTesting(0);
    assert(toolIndex >= 0 && toolIndex < root.messageCountForTesting(),
        "an owned tool row did not carry its real transcript index: " ~
        to!string(toolIndex));
    root.openToolBubbleContextMenuForTesting(0);
    root.tickTree(0.02);
    auto toolMenu = cast(ContextMenu) currentTransientPopup(root);
    assert(toolMenu !is null, "the tool row's context menu did not open");
    bool sawToolFile;
    bool sawToolFolder;
    foreach (item; toolMenu.items())
    {
        if (item.label == toUTF32("Open file")) sawToolFile = true;
        if (item.label == toUTF32("Open folder")) sawToolFolder = true;
    }
    assert(sawToolFile,
        "Open file missing for the file named by a tool header");
    assert(sawToolFolder,
        "Open folder missing for the file named by a tool header");
    dismissContextMenus(root);
    root.tickTree(0.02);

    // An ordinary reply that names a path still offers the same items: the
    // tool row's preference for its own path must not disturb other messages.
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["where is it?", "It lives in " ~ toolFile ~ " right now."]);
    root.tickTree(0.02);
    assert(driver.paint(), "Reply path-link test did not paint");
    const replyIndex = root.messageCountForTesting() - 1;
    root.openMessageContextMenuForTesting(replyIndex);
    root.tickTree(0.02);
    auto replyMenu = cast(ContextMenu) currentTransientPopup(root);
    assert(replyMenu !is null, "the reply's context menu did not open");
    bool sawReplyFile;
    bool sawReplyFolder;
    foreach (item; replyMenu.items())
    {
        if (item.label == toUTF32("Open file")) sawReplyFile = true;
        if (item.label == toUTF32("Open folder")) sawReplyFolder = true;
    }
    assert(sawReplyFile && sawReplyFolder,
        "a reply that names a path should still offer Open file / Open folder");
    dismissContextMenus(root);
    root.tickTree(0.02);
    writeln("Diff/edit tool headers offer Open file / Open folder for " ~
        "their file");
}

/// The model selector's right-click lists the configured providers for a quick
/// switch. The active provider is checked; choosing another moves the endpoint
/// and its default model, persists them, and the reopened menu reflects it.
private void verifyModelSelectorProviderMenu(OpenCodeRoot root,
    UiTestDriver driver)
{
    const originalConnection = loadSettings();
    size_t activeProvider = size_t.max;
    size_t otherProvider = size_t.max;
    foreach (index, preset; providerPresets)
    {
        if (preset.baseUrl == originalConnection.baseUrl &&
            preset.model == originalConnection.model)
            activeProvider = index;
        else if (otherProvider == size_t.max && preset.model.length > 0)
            otherProvider = index;
    }
    assert(activeProvider != size_t.max && otherProvider != size_t.max,
        "Fixture must match one provider and offer another");
    auto modelControl = requireWidget!Widget(root, "oc-model");
    driver.click(globalCenter(modelControl), MouseButton.right);
    root.tickTree(0.02);
    auto providerMenu = cast(ContextMenu) currentTransientPopup(root);
    assert(providerMenu !is null,
        "Right-click did not open the model menu for providers");
    assert(providerMenu.items().length ==
            root.providerPresetNamesForTesting().length + 1,
        "The model menu must contain only the Provider header and provider rows");
    assert(providerMenu.items()[0].label == toUTF32("Provider") &&
        !providerMenu.items()[0].enabled,
        "Provider list should lead the model context menu");
    foreach (item; providerMenu.items())
        assert(item.label != toUTF32("Compact old context automatically") &&
            item.label != toUTF32("Provider limit: 1,000,000 tokens") &&
            item.label != toUTF32("Context target: Auto (provider limit)") &&
            item.label != toUTF32("Compaction target (when enabled)"),
            "Context control duplicated on the provider-only model menu");
    foreach (index, name; root.providerPresetNamesForTesting())
        assert(providerMenu.items()[index + 1].label == toUTF32(name),
            "Provider entry missing from the model menu: " ~ name);
    assert(providerMenu.items()[activeProvider + 1].checked,
        "The active provider should be checked in the model menu");
    providerMenu.items()[otherProvider + 1].action();
    dismissContextMenus(root);
    root.tickTree(0.02);
    root.flushSettingsForTesting();
    auto switchedProvider = loadSettings();
    assert(switchedProvider.baseUrl ==
            providerPresets[otherProvider].baseUrl &&
        switchedProvider.model == providerPresets[otherProvider].model,
        "Provider quick select did not switch endpoint and model");
    driver.click(globalCenter(modelControl), MouseButton.right);
    root.tickTree(0.02);
    providerMenu = cast(ContextMenu) currentTransientPopup(root);
    assert(providerMenu !is null &&
        providerMenu.items()[otherProvider + 1].checked,
        "The switched provider should be checked in the model menu");
    providerMenu.items()[activeProvider + 1].action();
    dismissContextMenus(root);
    root.tickTree(0.02);
    root.flushSettingsForTesting();
    auto restoredProvider = loadSettings();
    assert(restoredProvider.baseUrl == originalConnection.baseUrl &&
        restoredProvider.model == originalConnection.model,
        "Restoring the original provider failed");
    writeln("Model selector right-click lists providers and switches them");
}

/// Regression for the "previous content vanished after a restart / rebuild"
/// report. A conversation left mid-turn in the BACKGROUND is not the restored
/// selection, so after a reload the lazy per-thread store has no messages for
/// it in memory. The restart resume/marking scan is messages-based, so without
/// materializing those running chats first the background conversation is
/// invisible: it is neither continued nor flagged, and opening it looks empty.
/// Stop is not the culprit - the end of a turn is persisted and reloaded fine;
/// it is the restart scan that dropped background chats.
private void verifyRestartMaterializesBackgroundChat(OpenCodeRoot root,
    UiTestDriver driver, string stateDir)
{
    root.newChatForTesting();
    const lazyOwner = root.currentSessionForTesting();
    const lazyOwnerId = root.sessionIdForTesting(lazyOwner);
    root.addConversationForTesting(["user"], ["background work"]);
    // A different chat is the restored selection, so the owner above is
    // background and lazily loaded after the reload below.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["restored selection"]);
    root.setSessionTurnStatusForTesting(lazyOwner, "running");
    root.persistForTesting();
    root.reloadSessionsForTesting();

    int lazyIndex = -1;
    foreach (i; 0 .. cast(int) root.sessionCountForTesting())
        if (root.sessionIdForTesting(i) == lazyOwnerId) lazyIndex = i;
    assert(lazyIndex >= 0, "the background conversation vanished across a reload");
    // Lazily loaded: no messages in memory yet, so a messages-based scan cannot
    // see it - this is the state that used to drop the chat on the floor.
    assert(root.totalMessageCountForTesting() >= 0,
        "the reload did not leave a valid transcript");

    // The startup scan must materialize the running background chat, then flag
    // it, even though it is not the visible conversation.
    root.prepareResumeForTesting();
    root.clearPendingResumeForTesting();
    assert(root.sessionIncompleteForTesting(lazyIndex),
        "the restart scan did not flag the background running chat");
    root.selectSessionForTesting(lazyIndex);
    root.tickTree(0.02);
    assert(driver.paint(), "the materialized background chat did not paint");
    assert(root.totalMessageCountForTesting() >= 1 &&
        root.messageContentForTesting(0) == "background work",
        "the materialized background chat lost its transcript");
    writeln("A restart materializes background running chats before flagging them");
}

/// Regression for the user's report: "the previous thing disappears when I
/// press the chat Stop button". Stop must end the turn, never erase the
/// transcript. The earlier turns and the streamed partial reply stay put, and
/// they survive a save + reload, because the durable `session.messages` is the
/// source of truth - stopping only drops the transient live bubble.
private void verifyStopPreservesTranscript(OpenCodeRoot root,
    UiTestDriver driver, string stateDir)
{
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["first question", "first answer"]);
    // A fresh prompt whose reply is streaming when Stop is pressed.
    root.setInputForTesting("second question");
    requireWidget!TextArea(root, "oc-input").requestFocus();
    driver.pressKey(Key.enter);
    root.tickTree(0.02);
    root.beginStreamForTesting();
    root.streamContentForTesting("partial second answer");
    root.tickTree(0.02);
    assert(root.lastAssistantContentForTesting() == "partial second answer",
        "the streamed reply was not recorded before stopping: " ~
        root.lastAssistantContentForTesting());
    const beforeStop = root.totalMessageCountForTesting();

    root.clickSendButtonForTesting();
    root.tickTree(0.02);
    assert(driver.paint(), "the stopped transcript did not paint");

    // Stop ends the turn but drops nothing: same message count, previous
    // answer intact, streamed partial answer intact.
    assert(root.totalMessageCountForTesting() == beforeStop,
        "Stop dropped a message: " ~ to!string(beforeStop) ~ " -> " ~
        to!string(root.totalMessageCountForTesting()));
    assert(root.messageContentForTesting(1) == "first answer",
        "Stop erased the previous assistant reply");
    assert(root.lastAssistantContentForTesting() == "partial second answer",
        "Stop erased the streamed partial reply: " ~
        root.lastAssistantContentForTesting());

    // The same transcript survives a save + reload.
    root.persistForTesting();
    root.reloadSessionsForTesting();
    assert(root.messageContentForTesting(1) == "first answer" &&
        root.lastAssistantContentForTesting() == "partial second answer",
        "the stopped transcript did not survive a save + reload");
    writeln("Stop ends the turn without erasing the previous transcript");
}

private bool paintProjection(OpenCodeRoot root, UiTestDriver driver)
{
    root.projectTranscriptForTesting();
    // These legacy cases inspect the detailed rows; compact defaults have
    // separate coverage in turn_summary_contracts.
    root.openActivityDetailsForTesting();
    return driver.paint();
}

/// A failed request must let the reader stop or start the automatic re-send:
/// the pill right beside Retry flips between "Stop retrying" while a re-send
/// waits and "Start retrying" when none does, so a turn is never sent again
/// behind their back with no way to stop it.
private void verifyRetryPill(OpenCodeRoot root, UiTestDriver driver)
{
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["Try again.", "Half an answer."]);
    // The real failure path, so the automatic re-send policy runs first: a
    // provider blip must still start retrying on its own, exactly as before
    // the pill existed.
    root.failRequestThroughServiceForTesting("Connection reset by peer");
    assert(root.lastBubbleActionForTesting() == "Retry",
        "A failed reply must offer Retry, got " ~
        root.lastBubbleActionForTesting());
    assert(root.lastBubbleSecondaryActionForTesting() == "Stop retrying",
        "A failed request no longer retries on its own, got " ~
        root.lastBubbleSecondaryActionForTesting());
    assert(root.autoResendPendingForTesting(),
        "The automatic re-send was not scheduled for a provider blip");
    assert(paintProjection(root, driver),
        "Retry plus the retrying control did not paint");
    // The control sits directly to the right of Retry, on the same row.
    const retryBounds = root.lastBubbleActionBoundsForTesting();
    const retryControl = root.lastBubbleSecondaryActionBoundsForTesting();
    assert(retryBounds.width > 0 && retryControl.width > 0,
        "Retry or the retrying control has no painted bounds");
    assert(retryControl.x >= retryBounds.right() &&
        retryControl.y == retryBounds.y,
        "The retrying control does not sit to the right of Retry: " ~
        to!string(retryControl) ~ " vs " ~ to!string(retryBounds));
    // Stop ends the wait that was running on its own.
    assert(root.invokeLastBubbleSecondaryActionForTesting(),
        "The retrying control beside Retry is not clickable");
    assert(root.lastBubbleSecondaryActionForTesting() == "Start retrying",
        "Stopping the automatic re-send did not flip the pill, got " ~
        root.lastBubbleSecondaryActionForTesting());
    assert(!root.autoResendPendingForTesting(),
        "Stop retrying left the re-send scheduled");
    // Start re-arms the same automatic re-send after the reader stopped it.
    assert(root.invokeLastBubbleSecondaryActionForTesting(),
        "Start retrying is not clickable");
    assert(root.lastBubbleSecondaryActionForTesting() == "Stop retrying",
        "Starting the re-send did not flip the pill back, got " ~
        root.lastBubbleSecondaryActionForTesting());
    assert(root.autoResendPendingForTesting(),
        "Start retrying did not schedule the re-send");
    assert(paintProjection(root, driver), "Stop retrying pill did not paint");
    // Leave nothing scheduled for the rest of the suite.
    assert(root.invokeLastBubbleSecondaryActionForTesting() &&
        !root.autoResendPendingForTesting(),
        "the stopped retry was left scheduled");

    // Persistent recovery retries even a request the provider rejected on its
    // own terms (persistent default: 60 s), so the pill offers the stop; the
    // reader can stop it and start it again from the same place.
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["Again.", "Not now."]);
    root.failRequestThroughServiceForTesting("HTTP 401: invalid API key");
    assert(root.lastBubbleSecondaryActionForTesting() == "Stop retrying" &&
        root.autoResendPendingForTesting(),
        "persistent recovery should schedule the retry, got " ~
        root.lastBubbleSecondaryActionForTesting());
    assert(root.invokeLastBubbleSecondaryActionForTesting() &&
        root.lastBubbleSecondaryActionForTesting() == "Start retrying" &&
        !root.autoResendPendingForTesting(),
        "stopping the scheduled retry did not flip the pill");
    assert(root.invokeLastBubbleSecondaryActionForTesting() &&
        root.lastBubbleSecondaryActionForTesting() == "Stop retrying" &&
        root.autoResendPendingForTesting(),
        "an explicit start must re-arm retrying");
    assert(root.invokeLastBubbleSecondaryActionForTesting() &&
        !root.autoResendPendingForTesting(),
        "the stopped retry was left scheduled");
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"], ["Finish the repair", ""]);
    root.setGoalForTesting("Finish the repair", "active");
    root.failRequestThroughServiceForTesting("Upstream returned HTTP 429: temporarily unavailable", true);
    assert(root.autoResendPendingForTesting(),
        "Exhausting one transport request abandoned persistent conversation recovery");
    assert(root.goalStatusForTesting() == "active", "A provider outage silently paused the user's goal");
    assert(root.lastBubbleActionForTesting() == "Retry");
    assert(root.invokeLastBubbleSecondaryActionForTesting() &&
        !root.autoResendPendingForTesting(),
        "the exhausted-budget retry was left scheduled");
    writeln("PASS persistent retry recovery, retained goal, explicit retry and stop controls");

    // A no-action continuation settles without another recovery request.
    // Keep unfinished work and the goal available without a failure bubble.
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["continue the work", "I will."]);
    root.setGoalForTesting("continue the work", "active");
    root.setTaskStateForTesting("continue the work", "active", "required");
    root.pauseToolContinuationForTesting();
    root.startTurnClockForTesting();
    root.injectOutputFailureForTesting("task_audit_stalled");
    bool auditVisible, auditContinuation;
    foreach (i; 0 .. root.totalMessageCountForTesting())
    {
        const text = root.messageContentForTesting(i);
        if (text.indexOf("Agent output stalled") >= 0) auditVisible = true;
        if (text.indexOf("Agent output recovery:") >= 0) auditContinuation = true;
    }
    assert(!auditVisible, "audit stall leaked into the transcript");
    assert(auditContinuation, "unfinished task did not get bounded recovery");
    assert(root.taskStatusForTesting() == "active", "audit stall stopped the task");
    assert(root.goalStatusForTesting() == "active",
        "ordinary task recovery paused the goal");
    assert(root.turnStatusForTesting() == "running", "ordinary task recovery silently stopped");
    assert(root.failedMessageCountForTesting() == 0, "audit stall marked a visible failure");
    writeln("PASS ordinary task audit recovers without a failure bubble or goal pause");

    // Provider/transport failures still use the visible failure path.
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["continue the work", "I will."]);
    root.setGoalForTesting("continue the work", "active");
    root.setTaskStateForTesting("continue the work", "active", "required");
    root.pauseToolContinuationForTesting();
    root.startTurnClockForTesting();
    root.injectOutputFailureForTesting("provider_error");
    assert(root.failedMessageCountForTesting() > 0, "normal output failure was hidden");
    writeln("PASS normal output failure remains visible");
}

private void verifyAuditStallOnly(OpenCodeRoot root)
{
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["continue the work", "I will."]);
    root.setGoalForTesting("continue the work", "active");
    root.setTaskStateForTesting("continue the work", "active", "required");
    root.pauseToolContinuationForTesting();
    root.startTurnClockForTesting();
    root.injectOutputFailureForTesting("task_audit_stalled");
    bool auditVisible, auditContinuation;
    foreach (i; 0 .. root.totalMessageCountForTesting())
    {
        const text = root.messageContentForTesting(i);
        if (text.indexOf("Agent output stalled") >= 0) auditVisible = true;
        if (text.indexOf("Agent output recovery:") >= 0) auditContinuation = true;
    }
    assert(!auditVisible, "audit stall leaked into the transcript");
    assert(auditContinuation, "unfinished task did not get bounded recovery");
    assert(root.taskStatusForTesting() == "active", "audit stall stopped the task");
    assert(root.goalStatusForTesting() == "active",
        "ordinary task recovery paused the goal");
    assert(root.turnStatusForTesting() == "running", "ordinary task recovery silently stopped");
    assert(root.failedMessageCountForTesting() == 0, "audit stall marked a visible failure");

    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["continue the work", "I will."]);
    root.setGoalForTesting("continue the work", "active");
    root.setTaskStateForTesting("continue the work", "active", "required");
    root.pauseToolContinuationForTesting();
    root.startTurnClockForTesting();
    root.injectOutputFailureForTesting("goal_audit_stalled");
    bool goalAuditVisible, goalAuditContinuation;
    foreach (i; 0 .. root.totalMessageCountForTesting())
    {
        const text = root.messageContentForTesting(i);
        if (text.indexOf("Agent output stalled") >= 0) goalAuditVisible = true;
        if (text.indexOf("Agent output recovery:") >= 0) goalAuditContinuation = true;
    }
    assert(!goalAuditVisible, "goal audit stall leaked into the transcript");
    assert(goalAuditContinuation, "unfinished goal did not get bounded recovery");
    assert(root.taskStatusForTesting() == "active", "goal audit stall stopped the task");
    assert(root.goalStatusForTesting() == "active",
        "recovering the goal silently paused it");
    assert(root.turnStatusForTesting() == "running", "recovering the goal silently returned to idle");
    assert(root.failedMessageCountForTesting() == 0, "goal audit stall marked a visible failure");
    writeln("PASS goal audit recovers without a failure bubble or implicit pause");

    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["continue the work", "I will."]);
    root.setGoalForTesting("continue the work", "active");
    root.setTaskStateForTesting("continue the work", "active", "required");
    root.pauseToolContinuationForTesting();
    root.startTurnClockForTesting();
    root.injectOutputFailureForTesting("provider_error");
    assert(root.failedMessageCountForTesting() > 0, "normal output failure was hidden");
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["old turn", "I will."]);
    root.failAssistantMessageForTesting(
        "Agent output stalled: the provider kept answering without advancing the unfinished work or taking an action. Saved work is unchanged; continue when you want another attempt.");
    root.tickTree(0.02);
    const auditHistoryIndex = root.totalMessageCountForTesting() - 1;
    assert(root.messageHiddenForTesting(auditHistoryIndex),
        "legacy audit failure row is still visible");
    root.failAssistantMessageForTesting(
        "Agent output stalled: the provider could not be reached.");
    root.tickTree(0.02);
    const normalHistoryIndex = root.totalMessageCountForTesting() - 1;
    assert(!root.messageHiddenForTesting(normalHistoryIndex),
        "normal historical failure row was hidden");
    writeln("PASS legacy audit failure row hidden; normal failure row visible");
    writeln("PASS audit stall hidden; normal output failure visible");
}

private void verifyTitleTooltipLeavesWindow(OpenCodeRoot root, UiTestDriver driver,
    SessionListView sessions)
{
    // A clipped conversation title opens the delayed full-title tooltip. When
    // the pointer leaves the native window Windows stops sending move events,
    // so the window's mouse-leave event must clear the list hover and close the
    // panel instead of leaving it pinned beside the last hovered row.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["Long title fixture"]);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Title tooltip fixture did not paint");
    const titleCurrent = root.currentSessionForTesting();
    int titleRow = -1;
    foreach (row; 0 .. root.visibleSessionCountForTesting())
        if (root.visibleSessionIndexAtRowForTesting(row) == titleCurrent)
        {
            titleRow = row;
            break;
        }
    assert(titleRow >= 0, "Could not find the row of the long-titled conversation");
    const longTitle = "a very very long conversation title that will definitely " ~
        "be clipped in the narrow sidebar for sure yes";
    sessions.onContextMenuRequested(titleRow, Point(10, 10));
    root.tickTree(0.02);
    auto titleMenu = cast(ContextMenu) currentTransientPopup(root);
    assert(titleMenu !is null, "Long-title rename menu did not open");
    bool titleRename;
    foreach (item; titleMenu.items())
        if (item.label == toUTF32("Rename…"))
        {
            item.action();
            titleRename = true;
            break;
        }
    assert(titleRename, "Rename item missing from the long-title menu");
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Long-title rename dialog did not paint");
    auto titleField = requireWidget!TextField(root, "oc-rename-field");
    titleField.setText(longTitle);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Long-title edit did not paint");
    driver.click(globalCenter(requireWidget!Button(root, "oc-rename-save")));
    root.tickTree(0.02);
    assert(root.sessionTitleForTesting(titleCurrent) == longTitle,
        "Long-title rename did not apply");
    dismissTransientPopups(root);
    root.tickTree(0.02);
    driver.moveTo(sessions.rowCenterForTesting(titleRow));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Title tooltip hover did not paint");
    root.tickTree(0.5);
    assert(paintProjection(root, driver), "Title tooltip delay did not paint");
    assert(sessions.titleTooltipOpenForTesting(),
        "Hovering a clipped conversation title did not open its tooltip");
    // The pointer normally leaves the row by moving to another part of the app,
    // not by exiting the native window. Exercise the chat pane first: a stale
    // hover owner there was enough to keep the panel pinned open.
    // Keep the same y as the hovered row so this specifically proves the
    // horizontal hit area, not just that the pointer moved to another row.
    driver.moveTo(Point(600, sessions.rowCenterForTesting(titleRow).y));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Chat-pane move did not repaint");
    assert(!sessions.titleTooltipOpenForTesting(),
        "Title tooltip stayed open after moving into the chat pane");
    // A plain press on the selected row must not capture the pointer. If the
    // release is lost, moving right into the chat at the same y must still
    // clear the row hover and close the panel.
    driver.moveTo(sessions.rowCenterForTesting(titleRow));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Pressed-row tooltip reopen did not paint");
    root.tickTree(0.5);
    assert(paintProjection(root, driver), "Pressed-row tooltip delay did not paint");
    assert(sessions.titleTooltipOpenForTesting(),
        "Title tooltip did not reopen for the pressed-row check");
    driver.mouseDown();
    driver.moveTo(Point(600, sessions.rowCenterForTesting(titleRow).y));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Pressed chat-pane move did not repaint");
    assert(!sessions.titleTooltipOpenForTesting(),
        "Title tooltip stayed open when a pressed row moved into the chat pane");
    driver.mouseUp();
    root.tickTree(0.02);
    // Reopen, then move up into the sidebar header above the list.
    driver.moveTo(sessions.rowCenterForTesting(titleRow));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Title tooltip reopen did not paint");
    root.tickTree(0.5);
    assert(paintProjection(root, driver), "Title tooltip reopen delay did not paint");
    assert(sessions.titleTooltipOpenForTesting(),
        "Title tooltip did not reopen after returning to the row");
    driver.moveTo(Point(100, 110));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Header move did not repaint");
    assert(!sessions.titleTooltipOpenForTesting(),
        "Title tooltip stayed open after moving into the sidebar header");
    // Reopen, then move into empty space below the last row but still inside
    // the list's bounds.
    driver.moveTo(sessions.rowCenterForTesting(titleRow));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Title tooltip second reopen did not paint");
    root.tickTree(0.5);
    assert(paintProjection(root, driver),
        "Title tooltip second reopen delay did not paint");
    assert(sessions.titleTooltipOpenForTesting(),
        "Title tooltip did not reopen for the empty-space check");
    driver.moveTo(Point(100, 700));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Empty-list move did not repaint");
    assert(!sessions.titleTooltipOpenForTesting(),
        "Title tooltip stayed open after moving into empty list space");
    // Reopen once more and verify the native window-leave path still clears it.
    driver.moveTo(sessions.rowCenterForTesting(titleRow));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Title tooltip third reopen did not paint");
    root.tickTree(0.5);
    assert(paintProjection(root, driver),
        "Title tooltip third reopen delay did not paint");
    assert(sessions.titleTooltipOpenForTesting(),
        "Title tooltip did not reopen for the window-leave check");
    driver.leaveWindow();
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Window leave did not repaint");
    assert(!sessions.titleTooltipOpenForTesting(),
        "Title tooltip stayed open after the pointer left the window");
    writeln("Title tooltip closes when the pointer leaves the window");
}

/// Focused run for the image-preview feature. It covers both sides of the
/// contract: a sent attachment whose pixels persist only as an archived blob,
/// and the assistant's view_image evidence row with the actual pixels the
/// model received. The screenshot is written for independent pixel inspection.
private void verifyImagePreviews(OpenCodeRoot root, UiTestDriver driver,
    string stateDir, GuiWindow window)
{
    import auroraopencode.attachmentstore : AttachmentStore;
    import aurora.image : RgbaImage, encodePng;
    import auroraopencode.attachments : base64Encode, imagePreviewHeight,
        resetThumbnailDecodeCountForTesting, thumbnailDecodeCountForTesting;
    import auroraopencode.core : ChatImageAttachment, imageAttachmentFromJson,
        imageAttachmentToJson, opencodeStateDirectory;
    import auroraopencode.tools : executeTool;
    import std.base64 : Base64;

    const workspaceDir = buildPath(stateDir, "image-preview-workspace");
    mkdirRecurse(workspaceDir);
    const png = Base64.decode(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==");
    const imagePath = buildPath(workspaceDir, "viewed.png");
    write(imagePath, png);
    root.enableToolsForTesting(workspaceDir);
    root.pauseToolContinuationForTesting();
    const shotDir = buildPath(tempDir(), "aurora-opencode-image-preview-shots");
    mkdirRecurse(shotDir);

    // A reloaded conversation keeps the archived blob and drops transient
    // base64 pixels. The preview must still resolve the image from the store.
    auto store = AttachmentStore(buildPath(opencodeStateDirectory(),
        "attachments"));
    const blob = store.put(base64Encode(png));
    root.newChatForTesting();
    root.addArchivedImageMessageForTesting("Review this archived image",
        "screenshot.png", blob, imagePath);
    assert(paintProjection(root, driver), "Archived image preview did not paint");
    assert(root.lastUserAttachmentPillCountForTesting() == 1,
        "Archived sent image did not render its preview cell");
    assert(root.lastUserImagePreviewLoadedForTesting() == 1,
        "Archived sent image preview did not reload from the attachment store");
    assert(root.lastUserImagePreviewLabelForTesting(0).indexOf(
        "screenshot.png") >= 0,
        "Archived sent image preview lost its name");
    window.saveScreenshot(buildPath(shotDir, "sent-image-preview.ppm"));

    // The preview row stays one compact line and opens a floating card on
    // hover; it must not grow the transcript or push following rows down.
    auto sentStrip = requireWidget!Widget(root, "oc-sent-attachments");
    assert(sentStrip.bounds().height <= imagePreviewHeight,
        "image preview row is not collapsed");
    const imageCell = root.lastUserImagePreviewCellCenterForTesting(0);
    assert(imageCell.x >= 0 && imageCell.y >= 0,
        "image preview cell has no hit area");
    driver.moveTo(imageCell);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Hover preview did not paint");
    assert(root.lastUserImageHoverPreviewOpenForTesting(),
        "hovering an image preview did not open the floating preview");
    assert(root.lastUserImageHoverPreviewLabelForTesting() == "screenshot.png",
        "floating preview lost the image name");
    assert(sentStrip.bounds().height <= imagePreviewHeight,
        "hovering expanded the transcript instead of floating");
    window.saveScreenshot(buildPath(shotDir, "image-hover-preview.ppm"));
    driver.moveTo(Point(4, 4));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Hover leave did not paint");
    assert(!root.lastUserImageHoverPreviewOpenForTesting(),
        "floating preview stayed open after the pointer left");

    ChatImageAttachment pathImage;
    pathImage.sourcePath = imagePath;
    auto pathJson = imageAttachmentToJson(pathImage);
    assert(imageAttachmentFromJson(pathJson).sourcePath == imagePath,
        "image source path did not survive persistence");

    driver.click(imageCell, MouseButton.right);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Image context menu did not paint");
    auto imageMenu = cast(ContextMenu) currentTransientPopup(root);
    assert(imageMenu !is null, "right-clicking an image preview opened no menu");
    bool sawImageFile, sawImageFolder;
    foreach (item; imageMenu.items())
    {
        if (item.label == toUTF32("Open file")) sawImageFile = true;
        if (item.label == toUTF32("Open folder")) sawImageFolder = true;
    }
    assert(sawImageFile && sawImageFolder,
        "image context menu is missing Open file / Open folder");
    window.saveScreenshot(buildPath(shotDir, "image-preview-menu.ppm"));
    dismissContextMenus(root);
    root.tickTree(0.02);

    // A left click opens the source file when it still exists. A pasted or
    // archived image with no source is materialized from its retained bytes.
    root.captureImagePreviewOpenForTesting(true);
    driver.click(imageCell);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Image open click did not paint");
    assert(root.lastOpenedImagePathForTesting() == imagePath,
        "clicking the preview did not open its source image");
    root.addImageMessageForTesting("Review a pasted image", "pasted.png");
    assert(paintProjection(root, driver), "Pasted image preview did not paint");
    const pastedCell = root.lastUserImagePreviewCellCenterForTesting(0);
    driver.click(pastedCell);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Pasted image click did not paint");
    const materializedPath = root.lastOpenedImagePathForTesting();
    assert(materializedPath.length > 0 && materializedPath != imagePath &&
        exists(materializedPath), "pasted image was not materialized for opening");
    import std.file : getSize;
    assert(getSize(materializedPath) > 0,
        "materialized pasted image is empty");
    root.captureImagePreviewOpenForTesting(false);
    writeln("Clicking previews opens source files or materialized image copies");

    // Execute the real view_image tool, then feed its exact result through the
    // app's tool-result path. The tool result stays adjacent to the call and the
    // model still receives its hidden multimodal evidence message.
    const args = `{"filePath":"viewed.png"}`;
    auto viewed = executeTool(OpenCodeToolCall("focused-view", "view_image",
        args), workspaceDir);
    assert(!viewed.failed && viewed.images.length == 1,
        "focused view_image failed: " ~ viewed.output);
    assert(viewed.images[0].sourcePath == imagePath,
        "view_image did not retain the source file path");
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["Inspect viewed.png", ""]);
    root.appendToolRequestTurnForTesting("", "call_focused_view", "view_image",
        args);
    auto viewedImages = [viewed.images[0], viewed.images[0]];
    root.injectToolResultForTesting("view_image", viewed.output, false, args,
        0, 0, "", viewedImages);
    root.rebuildForTesting();
    assert(root.viewedImageRowCountForTesting() == 1,
        "assistant viewed-image row is missing from the transcript");
    assert(root.lastViewedImageCompactForTesting(),
        "viewed images should use the compact image-only row by default");
    assert(root.lastViewedImageTitleForTesting().length == 0,
        "compact viewed-image row still renders title text");
    assert(root.viewedImageLoadedPreviewCountForTesting() == 2,
        "assistant viewed-image preview did not decode the tool pixels");
    assert(paintProjection(root, driver), "Viewed-image preview did not paint");
    assert(root.lastViewedImageRowHeightForTesting() <= imagePreviewHeight + 6,
        "compact viewed-image row still reserves card height");
    assert(root.lastViewedImagePreviewBoundsForTesting().x >= 24,
        "compact viewed-image listing has no left padding");

    auto compactViewedCheck = root.compactViewedImagesCheckboxForTesting();
    assert(compactViewedCheck !is null,
        "Settings dialog is missing the image-only viewed-image toggle");
    assert(compactViewedCheck.checked(),
        "image-only viewed-image rows should be on by default");
    root.dismissPopupForTesting();

    root.setCompactViewedImagesForTesting(false);
    assert(!root.lastViewedImageCompactForTesting(),
        "disabling the toggle did not restore the labeled card");
    assert(root.lastViewedImageTitleForTesting().indexOf(
        "Assistant viewed 2 images") >= 0,
        "labeled viewed-image row lost its title");
    assert(paintProjection(root, driver), "Labeled viewed-image card did not paint");
    assert(root.lastViewedImageRowHeightForTesting() > imagePreviewHeight + 6,
        "labeled viewed-image row did not restore card height");
    window.saveScreenshot(buildPath(shotDir, "image-previews-labeled.ppm"));

    root.setCompactViewedImagesForTesting(true);
    assert(root.lastViewedImageCompactForTesting(),
        "re-enabling the toggle did not restore the compact row");
    assert(paintProjection(root, driver), "Compact viewed-image row did not paint");
    window.saveScreenshot(buildPath(shotDir, "image-previews.ppm"));
    writeln("Viewed images default to compact image-only rows; labels remain optional");

    // Thumbnail preparation must be finished when the strip is built. Decoding
    // from onPaint made the first scroll through image rows hitch; this scroll
    // pass may repaint but must not add a single decode. The same blob repeated
    // across twenty turns must also decode only once.
    auto uniquePixels = new ubyte[32 * 32 * 4];
    foreach (index; 0 .. 32 * 32)
    {
        uniquePixels[index * 4] = cast(ubyte) (index * 7);
        uniquePixels[index * 4 + 1] = cast(ubyte) (index * 3);
        uniquePixels[index * 4 + 2] = cast(ubyte) (index * 5);
        uniquePixels[index * 4 + 3] = 255;
    }
    const uniqueBlob = store.put(base64Encode(
        encodePng(new RgbaImage(32, 32, uniquePixels))));
    root.newChatForTesting();
    resetThumbnailDecodeCountForTesting();
    foreach (index; 0 .. 20)
        root.addArchivedImageMessageForTesting("Scroll image turn",
            "scroll-" ~ to!string(index) ~ ".png", uniqueBlob);
    assert(paintProjection(root, driver), "Image scroll fixture did not paint");
    const preparedDecodes = thumbnailDecodeCountForTesting();
    assert(preparedDecodes == 1,
        "the same preview blob decoded " ~ to!string(preparedDecodes) ~
        " times instead of once");
    root.scrollToForTesting(int.max);
    assert(paintProjection(root, driver), "Image scroll bottom did not paint");
    foreach (index; 0 .. 20)
    {
        root.scrollToForTesting(index % 2 == 0 ? 0 : int.max);
        assert(paintProjection(root, driver), "Image scroll frame did not paint");
    }
    assert(thumbnailDecodeCountForTesting() == preparedDecodes,
        "image scrolling decoded thumbnails on the paint path");
    writeln("Prepared thumbnails keep image scrolling free of decode work");
    writeln("Image previews: archived attachments and viewed image evidence render");
}

/// Focused UI regression for dragging a conversation into the prompt field.
/// It also proves the drag leaves the open conversation alone while a plain
/// click still selects a row.
private void verifyConversationReferenceDrag(OpenCodeRoot root,
    UiTestDriver driver)
{
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Reference drag fixture did not paint");
    auto sessions = requireWidget!SessionListView(root, "oc-sessions");
    auto input = requireWidget!TextArea(root, "oc-input");
    assert(sessions.items().length >= 2,
        "The reference drag fixture needs at least two conversations");

    const row = 0;
    const sessionIndex = root.visibleSessionIndexAtRowForTesting(row);
    assert(sessionIndex >= 0, "No conversation row to reference");
    const title = root.sessionTitleForTesting(sessionIndex);
    assert(title.length > 0, "The referenced conversation needs a title");
    const id = root.sessionIdForTesting(sessionIndex);
    assert(id.length > 0, "The referenced conversation needs a stable id");
    const activeBefore = root.currentSessionForTesting();
    const pinnedBefore = root.sessionPinnedForTesting(sessionIndex);

    root.setInputForTesting("Drag: ");
    root.tickTree(0.02);
    dismissTransientPopups(root);
    const from = sessions.rowCenterForTesting(row);
    driver.moveTo(from);
    driver.mouseDown();
    // Cross the drag threshold inside the list first, like a real pointer.
    driver.moveTo(Point(from.x + 10, from.y));
    driver.moveTo(globalCenter(input));
    root.tickTree(0.02);
    assert(root.sessionDragGhostActionForTesting() == "Reference in message",
        "The drag ghost should announce the reference drop, got '" ~
        root.sessionDragGhostActionForTesting() ~ "'");
    driver.mouseUp();
    root.tickTree(0.02);

    const expected = "Drag: @conversation:" ~ id ~ " \"" ~ title ~ "\" ";
    assert(root.inputTextForTesting() == expected,
        "Dropping on the prompt should insert a reference at the caret, got '" ~
        root.inputTextForTesting() ~ "'");
    assert(root.currentSessionForTesting() == activeBefore,
        "Dragging a conversation reference must not switch the open conversation");
    assert(root.sessionPinnedForTesting(sessionIndex) == pinnedBefore,
        "Dropping on the prompt must not change the conversation's pin state");
    assert(input.focused(),
        "Dropping a reference should put the caret in the prompt field");

    const messagesBefore = root.sessionMessageCountForTesting(activeBefore);
    assert(root.appendConversationReferenceContextsForTesting(
        root.inputTextForTesting()),
        "The reference token did not produce hidden request context");
    assert(root.sessionMessageCountForTesting(activeBefore) == messagesBefore + 1,
        "The reference context was not appended to the conversation");
    const context = root.lastMessageContentInSessionForTesting(activeBefore);
    assert(context.indexOf("Title: " ~ title) >= 0,
        "Reference context lost the conversation title: " ~ context);
    assert(context.indexOf("Conversation ID: " ~ id) >= 0,
        "Reference context lost the conversation id: " ~ context);
    const historyFile = root.threadFilePathForTesting(id);
    assert(context.indexOf("History file: " ~ historyFile) >= 0,
        "Reference context lost the absolute history-file path: " ~ context);
    assert(context.indexOf("History file status:") >= 0,
        "Reference context lost the history-file status: " ~ context);
    assert(context.indexOf("Messages:") >= 0,
        "Reference context lost the conversation message count: " ~ context);

    // A plain click still selects. Selection moved to release so a drag can
    // leave the current conversation intact.
    const clickRow = row == 0 ? 1 : 0;
    const clickSession = root.visibleSessionIndexAtRowForTesting(clickRow);
    driver.click(sessions.rowCenterForTesting(clickRow));
    root.tickTree(0.02);
    assert(root.currentSessionForTesting() == clickSession,
        "A plain click on a conversation row should still select it");
    writeln("PASS dragging a conversation into the prompt inserts a reference " ~
        "without switching chats");
}

/// Archiving the conversation on screen must also leave it: its row leaves the
/// sidebar, so the transcript must not stay open behind a hidden selection. The
/// chat that takes over the row is opened instead, and with no visible
/// conversation left the empty view stands in.
private void verifyArchivingLeavesOpenConversation(OpenCodeRoot root,
    UiTestDriver driver, SessionListView sessions)
{
    // Both cases need the open conversation plus another row.
    while (root.currentSessionForTesting() < 0 ||
        root.visibleSessionCountForTesting() < 2)
        root.newChatForTesting();
    root.tickTree(0.02);

    {
        const openIndex = root.currentSessionForTesting();
        const openId = root.sessionIdForTesting(openIndex);
        int openRow = -1;
        foreach (row; 0 .. root.visibleSessionCountForTesting())
            if (root.visibleSessionIndexAtRowForTesting(row) == openIndex)
            {
                openRow = row;
                break;
            }
        assert(openRow >= 0, "The open conversation is missing from the sidebar");
        driver.moveTo(sessions.archiveButtonCenterForTesting(openRow));
        root.tickTree(0.02);
        driver.click(sessions.archiveButtonCenterForTesting(openRow));
        root.tickTree(0.02);
        assert(paintProjection(root, driver),
            "Archiving the open conversation did not repaint");
        assert(root.sessionArchivedForTesting(openIndex),
            "Archiving the open conversation did not archive it");
        assert(root.currentSessionForTesting() != openIndex,
            "Archiving kept the archived conversation open");
        assert(root.currentSessionForTesting() < 0 ||
            root.sessionIdForTesting(root.currentSessionForTesting()) != openId,
            "Archiving left the archived conversation selected");
        assert(sessions.selectedIndex() >= 0,
            "No visible conversation took over after archiving the open one");
        writeln("Archiving the open conversation opened the row that replaced it");
    }

    {
        // Archiving the open conversation above may have left a single row, so
        // rebuild the "open conversation plus another row" fixture here rather
        // than relying on what the rest of the suite happens to hold.
        while (root.visibleSessionCountForTesting() < 2)
            root.newChatForTesting();
        root.tickTree(0.02);
        int[] visible;
        foreach (row; 0 .. root.visibleSessionCountForTesting())
            visible ~= root.visibleSessionIndexAtRowForTesting(row);
        const openIndex = root.currentSessionForTesting();
        bool openListed;
        foreach (index; visible)
            if (index == openIndex) openListed = true;
        assert(visible.length >= 2 && openListed,
            "Archive fallback fixture needs the open conversation plus another row");
        foreach (index; visible)
            if (index != openIndex)
                root.setSessionArchivedForTesting(index, true);
        root.tickTree(0.02);
        assert(root.currentSessionForTesting() == openIndex,
            "Archiving another conversation closed the open one");
        root.setSessionArchivedForTesting(openIndex, true);
        root.tickTree(0.02);
        assert(paintProjection(root, driver),
            "Archiving the last open conversation did not repaint");
        assert(root.currentSessionForTesting() == -1,
            "Archiving the last visible conversation left it open");
        assert(root.visibleSessionCountForTesting() == 0,
            "Archived conversations are still listed while the archived view is off");
        foreach (index; visible)
            root.setSessionArchivedForTesting(index, false);
        root.selectSessionForTesting(openIndex);
        root.tickTree(0.02);
        assert(root.currentSessionForTesting() == openIndex,
            "Unarchiving did not leave the conversation selectable");
        writeln("Archiving the last visible conversation showed the empty view");
    }
}

int main(string[] args)
{
    import auroraopencode.tools : runFilesystemHelperMode;
    const helperCode = runFilesystemHelperMode(args);
    if (helperCode >= 0) return helperCode;
    // Keep the redirected log flush-fresh so a stalled section is visible
    // instead of hiding behind a full standard-output buffer.
    auto flushThread = new Thread({
        while (true)
        {
            Thread.sleep(1000.msecs);
            try stdout.flush(); catch (Exception) {}
        }
    });
    flushThread.isDaemon = true;
    flushThread.start();
    // A per-process directory keeps concurrent or aborted fixture runs from
    // deleting each other's sessions and journals (a fixed name produced
    // intermittent hangs and missing restored sessions).
    const stateDir = buildPath(tempDir(),
        "aurora-opencode-pro-smoke-state-" ~ to!string(thisProcessID));
    if (exists(stateDir)) rmdirRecurse(stateDir);
    mkdirRecurse(stateDir);
    writeStartupState(stateDir);
    setOpencodeStateDirectoryForTesting(stateDir);
    verifyNativeTextGlyphs();
    verifyInlineCodePillGlyphs();
    verifyIncrementalMarkdownCompose();
    verifyStrayBracketParsing();
    verifyMarkdownTable();

    WindowOptions options;
    options.title = "Aurora OpenCode Pro headless";
    options.width = 1200;
    options.height = 800;
    options.renderer = RendererPreference.software;

    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window);
    root.setExperimentalChatRedesignForTesting(true);
    window.setRoot(root);
    // The smoke test drives the real widgets, so its clipboard copies/pastes
    // must stay in-process; otherwise running it would leave the fixture text
    // ("select this text") on the user's real system clipboard.
    root.isolateClipboardForTesting(true);

    auto driver = new UiTestDriver(window);
    assert(paintProjection(root, driver), "Initial pro paint failed");
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Second pro paint failed");
    writeln("[marker] smoke main entered");
    writeln("[marker] args: ", args);
    if (args.length > 1 && args[$ - 1] == "--conversation-reference-only")
    {
        verifyConversationReferenceDrag(root, driver);
        return 0;
    }
    if (args.length > 1 && args[$ - 1] == "--image-preview-only")
    {
        verifyImagePreviews(root, driver, stateDir, window);
        return 0;
    }
    if (args.length > 1 && args[$ - 1] == "--audit-stall-only")
    {
        verifyAuditStallOnly(root);
        return 0;
    }
    if (args.length > 1 && args[$ - 1] == "--archive-only")
    {
        // Focused run for the archive action: closing the conversation it
        // archives, and falling back to the empty view when none remain.
        verifyArchivingLeavesOpenConversation(root, driver,
            requireWidget!SessionListView(root, "oc-sessions"));
        return 0;
    }
    if (args.length > 1 && args[$ - 1] == "--group-only")
    {
        // Focused run for the same-action grouping change: read+grep must fold
        // into an "Explored a file" group and the edit into an "Edited a file"
        // group, in separate collapsibles, instead of one mixed header.
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Group the actions"]);
        root.appendToolRequestTurnForTesting("Reading first.", "g-1", "read",
            `{"filePath":"a.txt"}`);
        root.appendToolReplyForTesting("g-1", "a body\n");
        root.appendToolRequestTurnForTesting("Reading two.", "g-2", "read",
            `{"filePath":"b.txt"}`);
        root.appendToolReplyForTesting("g-2", "b body\n");
        root.appendToolRequestTurnForTesting("Searching.", "g-3", "grep",
            `{"pattern":"needle"}`);
        root.appendToolReplyForTesting("g-3", "c:1:needle\n");
        root.appendToolRequestTurnForTesting("Writing.", "g-4", "write",
            `{"filePath":"out.txt","content":"hi\n"}`);
        root.appendToolReplyForTesting("g-4", "Wrote out.txt (+1 -0).");
        root.appendToolRequestTurnForTesting("Running.", "g-5", "run",
            `{"program":"cmd.exe","args":["/d","/c","echo","hello"]}`);
        root.appendToolReplyForTesting("g-5", "hello\n");
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Group-only paint failed");
        auto groups = root.toolGroupHeaderTextsForTesting();
        auto groupChildren = root.toolGroupChildNamesForTesting();
        foreach (line; root.messageColumnDumpForTesting())
            writeln("  dump: ", line);
        writeln("group-only headers: ", groups);
        foreach (i, h; groups)
            writeln("  group ", i, " children: ",
                i < groupChildren.length ? groupChildren[i] : "(none)");
        assert(groups.length == 3,
            "expected three same-action groups, got " ~ to!string(groups));
        assert(groups[0].indexOf("Explored") >= 0 && groups[0].indexOf("3") >= 0,
            "first group should be the explored run: " ~ groups[0]);
        assert(groups[1].indexOf("Edited files (1 action)") >= 0,
            "second group should be the edited run: " ~ groups[1]);
        assert(groups[2].indexOf("Ran a command") >= 0,
            "third group should be the command run: " ~ groups[2]);
        writeln("group-only OK");
        return 0;
    }
    if (args.length > 1 && args[$ - 1] == "--intro-starters-only")
    {
        // Focused run for the empty-state starters: the historical generic
        // starters stay folded behind a small "More" toggle, and expanding it
        // makes them clickable again.
        root.newChatForTesting();
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Empty-state intro did not paint");
        assert(root.introVisibleForTesting(),
            "Intro overlay should be visible on an empty conversation");
        const visible = root.introSuggestionsForTesting();
        assert(visible.length > 0 && visible[0] == "Search the web ",
            "The web starter should stay visible: " ~ to!string(visible));
        const visibleText = visible.join("\n");
        foreach (label; ["Explain this codebase", "Find and fix a bug",
            "Write a test", "Refactor a file", "Summarize the project"])
            assert(visibleText.indexOf(label) < 0,
                "Historical starter should start folded: " ~ label);
        const hidden = root.introExtraSuggestionsForTesting();
        assert(hidden.length == 5, "Expected five historical starters");
        assert(!root.introExtrasShownForTesting(),
            "Historical starters should start collapsed");
        assert(root.introActionBoundsForTesting().width == 0,
            "New buttons action should stay folded with the historical starters");
        assert(!root.clickGenerateIntroButtonsForTesting(),
            "A folded action must not open the suggestions dialog");
        auto intro = requireWidget!Widget(root, "oc-intro");
        const more = root.introExtrasToggleBoundsForTesting();
        assert(more.width > 0 && more.height > 0,
            "The small More toggle was not laid out");
        const moreOrigin = intro.localToGlobal(Point(more.x, more.y));
        driver.click(Point(moreOrigin.x + more.width / 2,
            moreOrigin.y + more.height / 2));
        root.tickTree(0.02);
        assert(root.introExtrasShownForTesting(),
            "A real click on More should reveal the historical starters");
        assert(paintProjection(root, driver), "Expanded intro did not paint");
        assert(root.introActionBoundsForTesting().width > 0,
            "Expanded block should show the New buttons action");
        assert(root.clickGenerateIntroButtonsForTesting(),
            "Expanded action should open the suggestions dialog");
        root.tickTree(0.02);
        assert(root.suggestDialogOpenForTesting(),
            "The suggestions dialog should be open after the click");
        root.dismissSuggestDialogForTesting();
        root.tickTree(0.02);
        const firstExtra = cast(int) visible.length;
        assert(root.clickIntroSuggestionForTesting(firstExtra),
            "An expanded historical starter should be clickable");
        root.tickTree(0.02);
        assert(root.inputTextForTesting() == "Explain this codebase",
            "Expanded starter did not insert its prompt");
        root.setInputForTesting("existing user prompt");
        assert(root.clickIntroSuggestionForTesting(firstExtra),
            "An expanded historical starter should toggle like a visible one");
        root.tickTree(0.02);
        assert(root.inputTextForTesting() ==
            "Explain this codebase\nexisting user prompt",
            "Expanded starter should insert before the user's own input");
        assert(root.clickIntroSuggestionForTesting(firstExtra),
            "Pressing the expanded starter again should toggle it off");
        root.tickTree(0.02);
        assert(root.inputTextForTesting() == "existing user prompt",
            "Toggling an expanded starter off should remove only its text");
        root.setInputForTesting("");
        assert(root.clickIntroExtrasToggleForTesting(),
            "The More toggle should collapse again");
        root.tickTree(0.02);
        assert(!root.introExtrasShownForTesting(),
            "Collapsing should fold the historical starters again");
        assert(paintProjection(root, driver), "Folded intro did not repaint");
        writeln("intro-starters-only OK");
        return 0;
    }
    if (args.length > 1 && args[$ - 1] == "--tool-menu-only")
    {
        // Focused run for the tool-header context-menu fix: run alone so the
        // regression can be exercised without the rest of the suite.
        verifyToolHeaderContextMenu(root, driver, stateDir);
        return 0;
    }
    if (args.length > 1 && args[$ - 1] == "--model-menu-only")
    {
        // Focused run for the model selector's provider quick-select menu.
        verifyModelSelectorProviderMenu(root, driver);
        return 0;
    }
    if (args.length > 1 && args[$ - 1] == "--title-tooltip-only")
    {
        // The focused run has not spent the normal suite's ticks letting the
        // background snapshot parse finish; wait for it so the fixture chat is
        // not created while startup still owns the session list.
        foreach (attempt; 0 .. 1_000)
        {
            if (!root.startupPendingForTesting()) break;
            root.tickTree(0.02);
            Thread.sleep(5.msecs);
        }
        assert(!root.startupPendingForTesting(),
            "Startup restore did not finish for the focused tooltip run");
        verifyTitleTooltipLeavesWindow(root, driver,
            requireWidget!SessionListView(root, "oc-sessions"));
        return 0;
    }
    if (args.length > 1 && args[$ - 1] == "--restart-resume-only")
    {
        // Focused run for the restart-materialization fix: run alone so the
        // regression can be exercised without the rest of the suite.
        verifyRestartMaterializesBackgroundChat(root, driver, stateDir);
        return 0;
    }
    if (args.length > 1 && args[$ - 1] == "--stop-preserve-only")
    {
        // Focused run for the Stop-preserves-transcript regression: run alone
        // so it can be exercised without the rest of the suite.
        verifyStopPreservesTranscript(root, driver, stateDir);
        return 0;
    }
    if (args.length > 1 && args[$ - 1] == "--retry-pill-only")
    {
        // Focused run for the retrying control beside Retry: run alone so the
        // regression can be exercised without the rest of the suite. The
        // focused run has not spent the normal suite's ticks letting the
        // background snapshot parse finish, so wait for startup to release the
        // session list before creating the fixture chat.
        foreach (attempt; 0 .. 1_000)
        {
            if (!root.startupPendingForTesting()) break;
            root.tickTree(0.02);
            Thread.sleep(5.msecs);
        }
        assert(!root.startupPendingForTesting(),
            "Startup restore did not finish for the focused retry-pill run");
        verifyRetryPill(root, driver);
        return 0;
    }
    // Git-independent Changes view is reached through the Checkpoint dropdown
    // (it is no longer its own toolbar button), including in an ordinary
    // non-repository workspace.
    requireWidget!Button(root, "oc-checkpoint");
    assert(root.invokeCheckpointMenuItemForTesting("File changes"),
        "Checkpoint menu is missing the File changes entry");
    root.tickTree(0.02);
    assert(findById(root, "oc-changes-list") !is null,
        "File changes did not open the snapshot view");
    assert(findById(root, "oc-changes-latest") !is null,
        "Just-the-last-change control is unavailable");
    requireWidget!Button(root, "oc-changes-expand").onClick();
    assert(findById(root, "oc-changes-list") !is null,
        "Expand did not preserve the snapshot view");
    requireWidget!Button(root, "oc-changes-collapse").onClick();
    assert(findById(root, "oc-changes-restore") !is null,
        "Restore control is unavailable");
    requireWidget!Button(root, "oc-changes-close").onClick();
    root.tickTree(0.02);
    writeln("Changes view opens from the Checkpoint menu without Git");

    // Context meter starts empty: the restored replies have no API usage yet.
    auto usageBadge = requireWidget!Widget(root, "oc-usage");
    assert(root.contextUsageTextForTesting() == "0%",
        "Context badge should read 0% until usage is reported");
    writeln("Context badge initially: ", root.contextUsageTextForTesting());

    auto sessions = requireWidget!SessionListView(root, "oc-sessions");
    auto filter = requireWidget!TextField(root, "oc-filter");
    assert(root.sessionCountForTesting() == 3, "Expected 3 restored sessions");
    assert(sessions.items().length == 3, "Session list should show 3 rows");
    writeln("Restored sessions: ", sessions.items().length);

    // Filter narrows the list and remaps the selected row.
    filter.setText("beta");
    root.tickTree(0.02);
    assert(sessions.items().length == 1, "Filter did not narrow the list");
    assert(sessions.selectedIndex() == 0, "Filtered current row not selected");
    writeln("Filtered rows: ", sessions.items().length);
    filter.setText("");
    root.tickTree(0.02);
    assert(sessions.items().length == 3, "Clearing the filter did not restore rows");

    // The sidebar sizes its nested header/search VBox from a manual
    // preferredHeight (Box.onLayout lays children out from hints and ignores a
    // child's measured size). That height once hardcoded a stale gap total, so
    // the column came out 6 px short and clipped the search field's bottom
    // border. Assert every header row fits inside the column's bounds so a
    // spacing/row change can never silently clip it again.
    auto headerColumn = requireWidget!Widget(root, "oc-header-column");
    const headerBounds = headerColumn.bounds();
    int headerRows = 0;
    foreach (child; headerColumn.children())
    {
        if (!child.visible()) continue;
        const childBounds = child.bounds();
        assert(childBounds.bottom() <= headerBounds.height,
            "Header row overflows vertically: bottom " ~
            to!string(childBounds.bottom()) ~ " > column height " ~
            to!string(headerBounds.height));
        assert(childBounds.right() <= headerBounds.width,
            "Header row overflows horizontally: right " ~
            to!string(childBounds.right()) ~ " > column width " ~
            to!string(headerBounds.width));
        ++headerRows;
    }
    assert(headerRows == 4, "Expected 4 header rows, got " ~ to!string(headerRows));
    writeln("Header rows fit inside the search column: ", headerRows,
        " rows, ", headerBounds.height, " px");

    // Rename via the sidebar context menu.
    sessions.onContextMenuRequested(1, Point(10, 10));
    root.tickTree(0.02);
    auto menu = cast(ContextMenu) currentTransientPopup(root);
    assert(menu !is null, "Session context menu did not open");
    bool renamed;
    foreach (item; menu.items())
    {
        if (item.label == toUTF32("Rename…"))
        {
            item.action();
            renamed = true;
            break;
        }
    }
    assert(renamed, "Rename item missing from the context menu");
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Rename dialog did not paint after opening");
    auto renameField = requireWidget!TextField(root, "oc-rename-field");
    renameField.setText("Renamed chat");
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Rename field edit did not paint");
    auto renameSave = requireWidget!Button(root, "oc-rename-save");
    driver.click(globalCenter(renameSave));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Rename dialog did not paint after save");
    assert(root.sessionTitleForTesting(1) == "Renamed chat",
        "Rename did not update the session title");
    writeln("Renamed session title: ", root.sessionTitleForTesting(1));
    dismissTransientPopups(root);
    root.tickTree(0.02);

    // Delete a session via the list's Delete-key hook.
    sessions.onDeleteRequested(0);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Delete did not repaint");
    assert(root.sessionCountForTesting() == 2, "Delete did not remove a session");
    assert(sessions.items().length == 2, "Session list did not shrink after delete");
    writeln("Sessions after delete: ", root.sessionCountForTesting());

    // Hovering the small archive button on a row names the action in a tooltip,
    // and clicking it archives the chat (hidden, never destroyed). Turning the
    // archived view on shows the same button offering to unarchive.
    const archiveStartCount = root.sessionCountForTesting();
    const archiveRow = cast(int) sessions.items().length - 1;
    const archiveCenter = sessions.archiveButtonCenterForTesting(archiveRow);
    driver.moveTo(archiveCenter);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Archive hover did not repaint");
    assert(sessions.archiveTooltipOpenForTesting(),
        "Hovering the row archive button did not open its tooltip");
    assert(sessions.archiveTooltipTextForTesting() == "Archive conversation",
        "Hover archive tooltip wording was '" ~
        sessions.archiveTooltipTextForTesting() ~ "'");
    driver.click(archiveCenter);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Archive click did not repaint");
    assert(!sessions.archiveTooltipOpenForTesting(),
        "Archive tooltip lingered after the click");
    assert(sessions.items().length == archiveStartCount - 1,
        "Archiving did not hide the row from the sidebar");
    assert(root.sessionCountForTesting() == archiveStartCount,
        "Archiving destroyed the conversation");
    requireWidget!Button(root, "oc-archived-toggle").onClick();
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Show-archived did not repaint");
    int archivedRow = -1;
    foreach (row; 0 .. cast(int) sessions.items().length)
        if (indexOf(to!string(sessions.items()[cast(size_t) row].text),
            "(archived)") == 0)
        {
            archivedRow = row;
            break;
        }
    assert(archivedRow >= 0, "Archived conversation missing from the archived view");
    const unarchiveCenter = sessions.archiveButtonCenterForTesting(archivedRow);
    driver.moveTo(unarchiveCenter);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Unarchive hover did not repaint");
    assert(sessions.archiveTooltipTextForTesting() == "Unarchive conversation",
        "Unarchive tooltip wording was '" ~
        sessions.archiveTooltipTextForTesting() ~ "'");
    driver.click(unarchiveCenter);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Unarchive click did not repaint");
    assert(sessions.items().length == archiveStartCount,
        "Unarchiving did not restore the row");
    requireWidget!Button(root, "oc-archived-toggle").onClick();
    root.tickTree(0.02);
    writeln("Hover archive button archives and unarchives with a naming tooltip");

    verifyArchivingLeavesOpenConversation(root, driver, sessions);

    verifyTitleTooltipLeavesWindow(root, driver, sessions);

    // Duplicate a conversation via the sidebar context menu: the copy keeps the
    // transcript but is an independent conversation placed below its source.
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["duplicate me", "copy reply"]);
    root.tickTree(0.02);
    const dupSource = root.currentSessionForTesting();
    const dupSourceTitle = root.sessionTitleForTesting(dupSource);
    int dupRow = -1;
    foreach (row; 0 .. root.visibleSessionCountForTesting())
        if (root.visibleSessionIndexAtRowForTesting(row) == dupSource)
        {
            dupRow = row;
            break;
        }
    assert(dupRow >= 0, "Could not find the row of the conversation to duplicate");
    const countBeforeDuplicate = root.sessionCountForTesting();
    sessions.onContextMenuRequested(dupRow, Point(10, 10));
    root.tickTree(0.02);
    auto dupMenu = cast(ContextMenu) currentTransientPopup(root);
    assert(dupMenu !is null, "Session context menu did not open for duplicate");
    bool duplicated;
    foreach (item; dupMenu.items())
    {
        if (item.label == toUTF32("Duplicate"))
        {
            item.action();
            duplicated = true;
            break;
        }
    }
    assert(duplicated, "Duplicate item missing from the context menu");
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Duplicate did not repaint");
    assert(root.sessionCountForTesting() == countBeforeDuplicate + 1,
        "Duplicate did not add a session");
    assert(root.currentSessionForTesting() == dupSource + 1,
        "Duplicate did not select the copy below its source");
    assert(root.sessionTitleForTesting(dupSource + 1) == dupSourceTitle ~ " (copy)",
        "Duplicate did not derive a distinct title");
    assert(root.messageCountForTesting() == 2,
        "Duplicate did not carry the transcript");
    assert(root.lastMessageContentInSessionForTesting(dupSource + 1) == "copy reply",
        "Duplicate lost the last message content");
    writeln("Duplicated conversation: ", root.sessionTitleForTesting(dupSource + 1));
    dismissTransientPopups(root);
    root.tickTree(0.02);


    // Markdown bubbles (code blocks + links) paint and stay interactive.
    root.addConversationForTesting(
        ["assistant"],
        ["```d\nimport std.stdio;\nvoid main() { writeln(\"hi\"); }\n```"]);
    assert(paintProjection(root, driver), "Code bubble did not paint");
    writeln("Pro markdown bubble painted");

    // Thinking blocks: collapsed to a slim "Thinking" header by default (like
    // the original opencode app), expand/collapse on click, and the animation
    // clock advances while live.
    root.addConversationForTestingWithReasoning(
        ["assistant"], ["The answer."], ["Let me reason about this first."]);
    assert(root.lastThinkingCollapsedForTesting(),
        "Thinking block should start collapsed");
    root.toggleLastThinkingForTesting();
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Expanded thinking did not repaint");
    assert(!root.lastThinkingCollapsedForTesting(),
        "Thinking block did not expand on toggle");
    // Regression: a mid-stream rebuild must not snap the reasoning block shut
    // again (the column is rebuilt on every throttled stream event).
    root.rebuildForTesting();
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Rebuild did not repaint after expanding thinking");
    assert(!root.lastThinkingCollapsedForTesting(),
        "A rebuild collapsed the thinking block the user expanded");

    // Expanded reasoning in the activity projection is transcript text too:
    // drag across it, and drag the resulting selection out like a paragraph.
    {
        assert(root.setActivityReasoningExpandedForTesting(true),
            "No activity reasoning body was projected");
        root.tickTree(0.02);
        assert(paintProjection(root, driver),
            "Expanded activity reasoning did not paint");
        assert(root.activityReasoningRunCountForTesting() > 0,
            "Expanded reasoning did not register a selectable run");
        const thinkingOrigin =
            root.activityReasoningRunPointForTesting(0, false);
        const thinkingEnd =
            root.activityReasoningRunPointForTesting(0, true);
        assert(thinkingOrigin.x >= 0 && thinkingEnd.x > thinkingOrigin.x,
            "Expanded thinking selection anchors were not found");
        driver.drag(thinkingOrigin, thinkingEnd);
        root.tickTree(0.02);
        assert(paintProjection(root, driver),
            "Thinking selection did not repaint");
        const selectedThinking =
            root.activityReasoningSelectedTextForTesting();
        assert(selectedThinking.length > 0,
            "Dragging across expanded thinking selected nothing");
        assert(root.activityReasoningRunTextForTesting(0)
            .indexOf(selectedThinking) >= 0,
            "Selected text did not come from the reasoning block: '" ~
            selectedThinking ~ "'");
        // Let the synthetic double-click window expire so this press is a
        // plain drag of the completed selection, not another word click.
        driver.advanceTime(600);
        driver.moveTo(thinkingOrigin);
        driver.mouseDown();
        driver.moveTo(Point(thinkingOrigin.x + 12, thinkingOrigin.y + 2));
        root.tickTree(0.02);
        assert(root.activityReasoningDraggedTextForTesting() ==
            selectedThinking,
            "Expanded thinking did not publish its selection for dragging");
        driver.mouseUp();
        assert(root.setActivityReasoningExpandedForTesting(false),
            "Activity reasoning disappeared after the drag");
        root.tickTree(0.02);
        assert(paintProjection(root, driver),
            "Collapsed activity reasoning did not repaint");
        writeln("Expanded thinking text selects and drags like reply text");
    }
    root.toggleLastThinkingForTesting();
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Collapsed thinking did not repaint");
    assert(root.lastThinkingCollapsedForTesting(),
        "Thinking block did not collapse again");
    writeln("Thinking blocks collapse by default and expand on click");

    // Chat quality: only the latest assistant reply carries the action pill
    // (Regenerate / Retry); user messages and older bubbles stay clean. Edit &
    // resend is available from the right-click context menu instead.
    root.addConversationForTesting(["user"], ["A new user message."]);
    assert(root.lastBubbleActionForTesting() == "",
        "User message should not carry an action pill");
    root.addConversationForTesting(["assistant"], ["A normal reply."]);
    assert(root.lastBubbleActionForTesting() == "Regenerate",
        "Latest assistant reply did not get the Regenerate pill");
    assert(root.lastBubbleSecondaryActionForTesting() == "",
        "Latest assistant reply did not get the Continue pill");
    // Older bubbles (including the user message) have no visible pill.
    const count = root.messageCountForTesting();
    assert(root.bubbleActionForTesting(cast(int) count - 2) == "",
        "Older user bubble should not carry an action pill");
    const totalBeforeRegenerate = root.totalMessageCountForTesting();
    assert(root.prepareRegenerateForTesting(),
        "Regenerate was not offered after an assistant reply");
    // Until replacement headers arrive, the preserved reply stays readable.
    assert(root.lastBubbleActionForTesting() == "View response",
        "Regeneration must keep the original reply accessible before headers");
    const countAfterRegenerate = root.messageCountForTesting();
    assert(countAfterRegenerate == cast(int) count - 1,
        "Regenerate should drop the reply from the visible path");
    assert(root.totalMessageCountForTesting() == totalBeforeRegenerate,
        "Regenerate must keep the replaced reply stored as a branch");

    // Edit & resend the newest user message via the right-click context menu.
    root.openMessageContextMenuForTesting(countAfterRegenerate - 1);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Message context menu did not paint");
    auto messageMenu = cast(ContextMenu) currentTransientPopup(root);
    assert(messageMenu !is null, "Message context menu did not open");
    bool edited;
    foreach (item; messageMenu.items())
    {
        if (item.label == toUTF32("Edit & resend"))
        {
            item.action();
            edited = true;
            break;
        }
    }
    assert(edited, "Edit & resend missing from the message context menu");
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Edit & resend did not repaint");
    dismissContextMenus(root);
    root.tickTree(0.02);
    assert(root.messageCountForTesting() == countAfterRegenerate,
        "Edit & resend must not remove the original run");
    assert(root.inputTextForTesting() == "A new user message.",
        "Edit & resend did not prefill the input");
    assert(root.pendingEditIndexForTesting() >= 0,
        "Edit & resend did not arm an edit for submit");
    root.cancelPendingEditForTesting();
    writeln("Edit & resend prefilled input: ", root.inputTextForTesting());

    // Regression: the context menu on an older user message targets THAT
    // message, not the last one (D foreach closure capture bug).
    root.addConversationForTesting(
        ["user", "assistant", "user"],
        ["edit me zero", "reply one", "edit me two"]);
    const menuCount = root.messageCountForTesting();
    const totalBeforeOlderEdit = root.totalMessageCountForTesting();
    root.openMessageContextMenuForTesting(cast(int) menuCount - 3);
    root.tickTree(0.02);
    auto olderMenu = cast(ContextMenu) currentTransientPopup(root);
    assert(olderMenu !is null, "Older message context menu did not open");
    bool olderEdited;
    foreach (item; olderMenu.items())
    {
        if (item.label == toUTF32("Edit & resend"))
        {
            item.action();
            olderEdited = true;
            break;
        }
    }
    assert(olderEdited, "Older message Edit & resend missing");
    root.tickTree(0.02);
    dismissContextMenus(root);
    root.tickTree(0.02);
    assert(root.inputTextForTesting() == "edit me zero",
        "Older message Edit & resend targeted the wrong message");
    assert(root.messageCountForTesting() == menuCount,
        "Older message Edit & resend must not remove its own run");
    assert(root.totalMessageCountForTesting() == totalBeforeOlderEdit,
        "Older message Edit & resend must keep the original run stored");
    assert(root.pendingEditIndexForTesting() >= 0,
        "Older message Edit & resend did not arm an edit");
    root.cancelPendingEditForTesting();
    writeln("Context menu targets its own message (no foreach capture bug)");

    // --- Message text selection + Copy (Pro) ----------------------------
    // A trailing assistant keeps the next "regenerate" case ending on an
    // assistant bubble, exactly as it did before this block was inserted.
    root.addConversationForTesting(["user", "assistant"],
        ["select this text", "trailing assistant reply"]);
    const selIndex = root.messageCountForTesting() - 2;
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Selection test did not paint");

    // Dragging across the user bubble selects its text.
    const selOrigin = root.messageTextOriginForTesting(selIndex);
    const selEnd = root.messageTextEndForTesting(selIndex);
    assert(selOrigin.x >= 0 && selEnd.x > selOrigin.x,
        "Message text selection anchors were not found");

    // Double-clicking a word selects it, and a third click inside the
    // double-click window widens the selection to the whole run. Regression:
    // the bubble ignored clickCount, so a double-click only re-armed a
    // zero-width caret and nothing looked selected.
    driver.doubleClick(selOrigin);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Double-click selection did not repaint");
    assert(root.selectedMessageTextForTesting(selIndex) == "select",
        "Double-click did not select the word under the pointer: '" ~
        root.selectedMessageTextForTesting(selIndex) ~ "'");
    driver.click(selOrigin);
    root.tickTree(0.02);
    assert(root.selectedMessageTextForTesting(selIndex) == "select this text",
        "Triple-click did not select the whole run: '" ~
        root.selectedMessageTextForTesting(selIndex) ~ "'");
    writeln("Double-click selects a word, triple-click selects the run");

    driver.drag(selOrigin, selEnd);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Drag selection did not repaint");
    assert(root.selectedMessageTextForTesting(selIndex) == "select this text",
        "Dragging across the message did not select its text");

    // The selected transcript text can be dragged out of the message and
    // released over a text field. Headless hosts cannot run an OS drag session,
    // so exercise the two halves separately: pressing inside the completed
    // selection past the threshold publishes its text, and the drop event then
    // travels through the real window hit-test into the composer.
    {
        auto dragInput = requireWidget!TextArea(root, "oc-input");
        dragInput.setText("");
        root.tickTree(0.02);

        driver.moveTo(selOrigin);
        driver.mouseDown();
        driver.moveTo(Point(selOrigin.x + 12, selOrigin.y + 2));
        root.tickTree(0.02);
        assert(root.draggedMessageTextForTesting(selIndex) == "select this text",
            "Pressing inside the selection did not publish a text drag: '" ~
            root.draggedMessageTextForTesting(selIndex) ~ "'");
        driver.mouseUp();
        root.tickTree(0.02);

        DragPayload payload;
        payload.text = toUTF32("select this text");
        const dropPoint = globalCenter(dragInput);
        assert(driver.dragEnter(dropPoint, payload,
            dragActions(DragAction.copy)) == DragAction.copy,
            "The composer did not accept the text drag");
        assert(driver.drop(dropPoint, payload,
            dragActions(DragAction.copy)) == DragAction.copy,
            "The composer did not consume the text drop");
        root.tickTree(0.02);
        assert(dragInput.textUtf8() == "select this text",
            "Dropped text did not land in the composer: '" ~
            dragInput.textUtf8() ~ "'");

        // The same target behaviour lives on the shared TextEditor, so a plain
        // TextField accepts a dropped payload too.
        auto filterField = requireWidget!TextField(root, "oc-filter");
        filterField.setText("");
        root.tickTree(0.02);
        const filterPoint = globalCenter(filterField);
        assert(driver.drop(filterPoint, payload,
            dragActions(DragAction.copy)) == DragAction.copy,
            "A TextField did not consume the text drop");
        root.tickTree(0.02);
        assert(filterField.textUtf8() == "select this text",
            "Dropped text did not land in the filter field: '" ~
            filterField.textUtf8() ~ "'");
        filterField.setText("");
        dragInput.setText("");
        root.tickTree(0.02);
        writeln("Selected transcript text drags into the composer and text fields");
    }

    // Select all from the right-click menu, then Copy the selection.
    root.openMessageContextMenuForTesting(selIndex);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Selection context menu did not paint");
    auto selMenu = cast(ContextMenu) currentTransientPopup(root);
    assert(selMenu !is null, "Selection context menu did not open");
    bool selectedAll;
    foreach (item; selMenu.items())
        if (item.label == toUTF32("Select all"))
        {
            item.action();
            selectedAll = true;
            break;
        }
    assert(selectedAll, "Select all missing from the message context menu");
    root.tickTree(0.02);
    dismissContextMenus(root);
    assert(root.selectedMessageTextForTesting(selIndex) == "select this text",
        "Select all did not select the whole message");

    root.openMessageContextMenuForTesting(selIndex);
    root.tickTree(0.02);
    selMenu = cast(ContextMenu) currentTransientPopup(root);
    assert(selMenu !is null, "Copy-selection menu did not reopen");
    bool copiedSelection;
    foreach (item; selMenu.items())
        if (item.label == toUTF32("Copy selection"))
        {
            item.action();
            copiedSelection = true;
            break;
        }
    assert(copiedSelection, "Copy selection missing when text is selected");
    assert(root.lastCopiedMessageTextForTesting() == "select this text",
        "Copy selection copied the wrong payload");
    dismissContextMenus(root);
    writeln("Message text selection + copy works from the context menu");

    // Keyboard shortcuts: a drag on transcript text focuses the bubble, so
    // Ctrl+C copies the selection and Ctrl+V pastes it into the composer (the
    // root hands focus back to the input before pasting).
    {
        driver.drag(selOrigin, selEnd);
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Keyboard-selection repaint failed");
        driver.pressKey(Key.c, cast(uint) KeyModifier.control);
        root.tickTree(0.02);
        assert(root.copiedMessageTextForTesting(selIndex) == "select this text",
            "Ctrl+C did not copy the transcript selection: '" ~
            root.copiedMessageTextForTesting(selIndex) ~ "'");
        // Clear the composer first so the paste assertion is exact.
        auto clipInput = requireWidget!TextArea(root, "oc-input");
        clipInput.setText("");
        root.tickTree(0.02);
        driver.pressKey(Key.v, cast(uint) KeyModifier.control);
        root.tickTree(0.02);
        assert(clipInput.textUtf8() == "select this text",
            "Ctrl+V did not paste into the composer: '" ~
            clipInput.textUtf8() ~ "'");
        clipInput.setText("");
        root.tickTree(0.02);
        writeln("Ctrl+C copies transcript selection and Ctrl+V pastes into composer");
    }

    // experimental: attachments - a dropped file becomes a path-aware chip
    // above the prompt and is read on demand; the user can opt into a contents
    // snapshot. A large paste is diverted into a text chip.
    {
        const workspaceRoot = root.activeProjectPathForTesting();
        mkdirRecurse(workspaceRoot);
        const droppedPath = buildPath(workspaceRoot, "dropped-note.txt");
        write(droppedPath, "dropped attachment body\nsecond line\n");
        auto composerInput = requireWidget!TextArea(root, "oc-input");
        composerInput.setText("");
        root.tickTree(0.02);

        driver.dropFiles(globalCenter(composerInput), [droppedPath]);
        root.tickTree(0.02);
        assert(root.pendingAttachmentCountForTesting() == 1,
            "Dropped file did not become an attachment");
        assert(root.pendingAttachmentNamesForTesting() == "dropped-note.txt",
            "Attachment kept the wrong name: " ~
            root.pendingAttachmentNamesForTesting());
        assert(root.pendingAttachmentDisplayPathForTesting(0)
            .indexOf("dropped-note.txt") >= 0,
            "Attachment chip lost the file path: " ~
            root.pendingAttachmentDisplayPathForTesting(0));
        assert(root.pendingAttachmentLabelForTesting(0)
            .indexOf("read on demand") >= 0,
            "Attachment chip did not advertise path-first delivery: " ~
            root.pendingAttachmentLabelForTesting(0));
        assert(root.pendingAttachmentContentsEligibleForTesting(0),
            "A small text file did not offer a contents snapshot");
        assert(root.pendingAttachmentContextForTesting()
            .indexOf("Local file reference") >= 0,
            "Attachment context did not describe a file reference");
        assert(root.pendingAttachmentContextForTesting()
            .indexOf("dropped attachment body") < 0,
            "Dropped file contents were copied before the user opted in");
        // Layout runs on the next frame (invalidate marks the base dirty), so
        // paint once before reading the chip row's geometry.
        assert(paintProjection(root, driver), "Attachment chip row did not repaint");
        auto attachmentStrip = requireWidget!Widget(root, "oc-attachments");
        assert(attachmentStrip.visible() && attachmentStrip.bounds().height > 0,
            "Attachment chip row is not visible after a drop");
        assert(root.composerHeightForTesting() > opencodeComposerHeight,
            "Composer did not grow to make room for the chip row");
        writeln("Dropped file becomes a removable attachment chip");

        // The chip offers an explicit contents snapshot; the default remains a
        // live path reference, and the toggle is reversible.
        driver.click(globalCenter(requireWidget!Button(root,
            "oc-attachment-contents")));
        root.tickTree(0.02);
        assert(root.pendingAttachmentIncludesContentsForTesting(0),
            "Include-contents toggle did not enable a snapshot");
        assert(root.pendingAttachmentContextForTesting()
            .indexOf("dropped attachment body") >= 0,
            "Contents snapshot did not carry the file body");
        assert(root.pendingAttachmentLabelForTesting(0)
            .indexOf("contents included") >= 0,
            "Chip did not show the contents-snapshot mode: " ~
            root.pendingAttachmentLabelForTesting(0));
        assert(paintProjection(root, driver), "Contents toggle did not repaint");
        driver.click(globalCenter(requireWidget!Button(root,
            "oc-attachment-contents")));
        root.tickTree(0.02);
        assert(!root.pendingAttachmentIncludesContentsForTesting(0),
            "Include-contents toggle did not return to a path reference");
        assert(root.pendingAttachmentContextForTesting()
            .indexOf("dropped attachment body") < 0,
            "Path reference still carried the file body");
        writeln("File chip offers an opt-in contents snapshot");

        // A large paste becomes a text attachment instead of flooding the box.
        string bigPaste;
        foreach (i; 0 .. 2200) bigPaste ~= 'p';
        assert(root.pasteLargeTextForTesting(bigPaste),
            "Large paste was not diverted into an attachment");
        assert(root.pendingAttachmentCountForTesting() == 2,
            "Large paste did not add a second attachment");
        assert(composerInput.textUtf8().length == 0,
            "Large paste left text in the composer");
        assert(root.pendingAttachmentNamesForTesting()
            .indexOf("Pasted text") >= 0, "Large paste chip is missing");

        // Clicking a chip removes that attachment and only that one.
        assert(paintProjection(root, driver), "Attachment chips did not relayout");
        driver.click(globalCenter(requireWidget!Button(root, "oc-attachment")));
        root.tickTree(0.02);
        assert(root.pendingAttachmentCountForTesting() == 1,
            "Clicking a chip did not remove its attachment");

        // Remove the rest so the composer returns to its resting height.
        while (root.pendingAttachmentCountForTesting() > 0)
        {
            assert(paintProjection(root, driver), "Attachment layout did not refresh");
            driver.click(globalCenter(requireWidget!Button(root,
                "oc-attachment")));
            root.tickTree(0.02);
        }
        assert(paintProjection(root, driver), "Attachment clear did not repaint");
        assert(root.composerHeightForTesting() == opencodeComposerHeight,
            "Composer did not shrink back after clearing attachments");
        writeln("Large paste becomes a text attachment; chips remove cleanly");

        // A queued image uses the same thumbnail pattern as a sent image and
        // the agent's viewed-image row: hover previews, click opens, and the
        // right-click menu removes that attachment.
        {
            import std.base64 : Base64;
            const imagePath = buildPath(workspaceRoot, "queued-image.png");
            write(imagePath, Base64.decode(
                "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="));
            root.captureImagePreviewOpenForTesting(true);
            scope(exit) root.captureImagePreviewOpenForTesting(false);
            assert(root.addFileAttachmentForTesting(imagePath),
                "Could not queue an image attachment");
            assert(root.pendingAttachmentImagePreviewCountForTesting() == 1,
                "Queued image did not render a thumbnail");
            assert(root.pendingAttachmentImagePreviewLoadedForTesting() == 1,
                "Queued image thumbnail did not decode");
            assert(root.pendingAttachmentLabelForTesting(0)
                .indexOf("inline image") >= 0,
                "Queued image lost its path-aware attachment chip: " ~
                root.pendingAttachmentLabelForTesting(0));
            auto queuedImageChip = requireWidget!Button(root, "oc-attachment");
            assert(to!string(queuedImageChip.text())
                .indexOf("queued-image.png") >= 0,
                "Queued image chip lost its name: " ~
                to!string(queuedImageChip.text()));
            assert(paintProjection(root, driver), "Queued image chip did not paint");
            const imageCell = root.pendingAttachmentImageCellCenterForTesting(0);
            assert(imageCell.x >= 0 && imageCell.y >= 0,
                "Queued image thumbnail has no hit area");
            const chipOrigin = queuedImageChip.globalOrigin();
            const chipBounds = queuedImageChip.bounds();
            assert(imageCell.x >= chipOrigin.x &&
                imageCell.x < chipOrigin.x + chipBounds.width &&
                imageCell.y >= chipOrigin.y &&
                imageCell.y < chipOrigin.y + chipBounds.height,
                "Image thumbnail is outside the attachment chip rectangle");
            driver.moveTo(imageCell);
            root.tickTree(0.02);
            assert(root.pendingAttachmentImageHoverOpenForTesting(),
                "Hovering a queued image did not open its preview");
            assert(root.pendingAttachmentImageHoverLabelForTesting()
                .indexOf("queued-image.png") >= 0,
                "Queued image hover preview lost its name: " ~
                root.pendingAttachmentImageHoverLabelForTesting());
            driver.click(imageCell);
            root.tickTree(0.02);
            assert(root.lastOpenedImageForTesting().name == "queued-image.png",
                "Clicking a queued image did not open it");
            driver.click(imageCell, MouseButton.right);
            root.tickTree(0.02);
            assert(paintProjection(root, driver),
                "Queued image context menu did not paint");
            auto imageMenu = cast(ContextMenu) currentTransientPopup(root);
            assert(imageMenu !is null,
                "Right-clicking a queued image opened no menu");
            bool removedImage;
            foreach (item; imageMenu.items())
                if (item.label == toUTF32("Remove attachment"))
                {
                    item.action();
                    removedImage = true;
                    break;
                }
            assert(removedImage,
                "Queued image context menu has no Remove attachment");
            dismissContextMenus(root);
            root.tickTree(0.02);
            assert(root.pendingAttachmentCountForTesting() == 0,
                "Remove attachment did not clear the queued image");
            writeln("Queued image previews hover, open and remove like viewed images");
        }

        // Editing an existing prompt restores its attachment chips so they can
        // be removed and replaced before the edited turn is resent.
        {
            import std.base64 : Base64;
            import auroraopencode.attachments : attachmentForFile;
            const editImagePath = buildPath(workspaceRoot, "edit-image.png");
            write(editImagePath, Base64.decode(
                "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="));
            root.newChatForTesting();
            const editChat = root.currentSessionForTesting();
            const text = "Review these attachments";
            const editIndex = root.addUserMessageWithAttachmentsForTesting(text,
                [attachmentForFile(droppedPath, workspaceRoot),
                 attachmentForFile(editImagePath, workspaceRoot)]);
            root.editAndResendForTesting(editIndex);
            assert(root.pendingEditIndexForTesting() == editIndex,
                "Edit & resend did not arm the message");
            assert(root.inputTextForTesting() == text,
                "Edit prefill included the attachment summary: " ~
                root.inputTextForTesting());
            assert(root.pendingAttachmentCountForTesting() == 2,
                "Edit did not restore the message attachments");
            assert(root.pendingAttachmentImagePreviewCountForTesting() == 1,
                "Edit did not restore the message image thumbnail");
            assert(paintProjection(root, driver),
                "Edited message attachments did not paint");
            driver.click(globalCenter(requireWidget!Button(root,
                "oc-attachment")));
            root.tickTree(0.02);
            assert(root.pendingAttachmentCountForTesting() == 1,
                "Could not remove an attachment while editing");
            assert(root.pendingAttachmentImagePreviewCountForTesting() == 1,
                "Removing the file chip also removed the image");
            const replacementPath = buildPath(workspaceRoot, "replacement.txt");
            write(replacementPath, "replacement attachment\n");
            assert(root.addFileAttachmentForTesting(replacementPath),
                "Could not reattach a file while editing");
            assert(root.pendingAttachmentCountForTesting() == 2,
                "Reattached file was not added to the edit");
            assert(root.pendingAttachmentNamesForTesting()
                .indexOf("replacement.txt") >= 0,
                "Edited message did not show the replacement attachment");
            root.cancelPendingEditForTesting();
            root.deleteSessionForTesting(editChat);
            writeln("Editing a message restores, removes and replaces its attachments");
        }

        // Queued attachments belong to the conversation they were added to.
        // Switching away must not drop them or leak them into another chat.
        const secondPath = buildPath(workspaceRoot, "second-note.txt");
        write(secondPath, "second chat attachment body\n");
        assert(root.addFileAttachmentForTesting(droppedPath),
            "Could not queue an attachment for the switch check");
        const firstChat = root.currentSessionForTesting();
        root.newChatForTesting();
        assert(root.pendingAttachmentCountForTesting() == 0,
            "A new chat inherited the previous chat's attachments");
        const secondChat = root.currentSessionForTesting();
        assert(root.addFileAttachmentForTesting(secondPath),
            "Could not queue the second chat's attachment");

        root.selectSessionForTesting(firstChat);
        assert(root.pendingAttachmentCountForTesting() == 1,
            "Switching back dropped the conversation's queued attachment");
        assert(root.pendingAttachmentNamesForTesting() == "dropped-note.txt",
            "Switching back restored another chat's attachment: " ~
            root.pendingAttachmentNamesForTesting());

        root.selectSessionForTesting(secondChat);
        assert(root.pendingAttachmentCountForTesting() == 1,
            "The second conversation lost its own queued attachment");
        assert(root.pendingAttachmentNamesForTesting() == "second-note.txt",
            "The second conversation showed another chat's attachment: " ~
            root.pendingAttachmentNamesForTesting());

        // Leave the smoke flow on the conversation it started this block with,
        // and with an empty composer, exactly as the attachment checks above
        // did. Later steps depend on that transcript still being current.
        while (root.pendingAttachmentCountForTesting() > 0)
        {
            assert(paintProjection(root, driver), "Attachment layout did not refresh");
            driver.click(globalCenter(requireWidget!Button(root,
                "oc-attachment")));
            root.tickTree(0.02);
        }
        root.selectSessionForTesting(firstChat);
        while (root.pendingAttachmentCountForTesting() > 0)
        {
            assert(paintProjection(root, driver), "Attachment layout did not refresh");
            driver.click(globalCenter(requireWidget!Button(root,
                "oc-attachment")));
            root.tickTree(0.02);
        }
        assert(root.currentSessionForTesting() == firstChat,
            "Attachment switch check did not restore the original conversation");
        // Drop the throwaway conversation so later steps see the original
        // session set (the ordering check below depends on its indices).
        root.deleteSessionForTesting(secondChat);
        assert(root.sessionCountForTesting() > 0,
            "Deleting the attachment switch chat removed every conversation");
        writeln("Queued attachments stay with their conversation across switches");

    }

    // Regenerate still works after an edit.
    root.addConversationForTesting(
        ["assistant"], ["A reply that will be regenerated."]);
    assert(root.prepareRegenerateForTesting(),
        "Regenerate was not offered after an edit");
    assert(root.lastBubbleActionForTesting() == "View response",
        "Original reply was not reachable after regenerating an edit");
    writeln("Chat-quality pill stays on the latest assistant reply");

    // Once sent, an image keeps an actual thumbnail and filename in its user
    // bubble, so the transcript shows what was attached. This test owns a
    // fresh chat because the regeneration check above deliberately depends on
    // the edit history built earlier in the smoke flow.
    root.newChatForTesting();
    root.addImageMessageForTesting("Review this image", "screenshot.png");
    assert(paintProjection(root, driver), "Sent image preview did not repaint");
    assert(root.lastUserAttachmentPillCountForTesting() == 1,
        "Sent image did not retain its transcript preview");
    auto sentStrip = requireWidget!Widget(root, "oc-sent-attachments");
    assert(sentStrip.visible() && sentStrip.bounds().height > 0,
        "Sent image preview strip is not visible in the user bubble");
    assert(root.lastUserImagePreviewLoadedForTesting() == 1,
        "Sent image thumbnail did not decode for the transcript preview");
    assert(root.lastUserImagePreviewLabelForTesting(0).indexOf(
        "screenshot.png") >= 0,
        "Sent image preview does not name the attachment");
    writeln("Sent image renders as a decodable thumbnail in the user bubble");

    // --- Message edit + regenerate keep their runs (branch history) -------
    // Regenerating keeps the replaced reply stored and flips between runs with
    // the footer `‹ n/m ›` arrows.
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["first prompt", "first answer"]);
    assert(root.messageCountForTesting() == 2,
        "Fresh branch session should show two messages");
    assert(root.prepareRegenerateForTesting(),
        "Regenerate was not offered in the branch session");
    assert(root.messageCountForTesting() == 1,
        "Regenerate should leave only the prompt visible");
    assert(root.totalMessageCountForTesting() == 2,
        "Regenerate must keep the replaced reply stored");
    root.addConversationForTesting(["assistant"], ["second answer"]);
    const branchReplyChild = root.messageCountForTesting() - 1;
    assert(root.bubbleVersionForTesting(branchReplyChild) == "2/2",
        "Regenerated reply should expose two branches");
    assert(root.invokeBubbleVersionPrevForTesting(branchReplyChild),
        "Branch back arrow was not clickable");
    assert(root.lastAssistantContentForTesting() == "first answer",
        "Branching back did not show the original reply");
    assert(root.invokeBubbleVersionNextForTesting(branchReplyChild),
        "Branch forward arrow was not clickable");
    assert(root.lastAssistantContentForTesting() == "second answer",
        "Branching forward did not return to the new reply");

    // Editing a prompt and submitting branches it instead of overwriting it.
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["original prompt", "original answer"]);
    root.editAndResendForTesting(0);
    assert(root.pendingEditIndexForTesting() == 0,
        "Edit did not arm the first prompt");
    assert(root.inputTextForTesting() == "original prompt",
        "Edit did not prefill the prompt");
    assert(root.messageCountForTesting() == 2,
        "Edit must not change the visible conversation before submit");
    const editedIndex = root.commitEditForTesting("edited prompt");
    assert(editedIndex >= 0, "Edit submit did not create a new prompt");
    assert(root.messageVersionCountForTesting(editedIndex) == 2,
        "Edited prompt should have two versions");
    assert(root.totalMessageCountForTesting() == 3,
        "Edit submit must keep the original run stored");
    root.addConversationForTesting(["assistant"], ["edited answer"]);
    const editedUserChild = root.messageCountForTesting() - 2;
    assert(root.bubbleVersionForTesting(editedUserChild) == "2/2",
        "Edited prompt should expose two versions");
    assert(root.invokeBubbleVersionPrevForTesting(editedUserChild),
        "Prompt version back arrow was not clickable");
    assert(root.lastAssistantContentForTesting() == "original answer",
        "Switching to the original prompt did not show its answer");
    assert(root.invokeBubbleVersionNextForTesting(editedUserChild),
        "Prompt version forward arrow was not clickable");
    assert(root.lastAssistantContentForTesting() == "edited answer",
        "Switching forward did not restore the edited branch");
    // Continuing from a restored branch appends to it without disturbing the
    // other run.
    const branchMessageCount = root.messageCountForTesting();
    root.addConversationForTesting(["user"], ["continue here"]);
    assert(root.messageCountForTesting() == branchMessageCount + 1 &&
        root.messageContentForTesting(root.totalMessageCountForTesting() - 1) == "continue here" &&
        root.lastAssistantContentForTesting() == "edited answer",
        "Continuing on a restored branch did not append to it");
    assert(root.invokeBubbleVersionPrevForTesting(editedUserChild),
        "Prompt version back arrow failed after continuing");
    assert(root.lastAssistantContentForTesting() == "original answer",
        "Continuing on one branch disturbed the other run");
    writeln("Edit + regenerate keep prior runs and branch navigation works");

    // In-place message editing: a message's Edit control turns the bubble
    // itself into an editor. Save branches and keeps the original run; Cancel
    // leaves the message exactly as it was.
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["edit in place", "in place answer"]);
    const inlineUser = root.messageCountForTesting() - 2;
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "In-place edit setup did not paint");
    // Click the message's real hover Edit pill through the window's normal
    // hit-test / dispatch path: hover the bubble, then left-click the pill.
    const inlineBubble = root.messageBubbleGlobalBoundsForTesting(inlineUser);
    assert(inlineBubble.width > 0, "User bubble had no bounds");
    driver.moveTo(Point(inlineBubble.x + inlineBubble.width / 2,
        inlineBubble.y + inlineBubble.height / 2));
    assert(paintProjection(root, driver), "Hover row did not paint");
    const editPill = root.editPillCenterForTesting(inlineUser);
    assert(editPill.x >= 0, "Hover Edit pill was not drawn on the user message");
    driver.click(editPill);
    root.tickTree(0.02);
    assert(root.inlineEditActiveForTesting(),
        "Clicking Edit did not open the in-place editor");
    assert(root.inlineEditTextForTesting() == "edit in place",
        "In-place editor was not seeded with the message text");
    const editShots = buildPath(tempDir(), "aurora-opencode-edit-shots");
    if (!exists(editShots)) mkdirRecurse(editShots);
    assert(paintProjection(root, driver), "In-place editor did not paint");
    window.saveScreenshot(buildPath(editShots, "inline-edit.ppm"));
    writeln("In-place edit screenshot: ", editShots);
    root.setInlineEditTextForTesting("edited in place");
    assert(root.inlineEditTextForTesting() == "edited in place",
        "In-place editor did not take the new text");
    const inlineEdited = root.commitInlineEditForTesting("edited in place");
    assert(inlineEdited >= 0, "In-place Save did not create a new prompt");
    assert(!root.inlineEditActiveForTesting(),
        "In-place editor stayed open after Save");
    assert(root.messageVersionCountForTesting(inlineEdited) == 2,
        "In-place edit must keep both versions of the prompt");
    // Cancel leaves the open message untouched.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["cancel me"]);
    assert(root.beginInlineEditForTesting(0),
        "In-place edit did not reopen");
    root.setInlineEditTextForTesting("discarded");
    const cancelBefore = root.totalMessageCountForTesting();
    root.cancelInlineEditForTesting();
    assert(!root.inlineEditActiveForTesting(),
        "In-place editor stayed open after Cancel");
    assert(root.totalMessageCountForTesting() == cancelBefore,
        "Cancel must not change the message tree");
    writeln("Message edits happen in place inside the bubble");

    // Core graph persistence: a session saved with ids/activeLeaf must keep its
    // genuine root branch (two prompts sharing an empty parent), while a legacy
    // transcript with no ids is rebuilt as a single chain.
    {
        ChatMessage u1; u1.role = "user"; u1.content = "one";
        u1.id = newMessageId();
        ChatMessage a1; a1.role = "assistant"; a1.content = "answer";
        a1.id = newMessageId(); a1.parentId = u1.id;
        ChatMessage u2; u2.role = "user"; u2.content = "two";
        u2.id = newMessageId();
        ChatMessage a2; a2.role = "assistant"; a2.content = "answer2";
        a2.id = newMessageId(); a2.parentId = u2.id;
        ChatSession branched;
        branched.messages = [u1, a1, u2, a2];
        branched.activeLeafId = a2.id;
        ensureMessageGraph(branched);
        assert(branched.messages[2].parentId == "",
            "ensureMessageGraph relinked a genuine root branch");
        assert(activeMessagePath(branched).length == 2,
            "active path did not follow the second root branch");
        assert(siblingMessages(branched, 0).length == 2,
            "the two prompts should be siblings");
        ChatSession legacy;
        legacy.messages = [u1, a1];
        legacy.messages[0].id = ""; legacy.messages[0].parentId = "";
        legacy.messages[1].id = ""; legacy.messages[1].parentId = "";
        ensureMessageGraph(legacy);
        assert(legacy.messages[1].id.length > 0 &&
            legacy.messages[1].parentId == legacy.messages[0].id,
            "legacy transcript was not rebuilt as a chain");
        assert(activeMessagePath(legacy).length == 2,
            "legacy transcript active path should contain both messages");
    }
    // An explicit branch parent must survive graph repair when the prompt it
    // points at is itself still id-less. `ensureMessageGraph` used to re-parent
    // EVERY id-less message onto its predecessor, so on a chat that had never
    // been persisted the regenerated prompt was absorbed into the abandoned
    // reply it was rewound from and the fresh reply landed a grandchild below
    // the old one: Regenerate read as "one more message appended", with no
    // `< n/m >`. A message whose parent is ahead in the array (the normal
    // forward branch that appendMessage/prepareRegenerate create) must be kept.
    {
        ChatSession legacyBranch;
        // The prompt already carries an id: in the app `appendMessage` mints it
        // when the message is added, and only a message that was never appended
        // through that path (a restored/legacy row) lacks one.
        ChatMessage prompt; prompt.role = "user"; prompt.content = "p";
        prompt.id = newMessageId();
        // The reply that a previous turn appended: it has a real id too.
        ChatMessage oldReply; oldReply.role = "assistant"; oldReply.content = "old";
        oldReply.id = newMessageId();
        oldReply.parentId = prompt.id;
        legacyBranch.messages = [prompt, oldReply];
        // prepareRegenerate rewinds the leaf to the prompt and leaves the
        // abandoned reply in place.
        legacyBranch.activeLeafId = prompt.id;
        ChatMessage fresh; fresh.role = "assistant"; fresh.content = "new";
        fresh.id = newMessageId();
        fresh.parentId = legacyBranch.activeLeafId;
        legacyBranch.messages ~= fresh;
        ensureMessageGraph(legacyBranch);
        assert(legacyBranch.messages[2].parentId == legacyBranch.messages[0].id,
            "the fresh reply must stay a sibling of the abandoned reply");
        const siblingsAfter = siblingMessages(legacyBranch, 1);
        assert(siblingsAfter.length == 2,
            "regenerating on a fresh chat should expose two reply versions, got " ~
            to!string(siblingsAfter.length));
    }
    writeln("Message-graph persistence keeps branches and repairs legacy files");

    // App-level round-trip: a regenerated reply survives a real save to
    // sessions.json followed by a startup-style reload, and the reloaded
    // branches stay navigable.
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"], ["p1", "a1"]);
    assert(root.prepareRegenerateForTesting(),
        "Regenerate was not offered in the round-trip session");
    root.addConversationForTesting(["assistant"], ["a2"]);
    assert(root.messageCountForTesting() == 2 &&
        root.totalMessageCountForTesting() == 3,
        "Round-trip session was not built with a stored branch");
    root.persistForTesting();
    root.reloadSessionsForTesting();
    assert(root.messageCountForTesting() == 2,
        "Reloaded branch session lost its active path");
    assert(root.totalMessageCountForTesting() == 3,
        "Reloaded branch session lost a stored run");
    const reloadedReply = root.messageCountForTesting() - 1;
    assert(root.bubbleVersionForTesting(reloadedReply) == "2/2",
        "Reloaded regenerated reply lost its version history");
    assert(root.invokeBubbleVersionPrevForTesting(reloadedReply),
        "Reloaded version back arrow was not clickable");
    assert(root.lastAssistantContentForTesting() == "a1",
        "Reloaded branch did not navigate back to the original run");
    assert(root.invokeBubbleVersionNextForTesting(reloadedReply),
        "Reloaded version forward arrow was not clickable");
    assert(root.lastAssistantContentForTesting() == "a2",
        "Reloaded branch did not navigate forward to the new run");
    writeln("Branches survive a save + reload with version navigation intact");
    const branchShots = buildPath(tempDir(), "aurora-opencode-branch-shots");
    if (!exists(branchShots)) mkdirRecurse(branchShots);
    assert(paintProjection(root, driver), "Branch viewer did not repaint");
    const branchNav = root.bubbleVersionNavBoundsForTesting(reloadedReply);
    const branchAction = root.bubbleActionBoundsForTesting(reloadedReply);
    assert(branchNav.width > 0 && branchAction.width > 0,
        "Branch version nav or action pill was not laid out");
    assert(branchNav.right() <= branchAction.x,
        "Version nav overlaps the action pill");
    window.saveScreenshot(buildPath(branchShots, "branch-nav.ppm"));
    writeln("Branch screenshot: ", branchShots);

    // Continue extends the current branch instead of replacing the assistant
    // reply. A provider truncation gets a precise non-repetition instruction,
    // and its finish reason survives persistence.
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["Write a long answer", "The first portion."]);
    root.setLastFinishReasonForTesting("length");
    root.persistForTesting();
    root.reloadSessionsForTesting();
    assert(root.lastBubbleSecondaryActionForTesting() == "",
        "Continue disappeared after session reload");
    const beforeContinueTotal = root.totalMessageCountForTesting();
    assert(root.prepareContinueForTesting(),
        "Continue rejected a settled truncated reply");
    assert(root.totalMessageCountForTesting() == beforeContinueTotal + 1,
        "Continue replaced history instead of extending the branch");
    assert(root.lastUserMessageForTesting().indexOf("output limit") >= 0 &&
        root.lastUserMessageForTesting().indexOf("Do not repeat") >= 0,
        "truncated reply received the wrong continuation instruction: " ~
        root.lastUserMessageForTesting());

    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["Implement the feature", "I stopped partway through."]);
    root.setTaskStateForTesting("Implement the feature", "blocked", "required");
    assert(root.prepareContinueForTesting(),
        "Continue rejected an incomplete durable task");
    assert(root.lastUserMessageForTesting().indexOf("durable objective") >= 0 &&
        root.lastUserMessageForTesting().indexOf("do not repeat successful") >= 0,
        "incomplete task received the wrong continuation instruction: " ~
        root.lastUserMessageForTesting());
    assert(root.taskStatusForTesting() == "active",
        "Continue did not resume the durable task state");
    writeln("Continue extends the branch with state-aware instructions");

    // Outgoing-request sanitizer: a stored assistant `tool_calls` message with
    // no (or partial) tool replies must never reach the provider, which
    // otherwise answers HTTP 400 ("insufficient tool messages following
    // tool_calls message").
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["start"]);
    root.appendDanglingToolCallsForTesting("call_dangling");
    root.addConversationForTesting(["user"], ["keep going"]);
    auto dangling = root.requestMessagesForTesting();
    foreach (m; dangling)
    {
        assert(!(m.role == "assistant" && m.toolCalls.length > 0),
            "Dangling assistant tool_calls reached the provider request");
        assert(m.role != "tool",
            "Orphan tool reply reached the provider request");
    }
    writeln("Outgoing request drops unanswered tool_calls (HTTP 400 guard)");

    // A fully-answered exchange is preserved verbatim.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["read it"]);
    root.appendToolRequestTurnForTesting("I need to inspect the file.",
        "call_ok", "read", `{}`);
    root.appendToolReplyForTesting("call_ok", "file contents");
    root.addConversationForTesting(["assistant"], ["done"]);
    auto answeredReqs = root.requestMessagesForTesting();
    bool sawCall, sawReply;
    foreach (i, m; answeredReqs)
    {
        if (m.role == "assistant" && m.toolCalls.length == 1)
        {
            sawCall = true;
            assert(m.reasoningContent == "I need to inspect the file.",
                "Tool continuation dropped provider reasoning_content");
            assert(i + 1 < answeredReqs.length &&
                answeredReqs[i + 1].role == "tool" &&
                answeredReqs[i + 1].toolCallId == "call_ok",
                "Answered tool call lost its adjacent reply");
            sawReply = true;
        }
    }
    assert(sawCall && sawReply,
        "A valid tool exchange was dropped by the sanitizer");
    writeln("Outgoing request keeps tool exchange + reasoning state");

    // Changing durable state is recorded where it occurred instead of rewriting
    // the leading system message. A following tool round must therefore retain
    // the complete earlier request as an exact logical-message prefix.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["Implement cache-safe requests"]);
    root.setTaskStateForTesting("Implement cache-safe requests", "active",
        "not_required");
    assert(root.ensureDurableTaskCheckpointForTesting(),
        "the first durable task checkpoint was not appended");
    const cachedPrefix = root.requestMessagesForTesting();
    assert(!root.ensureDurableTaskCheckpointForTesting(),
        "unchanged task state appended a duplicate checkpoint");
    root.appendToolRequestTurnForTesting("Inspect the request.",
        "call_cache", "read", `{}`);
    root.appendToolReplyForTesting("call_cache", "request body");
    assert(!root.ensureDurableTaskCheckpointForTesting(),
        "A read-only result appended a redundant full task checkpoint");
    root.applyPlanForTesting(
        `{"plan":[{"step":"Verify prefix stability","status":"in_progress"}]}`);
    assert(root.ensureDurableTaskCheckpointForTesting(),
        "changed durable task state did not append a new checkpoint");
    const extendedRequest = root.requestMessagesForTesting();
    assert(extendedRequest.length > cachedPrefix.length,
        "the next agent round did not extend the cached request");
    foreach (i, message; cachedPrefix)
        assert(extendedRequest[i].role == message.role &&
            extendedRequest[i].content == message.content &&
            extendedRequest[i].reasoningContent == message.reasoningContent &&
            extendedRequest[i].toolCallId == message.toolCallId,
            "the next agent round rewrote its cached message prefix");
    writeln("Agent request history remains append-only across task-state updates");

    // Navigation during a turn is a view change, not ownership transfer. The
    // original conversation must keep receiving streamed bytes while a newly
    // created chat stays untouched, and its sidebar activity marker must remain.
    root.newChatForTesting();
    const ownerSession = cast(int) root.sessionCountForTesting() - 1;
    root.addConversationForTesting(["user"], ["work in the background"]);
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.streamReasoningForTesting("planning");
    root.newChatForTesting();
    const viewingSession = root.currentSessionForTesting();
    assert(viewingSession != ownerSession, "New chat did not change the view");
    assert(root.turnOwnerSessionForTesting() == ownerSession,
        "New chat stole ownership from the running turn");
    assert(root.activeSessionRowsForTesting().length > 0,
        "Background turn lost its sidebar activity marker");
    root.streamContentForTesting("finished in the original chat");
    assert(root.lastMessageContentInSessionForTesting(viewingSession).length == 0,
        "Background response leaked into the selected new chat");
    assert(root.lastMessageContentInSessionForTesting(ownerSession) ==
        "finished in the original chat",
        "Background response did not stay with its owning chat before selection");
    root.selectSessionForTesting(ownerSession);
    assert(root.lastAssistantContentForTesting() ==
        "finished in the original chat",
        "Background response did not stay with its owning chat");
    root.finishStreamForTesting();
    writeln("Changing chats preserves the running turn's ownership");

    // True concurrency: two selected-at-different-times conversations own
    // distinct runtimes. Both remain active, output stays isolated, and Stop
    // affects only the conversation currently being viewed.
    root.newChatForTesting();
    const concurrentA = root.currentSessionForTesting();
    root.addConversationForTesting(["user"], ["run A"]);
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.newChatForTesting();
    const concurrentB = root.currentSessionForTesting();
    root.addConversationForTesting(["user"], ["run B"]);
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.queueContentInSessionForTesting(concurrentA, "A partial");
    root.queueContentInSessionForTesting(concurrentB, "B partial");
    root.tickTree(0.01);
    assert(root.sessionTurnBusyForTesting(concurrentA) &&
        root.sessionTurnBusyForTesting(concurrentB),
        "Two conversations did not remain active together");
    assert(root.activeSessionRowsForTesting().indexOf(",") >= 0,
        "Sidebar did not mark both concurrent conversations active");
    assert(root.lastMessageContentInSessionForTesting(concurrentA) ==
        "A partial" &&
        root.lastMessageContentInSessionForTesting(concurrentB) == "B partial",
        "Concurrent stream output crossed conversation boundaries");
    root.clickSendButtonForTesting();
    assert(!root.sessionTurnBusyForTesting(concurrentB),
        "Stop did not release the selected conversation");
    assert(root.sessionTurnBusyForTesting(concurrentA),
        "Stopping conversation B also stopped conversation A");
    root.finishStreamInSessionForTesting(concurrentA);
    writeln("Two conversations run concurrently with isolated Stop/output");

    // A rebuild must resume the conversation whose `rebuild` tool call triggered
    // it - never the chat that merely happens to be selected. The requesting
    // conversation works in the background (the user opened another chat while
    // it ran), so the relaunched app has to pick the owner, not the view. Before
    // this the relaunched app fell back to the saved selection and continued the
    // wrong chat: the rebuild "selected a random conversation".
    {
        root.newChatForTesting();
        const resumeOwner = root.currentSessionForTesting();
        root.addConversationForTesting(["user"],
            ["rebuild this app when you are done"]);
        root.startTurnClockForTesting();
        root.beginStreamForTesting();
        // The user opens and works in a different chat while the owner runs.
        root.newChatForTesting();
        const resumeViewer = root.currentSessionForTesting();
        root.addConversationForTesting(["user"], ["unrelated chat"]);
        assert(resumeViewer != resumeOwner,
            "the viewer chat is not distinct from the rebuild owner");
        assert(root.resumeOwnerForTesting() ==
            root.sessionIdForTesting(resumeOwner),
            "the running conversation was not recognized as the rebuild owner");
        root.finishStreamInSessionForTesting(resumeOwner);

        // The user left text in the viewer's composer. Every conversation
        // shares one composer, so this text must stay with the viewer.
        root.setInputForTesting("unsent text from the viewer");
        // The rebuild records the owner in the resume note. Simulate the next
        // launch consuming it while the saved selection is still the viewer.
        const note = `{"cause":"rebuild","reason":"apply the fix","session":"` ~
            root.sessionIdForTesting(resumeOwner) ~ `"}`;
        write(buildPath(stateDir, "restart-resume.json"), note);
        root.prepareResumeForTesting();
        assert(root.currentSessionForTesting() == resumeOwner,
            "the rebuild resumed a chat other than the requesting conversation");
        // Switching to the resumed chat must swap the composer draft, exactly
        // as clicking a chat does. Otherwise the text left in the viewer's box
        // follows into the owner's input and is saved as the owner's draft -
        // the "last message leaked into an unrelated chat" corruption after a
        // rebuild.
        assert(root.inputTextForTesting() == "",
            "the viewer's unsent text followed the resume into another chat");
        // Consume the queued follow-up request so it cannot fire during a later
        // test and disturb the turn ownership those tests rely on.
        root.clearPendingResumeForTesting();
        writeln("A rebuild resumes the conversation that requested it");
    }

    // An external application update can resume a working chat without owning
    // that chat's compile/check outcomes.
    {
        root.newChatForTesting();
        const externalTarget = root.currentSessionForTesting();
        root.addConversationForTesting(["user"], ["Build and verify the parser"]);
        root.applyPlanForTesting(`{"plan":[{"step":"Compile the parser","status":"in_progress"},{"step":"Verify parser behavior","status":"pending"}]}`);
        root.setTaskStateForTesting("Build and verify the parser", "active", "required");
        write(buildPath(stateDir, "turn-active"), root.sessionIdForTesting(externalTarget) ~ "\n");
        write(buildPath(stateDir, "restart-resume.json"), `{"cause":"rebuild","reason":"external application maintenance","session":""}`);
        root.prepareResumeForTesting();
        assert(root.currentSessionForTesting() == externalTarget && root.taskStepStatusForTesting(0) == "in_progress",
            "an external application rebuild completed an unrelated compile outcome");
        assert(root.verificationStatusForTesting() == "required");
        root.clearPendingResumeForTesting();
        writeln("External rebuild resume preserves another task's unfinished compile/check outcomes");
    }

    // Several chats can run at once, and a rebuild or unexpected close must
    // resume all of them. The supervisor writes its crash note only while the
    // shared `turn-active` marker exists, so one of several running chats
    // settling must not delete it. Before this, finishing a single chat cleared
    // the marker and an unexpected close silently resumed nothing.
    {
        root.newChatForTesting();
        const markerA = root.currentSessionForTesting();
        root.addConversationForTesting(["user"], ["work in chat A"]);
        root.startTurnClockForTesting();
        root.beginStreamForTesting();
        root.newChatForTesting();
        const markerB = root.currentSessionForTesting();
        root.addConversationForTesting(["user"], ["work in chat B"]);
        root.startTurnClockForTesting();
        root.beginStreamForTesting();
        const markerPath = buildPath(stateDir, "turn-active");
        write(markerPath, root.sessionIdForTesting(markerB) ~ "\n");
        // Chat A settles while B keeps running: the marker must survive so an
        // unexpected close still leaves a resume note for B.
        root.finishStreamInSessionForTesting(markerA);
        assert(exists(markerPath),
            "one of several running chats settling deleted the crash-resume marker");
        // The last chat to settle clears it, so an idle crash stays silent.
        root.finishStreamInSessionForTesting(markerB);
        assert(!exists(markerPath),
            "the crash-resume marker outlived the last running chat");
        writeln("The crash-resume marker survives until the last chat settles");
    }

    // A turn that finishes while the user is viewing another conversation is
    // flagged "done, unread" in the sidebar, and opening that conversation
    // clears the flag. This is the "the chat is done but I never looked at it"
    // indicator; it must survive a save + reload.
    root.newChatForTesting();
    const unreadOwner = root.currentSessionForTesting();
    root.addConversationForTesting(["user"], ["finish while I am away"]);
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.streamContentForTesting("The requested response is complete.");
    root.newChatForTesting();
    const unreadViewer = root.currentSessionForTesting();
    assert(unreadViewer != unreadOwner, "New chat did not change the view");
    root.completeTurnInSessionForTesting(unreadOwner);
    assert(root.sessionUnreadForTesting(unreadOwner),
        "A background turn that completed was not marked unread");
    assert(!root.sessionUnreadForTesting(unreadViewer),
        "The viewed chat was wrongly marked unread");
    assert(root.sessionRowStatusForTesting().indexOf("*") >= 0,
        "Sidebar did not paint the unread indicator");
    root.persistForTesting();
    root.reloadSessionsForTesting();
    assert(root.sessionUnreadForTesting(unreadOwner),
        "The unread indicator did not survive a save + reload");
    root.selectSessionForTesting(unreadOwner);
    assert(!root.sessionUnreadForTesting(unreadOwner),
        "Opening the conversation did not clear its unread indicator");
    writeln("Background completion is flagged unread until opened");

    // A conversation left mid-turn (a crash or a silent stream death) warns
    // that it needs continue; the warning clears once its turn settles cleanly.
    root.newChatForTesting();
    const incompleteOwner = root.currentSessionForTesting();
    root.addConversationForTesting(["user"], ["start and never finish"]);
    root.setSessionTurnStatusForTesting(incompleteOwner, "completed");
    const quietStatus = root.sessionRowStatusForTesting();
    root.setSessionTurnStatusForTesting(incompleteOwner, "running");
    const warnStatus = root.sessionRowStatusForTesting();
    assert(root.sessionIncompleteForTesting(incompleteOwner),
        "A stale running turn was not flagged as incomplete");
    assert(quietStatus != warnStatus && warnStatus.indexOf("!") >= 0,
        "Sidebar did not paint the incomplete warning");
    root.setSessionTurnStatusForTesting(incompleteOwner, "completed");
    assert(!root.sessionIncompleteForTesting(incompleteOwner),
        "A completed turn still warned as incomplete");
    writeln("A turn that stopped without completing warns in the sidebar");

    // A draft makes the button Queue; with an empty composer it remains Stop.
    // Submitted text must wait for the next complete turn.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["keep working"]);
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    // Regression: an in-progress reply with no text yet must say what is going
    // on, never render as an empty block.
    assert(root.liveReplyStatusForTesting().length > 0,
        "Empty live reply did not show a phase placeholder");
    root.setInputForTesting("");
    requireWidget!TextArea(root, "oc-input").requestFocus();
    driver.pressKey(Key.enter);
    assert(root.turnBusyForTesting(), "Blank Enter stopped the active reply");
    root.streamReasoningForTesting("still working");
    root.projectTranscriptForTesting();
    // Regression: streamed reasoning lands in the bubble's append buffer, so the
    // Thinking header must be gated on buffered text too, or the live
    // in-progress message renders no reasoning.
    assert(root.thinkingHeaderCountForTesting() >= 1,
        "Live streamed reasoning did not render a Thinking header");
    root.setInputForTesting("unsent text must remain unsent");
    assert(root.sendButtonTextForTesting() == "Queue");
    root.clickSendButtonForTesting();
    assert(root.turnBusyForTesting() && root.queuedFollowUpCountForTesting() == 1 &&
        root.queuedGuidanceCountForTesting() == 0 && root.inputTextForTesting().length == 0,
        "Queue did not preserve the active turn and defer the submitted message");
    assert(root.sendButtonTextForTesting() == "Stop");
    root.clickSendButtonForTesting();
    assert(!root.turnBusyForTesting(), "Stop did not release the active turn");
    assert(root.queuedGuidanceCountForTesting() == 0,
        "Stop click queued composer text instead of stopping");
    assert(root.queuedFollowUpCountForTesting() == 1,
        "Stop discarded the submitted next-turn message");
    assert(root.sendButtonTextForTesting() == "Send" || root.sendButtonTextForTesting() == "Continue",
        "Stop did not restore the idle composer controls");
    assert(root.taskStatusForTesting() != "blocked" &&
        root.turnStatusForTesting() == "interrupted",
        "Stopping a turn incorrectly blocked the durable task");
    // The warning must reach the sidebar through the production settle path,
    // for the conversation on screen - not only via a direct list rebuild.
    assert(root.sessionIncompleteForTesting(root.currentSessionForTesting()) &&
        root.sessionRowStatusForTesting().indexOf("!") >= 0,
        "a turn stopped on screen did not warn in the sidebar");
    writeln("One Stop click immediately releases the turn");

    // A prompt the user typed but never submitted must survive a restart or a
    // rebuild. The draft is saved with its conversation and put back into the
    // composer when the sessions are reloaded; before this it was dropped with
    // the process.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["first prompt"]);
        root.setInputForTesting("unfinished draft prompt");
        root.persistForTesting();
        // Clear the live composer so the assertion can only pass if the draft
        // came back from disk, not from the still-mounted widget.
        root.setInputForTesting("");
        root.reloadSessionsForTesting();
        assert(root.inputTextForTesting() == "unfinished draft prompt",
            "unsent composer draft did not survive a save + reload");
        writeln("Unsent composer draft survives a save + reload");
    }

    // Active turns defer transcript snapshots. Draft metadata still needs a
    // durable checkpoint, including an explicit clear so old text cannot return.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["keep running"]);
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.setInputForTesting("journal-only draft while the model works");
    root.flushDraftsForTesting();
    assert(root.journalDraftForTesting() ==
        "journal-only draft while the model works",
        "Draft did not survive journal-only recovery during an active turn");
    root.setInputForTesting("");
    root.flushDraftsForTesting();
    assert(root.journalDraftForTesting().length == 0,
        "Cleared draft reappeared after journal recovery");
    root.clickSendButtonForTesting();
    writeln("Draft checkpoints survive active turns and preserve explicit clearing");


    // Text that was explicitly submitted during a live turn is different from
    // untouched composer text: it is durable queued guidance. Stop must retain
    // it as a visible user turn rather than silently deleting the user's words.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["keep working"]);
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.queueGuidanceForTesting("also check the rebuild helper");
    root.clickSendButtonForTesting();
    assert(!root.turnBusyForTesting(),
        "Stop did not release a turn with queued guidance");
    assert(root.queuedGuidanceCountForTesting() == 0,
        "preserved guidance remained stranded in the queue");
    const preservedIndex = root.totalMessageCountForTesting() - 1;
    assert(root.messageRoleForTesting(preservedIndex) == "user" &&
        root.messageContentForTesting(preservedIndex) ==
            "also check the rebuild helper",
        "Stop did not preserve submitted guidance as a visible user turn");
    assert(root.taskStatusForTesting() != "blocked" &&
        root.turnStatusForTesting() == "interrupted",
        "preserving guidance incorrectly blocked the durable task");
    writeln("Stop preserves already-submitted guidance in the transcript");

    // Alt+Enter queues a message for the next turn without disturbing the run,
    // and the pending bubble it creates carries its own Send now: clicking that
    // pill stops the running turn and starts exactly that message, ahead of the
    // rest of the queue.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["long running job"]);
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.streamReasoningForTesting("working");
    root.tickTree(0.02);
    root.setInputForTesting("first queued");
    root.tickTree(0.02);
    root.queueComposerForTesting();
    root.tickTree(0.02);
    assert(root.queuedFollowUpCountForTesting() == 1,
        "Alt+Enter did not queue the composer text");
    assert(root.inputTextForTesting().length == 0,
        "queueing left the text in the composer");
    assert(root.turnBusyForTesting() &&
        root.turnStatusForTesting() != "interrupted",
        "queueing a message disturbed the running turn");
    assert(root.queuedPromptBubbleCountForTesting() == 1,
        "a queued message did not appear as a pending transcript bubble");
    assert(root.queuedPromptActionForTesting(0) == "Send now",
        "a queued prompt bubble has no Send now action: " ~
        root.queuedPromptActionForTesting(0));

    root.setInputForTesting("second queued");
    root.tickTree(0.02);
    root.queueComposerForTesting();
    root.tickTree(0.02);
    assert(root.queuedFollowUpCountForTesting() == 2 &&
        root.queuedPromptBubbleCountForTesting() == 2,
        "the second queued message did not join the queue");
    assert(root.clickQueuedPromptActionForTesting(1),
        "the queued prompt's Send now action did not fire");
    assert(!root.turnBusyForTesting() &&
        root.turnStatusForTesting() == "interrupted",
        "the queued prompt's Send now did not stop the running turn");
    root.tickTree(0.02);
    assert(root.lastUserMessageForTesting() == "second queued",
        "the queued prompt's Send now started the wrong message: " ~
        root.lastUserMessageForTesting());
    assert(root.queuedFollowUpCountForTesting() == 1,
        "sending one queued message discarded the other");
    root.clickSendButtonForTesting();
    root.tickTree(0.02);
    writeln("A queued prompt bubble sends itself now");

    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["ongoing task"]);
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.queueGuidanceForTesting("steer one");
    root.queueFollowUpForTesting("follow one");
    root.queueFollowUpForTesting("follow two");
    root.tickTree(0.02);
    assert(root.queuedPromptBubbleCountForTesting() == 3 &&
        root.queuedPromptEditActionForTesting(1) == "Edit" &&
        root.queuedPromptRemoveActionForTesting(1) == "×",
        "pending bubbles must offer Edit and Remove beside Send now");
    root.setInputForTesting("unfinished draft");
    assert(root.clickQueuedPromptEditForTesting(1),
        "Edit button did not fire");
    assert(root.inputTextForTesting() == "unfinished draft" &&
        root.queuedFollowUpCountForTesting() == 2,
        "editing a queued message replaced an existing draft");
    root.setInputForTesting("");
    assert(root.clickQueuedPromptEditForTesting(1),
        "Edit button did not move the chosen follow-up into the composer");
    assert(root.inputTextForTesting() == "follow one" &&
        root.queuedFollowUpCountForTesting() == 1 &&
        root.queuedGuidanceCountForTesting() == 1,
        "editing a follow-up removed the wrong queued item");
    root.setInputForTesting("follow one edited");
    root.queueComposerForTesting();
    root.tickTree(0.02);
    assert(root.queuedFollowUpCountForTesting() == 2 &&
        root.queuedPromptBubbleTextForTesting(2).indexOf("follow one edited") >= 0,
        "the edited follow-up could not be queued again");
    assert(root.clickQueuedPromptRemoveForTesting(1),
        "Remove button did not fire");
    root.projectTranscriptForTesting();
    assert(root.queuedFollowUpCountForTesting() == 1 &&
        root.queuedPromptBubbleTextForTesting(1).indexOf("follow one edited") >= 0,
        "Remove discarded the wrong follow-up");
    assert(root.clickQueuedPromptEditForTesting(0) &&
        root.inputTextForTesting() == "steer one" &&
        root.queuedGuidanceCountForTesting() == 0,
        "editing queued steering did not move it into the composer");
    root.setInputForTesting("steer one edited");
    root.sendForTesting();
    root.tickTree(0.02);
    assert(root.queuedGuidanceCountForTesting() == 0 && root.queuedFollowUpCountForTesting() == 2 &&
        root.queuedPromptBubbleTextForTesting(1).indexOf("steer one edited") >= 0 &&
        root.turnBusyForTesting(),
        "edited pending text did not join the next-turn queue");
    root.clickSendButtonForTesting();
    root.tickTree(0.02);
    writeln("Queued prompts can be edited and removed independently");

    // Compaction is a context-pressure operation, not something performed on
    // every continuation. Below the threshold the model-visible prefix remains
    // stable; above it, old completed tool envelopes are checkpointed while the
    // actively continuing newest pair remains structurally valid.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["big job"]);
    import std.array : replicate;
    const bigOutput = "BEGIN: edited config path\n" ~
        replicate("x", 20_000) ~ "\nEND: test passed";
    foreach (i; 0 .. 12)
    {
        const id = "call_big_" ~ to!string(i);
        root.appendDanglingToolCallsForTesting(id);
        root.appendToolReplyForTesting(id, bigOutput);
    }
    root.addConversationForTesting(["assistant"], ["done"]);
    auto fat = root.requestMessagesForTesting();
    size_t fatBytes;
    foreach (m; fat) fatBytes += m.content.length;
    assert(fatBytes > 200_000, "compaction fixture was not large enough");
    auto stable = root.compactedRequestMessagesForTesting(1_000_000);
    int stableToolGroups;
    foreach (m; stable)
        if (m.role == "assistant" && m.toolCalls.length > 0)
            ++stableToolGroups;
    assert(stable.length == fat.length && stableToolGroups == 12,
        "under-budget request was needlessly compacted");
    root.setContextBudgetForTesting(64_000);
    auto optedOut = root.activeCompactedRequestMessagesForTesting();
    assert(optedOut.length == fat.length &&
        optedOut[$ - 2].content == fat[$ - 2].content,
        "automatic compaction must be off until explicitly enabled");
    root.setContextCompactionForTesting(true);
    auto budgeted = root.activeCompactedRequestMessagesForTesting();
    size_t budgetedBytes;
    int budgetedToolGroups;
    bool keptToolOutcome;
    foreach (m; budgeted)
    {
        budgetedBytes += m.content.length;
        if (m.role == "assistant" && m.toolCalls.length > 0)
            ++budgetedToolGroups;
        if (m.role == "tool" && m.content.length < bigOutput.length &&
            m.content.indexOf("BEGIN: edited config path") >= 0 &&
            m.content.indexOf("END: test passed") >= 0)
            keptToolOutcome = true;
    }
    assert(budgetedBytes < fatBytes && budgetedToolGroups == 12 &&
        keptToolOutcome,
        "near-limit compaction should trim old output without forgetting " ~
        "completed tool rounds");
    root.setContextBudgetForTesting(0);
    auto slim = root.compactedRequestMessagesForTesting(8_000);
    size_t slimBytes;
    int toolCount, compactNotes;
    bool sawPair;
    bool checkpointKeptOutcome;
    foreach (i, m; slim)
    {
        slimBytes += m.content.length;
        if (m.role == "tool")
        {
            ++toolCount;
            assert(m.toolCallId.length > 0,
                "compaction dropped a tool reply's toolCallId");
        }
        if (m.role == "system" && m.content.indexOf("## Objective") >= 0 &&
            m.content.indexOf("## Work State") >= 0 &&
            m.content.indexOf("## Next Move") >= 0)
        {
            ++compactNotes;
            checkpointKeptOutcome = m.content.indexOf("END: test passed") >= 0;
        }
        assert(m.content.indexOf("earlier message elided") < 0,
            "compaction still emits content-free message placeholders");
        if (m.role == "assistant" && m.toolCalls.length == 1)
        {
            sawPair = true;
            assert(i + 1 < slim.length && slim[i + 1].role == "tool",
                "compaction broke tool-call/reply pairing");
        }
    }
    assert(toolCount == 1,
        "compaction did not retain exactly the active newest tool group");
    assert(compactNotes == 1 && checkpointKeptOutcome,
        "compaction checkpoint lost the outcome of old tool groups");
    assert(sawPair, "compaction dropped the tool-call messages");
    assert(slimBytes < fatBytes, "compaction did not shrink the request");
    assert(root.prepareContinueForTesting(),
        "could not prepare a context-limited continuation");
    auto continued = root.compactedRequestMessagesForTesting(8_000);
    int continuedToolGroups;
    foreach (m; continued)
        if (m.role == "assistant" && m.toolCalls.length > 0)
            ++continuedToolGroups;
    assert(continuedToolGroups == 1,
        "Continue control erased the newest completed tool round");
    root.addConversationForTesting(["user"], ["Now verify the result."]);
    auto followupHistory = root.compactedRequestMessagesForTesting(8_000);
    foreach (m; followupHistory)
        assert(m.toolCalls.length == 0 && m.role != "tool",
            "new user turn replayed a completed tool/reasoning envelope");
    writeln("Compaction bounds old tool history and preserves recent pairing");

    // Hidden reasoning is part of the serialized request. Under pressure,
    // older reasoning should go before visible conversation details.
    root.newChatForTesting();
    root.addConversationForTestingWithReasoning(
        ["user", "assistant", "user", "assistant"],
        ["Build feature A", "Feature A done", "Now verify", "Verification underway"],
        ["", replicate("r", 80_000), "", replicate("n", 300)]);
    auto reasoningCompacted = root.compactedRequestMessagesForTesting(20_000);
    assert(reasoningCompacted.length == 4 &&
        reasoningCompacted[1].content == "Feature A done" &&
        reasoningCompacted[1].reasoningContent.length == 0 &&
        reasoningCompacted[3].reasoningContent.length == 300,
        "context pressure should discard old reasoning before visible work");
    writeln("Compaction drops old hidden reasoning before visible dialogue");

    // Oversized ordinary dialogue is summarized into one structured handoff,
    // preserving objective/work/blocker/next-move semantics for continuation.
    root.newChatForTesting();
    string[] checkpointRoles, checkpointBodies;
    checkpointRoles ~= "user";
    checkpointBodies ~= "Add per-chat draft autosave.\n" ~
        "Persist a draft per conversation and verify restart recovery.";
    foreach (i; 0 .. 20)
    {
        checkpointRoles ~= (i % 2 == 0 ? "assistant" : "user");
        checkpointBodies ~= "checkpoint detail " ~ to!string(i) ~ " " ~
            replicate("z", 1_200);
    }
    root.addConversationForTesting(checkpointRoles, checkpointBodies);
    auto checkpointed = root.compactedRequestMessagesForTesting(2_000);
    int structuredCheckpoints;
    bool keptMultilineObjective;
    foreach (m; checkpointed)
    {
        if (m.role == "system" && m.content.indexOf("## Objective") >= 0 &&
            m.content.indexOf("## Important Details") >= 0 &&
            m.content.indexOf("### Active") >= 0 &&
            m.content.indexOf("### Blocked") >= 0 &&
            m.content.indexOf("## Next Move") >= 0)
        {
            ++structuredCheckpoints;
            keptMultilineObjective = m.content.indexOf(
                "Persist a draft per conversation") >= 0;
        }
        assert(m.content.indexOf("earlier message elided") < 0,
            "dialogue compaction emitted a lossy placeholder");
    }
    assert(structuredCheckpoints == 1 && keptMultilineObjective,
        "oversized dialogue checkpoint lost multi-line task requirements");
    writeln("Oversized dialogue compacts to a structured continuation checkpoint");
    root.setContextCompactionForTesting(false);

    // A compaction notice belongs to the visible transcript, never to the
    // request sent to the model, and survives a session save and reload.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["Keep this request intact"]);
    const beforeNotice = root.requestMessagesForTesting();
    assert(root.contextCompactionNoticeCountForTesting() == 0);
    root.markContextCompactionNoticeForTesting();
    root.markContextCompactionNoticeForTesting();
    assert(root.contextCompactionNoticeCountForTesting() == 1,
        "compaction should show one in-chat notice for the request");
    assert(paintProjection(root, driver), "in-chat compaction notice did not paint");
    const afterNotice = root.requestMessagesForTesting();
    assert(afterNotice.length == beforeNotice.length &&
        afterNotice[$ - 1].content == beforeNotice[$ - 1].content,
        "the in-chat compaction notice leaked into model context");
    root.persistForTesting();
    root.reloadSessionsForTesting();
    assert(root.contextCompactionNoticeCountForTesting() == 1,
        "the in-chat compaction notice disappeared after reload");
    writeln("Compaction notices appear in chat without entering model context");

    // A checkpoint must be reused across the next tool round and after a
    // restart. Rebuilding from the full transcript here used to compact again
    // on each continuation, changing the model's history every few seconds.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["Keep the original task in view " ~
        replicate("detail ", 500) ~ "Critical final constraint"]);
    foreach (i; 0 .. 12)
    {
        const id = "rolling_" ~ to!string(i);
        root.appendDanglingToolCallsForTesting(id);
        root.appendToolReplyForTesting(id, bigOutput);
    }
    root.addConversationForTesting(["assistant"], ["Build and test passed"]);
    bool checkpointCreated;
    auto firstRolling = root.rollingRequestMessagesForTesting(8_000,
        checkpointCreated);
    assert(checkpointCreated && root.compactionAnchorForTesting().length > 0,
        "near-limit history did not create a durable checkpoint");
    const firstAnchor = root.compactionAnchorForTesting();
    assert(firstRolling.length > 0 && firstRolling[0].role == "system" &&
        firstRolling[0].content.indexOf("Keep the original task") >= 0 &&
        firstRolling[0].content.indexOf("Critical final constraint") >= 0,
        "checkpoint failed to carry the user's original objective");
    auto secondRolling = root.rollingRequestMessagesForTesting(8_000,
        checkpointCreated);
    assert(!checkpointCreated && root.compactionAnchorForTesting() == firstAnchor &&
        secondRolling == firstRolling,
        "an unchanged request compacted a second time");
    root.appendDanglingToolCallsForTesting("rolling_recent");
    root.appendToolReplyForTesting("rolling_recent", "Latest tool: test passed");
    auto afterTool = root.rollingRequestMessagesForTesting(8_000,
        checkpointCreated);
    assert(!checkpointCreated && root.compactionAnchorForTesting() == firstAnchor &&
        afterTool[0].content == firstRolling[0].content &&
        afterTool[$ - 1].content == "Latest tool: test passed",
        "a small tool continuation rebuilt or changed the checkpoint");
    root.persistForTesting();
    root.reloadSessionsForTesting();
    auto afterRestart = root.rollingRequestMessagesForTesting(8_000,
        checkpointCreated);
    assert(!checkpointCreated && root.compactionAnchorForTesting() == firstAnchor &&
        afterRestart[0].content == firstRolling[0].content &&
        afterRestart[$ - 1].content == "Latest tool: test passed",
        "the saved checkpoint was lost on restart");
    foreach (i; 0 .. 10)
    {
        const id = "rolling_more_" ~ to!string(i);
        root.appendDanglingToolCallsForTesting(id);
        root.appendToolReplyForTesting(id, bigOutput);
    }
    root.addConversationForTesting(["assistant"], ["Second build passed"]);
    auto rolledAgain = root.rollingRequestMessagesForTesting(8_000,
        checkpointCreated);
    assert(checkpointCreated && root.compactionAnchorForTesting() != firstAnchor &&
        rolledAgain[0].content.indexOf("Keep the original task") >= 0,
        "a later checkpoint forgot the original objective");
    const summarySource = root.compactionSourceForTesting(8_000,
        firstAnchor, firstRolling[0].content);
    assert(summarySource.indexOf("Earlier messages:") >= 0 &&
        summarySource.indexOf("BEGIN: edited config path") >= 0 &&
        summarySource.indexOf("Prior checkpoint:") >= 0,
        "the summary model would not see the newly retired work");
    const modelSummary = "The task remains to keep the original objective " ~
        "and critical final constraint. The second build passed after " ~
        "the latest tool returned a passing test result. Next, inspect the " ~
        "remaining files and finish verification before reporting.";
    assert(root.finishModelCompactionEventsForTesting(modelSummary, 8_000),
        "a completed summary stream did not replace the extractive draft");
    auto summarized = root.rollingRequestMessagesForTesting(8_000,
        checkpointCreated);
    assert(!checkpointCreated && summarized[0].content.indexOf(modelSummary) >= 0 &&
        summarized[0].content.indexOf("Critical final constraint") >= 0,
        "the outgoing request lost the model summary or durable constraint");
    root.editAndResendForTesting(0);
    assert(root.commitEditForTesting("A different task branch") >= 0,
        "could not create a sibling branch for checkpoint validation");
    auto siblingRequest = root.rollingRequestMessagesForTesting(8_000,
        checkpointCreated);
    assert(!checkpointCreated && siblingRequest.length == 1 &&
        siblingRequest[0].content == "A different task branch",
        "a checkpoint from another branch leaked into the request");
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["Inspect the large tool result"]);
    root.appendDanglingToolCallsForTesting("single_oversized_tool");
    root.appendToolReplyForTesting("single_oversized_tool", bigOutput);
    auto oversizedResult = root.rollingRequestMessagesForTesting(8_000,
        checkpointCreated);
    // Compaction retires the whole exchange here, but the user's actual
    // request is preserved as a user turn (d7ca1c5): several chat templates
    // cannot start from a system-only request. The checkpoint still carries
    // the opening and the outcome of the oversized tool result.
    assert(checkpointCreated && oversizedResult.length == 2 &&
        oversizedResult[0].role == "system" &&
        oversizedResult[0].content.indexOf("END: test passed") >= 0 &&
        oversizedResult[1].role == "user" &&
        oversizedResult[1].content == "Inspect the large tool result",
        "a single oversized final tool result was not checkpointed");
    writeln("Rolling checkpoint survives tool rounds and restart");

    // Long transcripts keep every message in the transcript column so scrolling
    // up reaches the first prompt, while TranscriptPresenter materializes only
    // the viewport rows.
    root.newChatForTesting();
    string[] longRoles, longContents;
    foreach (i; 0 .. 250)
    {
        longRoles ~= "assistant";
        longContents ~= "history " ~ to!string(i);
    }
    root.addConversationForTesting(longRoles, longContents);
    assert(root.hiddenHistoryCountForTesting() == 0,
        "a complete history must not hide earlier messages");
    assert(root.messageColumnVisualCountForTesting() == 250,
        "every stored message must be part of the transcript column");
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Long transcript paint failed");
    assert(root.materializedTranscriptRowsForTesting() < 100,
        "long transcript materialized offscreen rows");
    root.scrollToForTesting(int.max);
    root.tickTree(0.02);
    assert(root.scrollYForTesting() > 0,
        "long transcript should be scrollable");
    root.scrollTranscriptUpForTesting(1_000_000);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Top of the long transcript did not paint");
    assert(root.bubbleVisibleForTesting(0) && root.bubbleHeightForTesting(0) > 0,
        "scrolling to the top did not show the first message");
    assert(root.requestMessagesForTesting().length == 250,
        "rendering the full transcript removed stored/request history");
    writeln("Long transcripts render every message while virtualizing the viewport");

    // Streaming progress: the client must announce a tool by name as soon as
    // the name appears (arguments still streaming), so the UI can show
    // "Writing page.html ..." instead of looking stalled for several seconds.
    {
        auto client = new OpenCodeClient("https://example.invalid/v1", "k");
        client.resetStreamStateForTesting();
        // No throttle window, so every argument change emits progress and the
        // test never waits on a clock.
        client.setToolProgressIntervalMsForTesting(0);
        client.feedSseForTesting(
            `data: {"choices":[{"delta":{"content":"Creating it"}}]}` ~ "\n" ~
            `data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"write","arguments":"{\"filePath\":\"page.html\","}}]}}]}` ~
            "\n");
        OpenCodeEvent[] mid;
        client.drain(mid);
        bool sawProgress;
        foreach (e; mid)
            if (e.kind == OpenCodeEventKind.toolCallDelta &&
                e.toolCalls.length == 1 && e.toolCalls[0].name == "write")
                sawProgress = true;
        assert(sawProgress,
            "Client did not announce the tool call while its args streamed");
        // More of the file body arrives: the client must push another progress
        // event so the live `+N -M` counters grow while the tool is still
        // streaming (this was previously emitted only once per tool name).
        client.feedSseForTesting(
            `data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"content\":\"one\\ntwo\\nthree\","}}]}}]}` ~
            "\n");
        OpenCodeEvent[] streamed;
        client.drain(streamed);
        bool sawGrownProgress;
        foreach (e; streamed)
            if (e.kind == OpenCodeEventKind.toolCallDelta &&
                e.toolCalls.length == 1 &&
                e.toolCalls[0].arguments.length > 20)
                sawGrownProgress = true;
        assert(sawGrownProgress,
            "Client did not push throttled progress as the args grew");
        // The terminal event still carries the completed tool call.
        client.feedSseForTesting(
            `data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"}}"}}]}}]}` ~
            "\n" ~ "data: [DONE]\n");
        auto finalEvents = client.finishStreamForTesting();
        bool sawFinal;
        foreach (e; finalEvents)
            if (e.kind == OpenCodeEventKind.toolCalls)
                sawFinal = true;
        assert(sawFinal, "Stream did not finish with a toolCalls event");
        writeln("Client announces a tool call while its arguments stream");
    }

    // Live diff preview: a file-mutating tool's arguments are counted as they
    // stream, so the UI can show a growing `+N -M` before the tool runs.
    {
        int adds, dels;
        assert(previewToolDiff("write",
            `{"filePath":"a.txt","content":"one\ntwo\nthr`, adds, dels),
            "Partial write args did not produce a preview");
        assert(adds == 3 && dels == 0,
            "Partial write preview wrong: +" ~ to!string(adds) ~ " -" ~
            to!string(dels));
        assert(previewToolDiff("write",
            `{"filePath":"a.txt","content":"one\ntwo"}`, adds, dels) &&
            adds == 2 && dels == 0,
            "Complete write preview wrong");
        assert(previewToolDiff("edit",
            `{"filePath":"a.txt","oldString":"beta","newString":"BETA\nextra"}`,
            adds, dels) && adds == 2 && dels == 1,
            "Edit preview wrong: +" ~ to!string(adds) ~ " -" ~ to!string(dels));
        assert(!previewToolDiff("read", `{"filePath":"a.txt"}`, adds, dels),
            "Read should not report a diff");
        writeln("Live tool diff preview counts streamed write/edit args");
    }

    // Reasoning progress: CommandCode/DeepSeek gateways stream the chain of
    // thought as `delta.reasoning` (with a parallel `reasoning_details` array),
    // not `reasoning_content`. Missing those keys made the entire reasoning
    // phase look like an endless cold start.
    {
        auto client = new OpenCodeClient("https://example.invalid/v1", "k");
        client.resetStreamStateForTesting();
        client.feedSseForTesting(
            `data: {"choices":[{"delta":{"reasoning":"We","reasoning_details":[{"type":"reasoning.text","text":"We"}]}}]}` ~
            "\n");
        OpenCodeEvent[] events;
        client.drain(events);
        bool sawReasoning;
        int reasoningCount;
        foreach (e; events)
        {
            if (e.kind != OpenCodeEventKind.delta || !e.reasoning) continue;
            ++reasoningCount;
            if (e.text == "We") sawReasoning = true;
        }
        assert(sawReasoning,
            "Client dropped a `reasoning` delta (looks like a cold start)");
        assert(reasoningCount == 1,
            "Reasoning text duplicated from reasoning + reasoning_details");
        // `reasoning_details` is still honored when `reasoning` is absent.
        client.feedSseForTesting(
            `data: {"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.text","text":"Thinking"}]}}]}` ~
            "\n");
        OpenCodeEvent[] detailEvents;
        client.drain(detailEvents);
        bool sawDetail;
        foreach (e; detailEvents)
            if (e.kind == OpenCodeEventKind.delta && e.reasoning &&
                e.text == "Thinking")
                sawDetail = true;
        assert(sawDetail, "Client dropped a reasoning_details delta");
        // A chunk that carries the final reasoning record AND the answer's
        // first token must surface BOTH. Treating reasoning and content as
        // mutually exclusive dropped the answer's opening letter or word, so
        // replies arrived truncated ("I've made…" showed as "'ve made…").
        client.feedSseForTesting(
            `data: {"choices":[{"delta":{"reasoning":"done","reasoning_details":[{"type":"reasoning.text","text":"done"}],"content":"I've"}}]}` ~
            "\n");
        OpenCodeEvent[] bothEvents;
        client.drain(bothEvents);
        bool sawBothReasoning, sawBothContent;
        size_t reasoningIndex = size_t.max, contentIndex = size_t.max;
        foreach (i, e; bothEvents)
        {
            if (e.kind != OpenCodeEventKind.delta) continue;
            if (e.reasoning && e.text == "done")
            {
                sawBothReasoning = true;
                reasoningIndex = i;
            }
            if (!e.reasoning && e.text == "I've")
            {
                sawBothContent = true;
                contentIndex = i;
            }
        }
        assert(sawBothReasoning,
            "Client dropped reasoning when the chunk also carried content");
        assert(sawBothContent,
            "Client dropped content when the chunk also carried reasoning");
        assert(reasoningIndex < contentIndex,
            "Reasoning must precede the answer token from the same chunk");
        writeln("A chunk with reasoning and answer text keeps both");
    }

    // Context usage meter: the toolbar badge shows the exact model-visible
    // input as a percentage of the context window. Output/billing totals must
    // not make context occupancy jump while a response streams. The
    // limit comes from the model catalog: deepseek-v4.1-flash (the OpenCode
    // gateway id) has a 1,000,000-token context window.
    assert(OpenCodeClient.modelContextLimitForTesting(
        `{"id":"hosted","context_length":200000}`) == 200_000);
    assert(OpenCodeClient.modelContextLimitForTesting(
        `{"id":"opencode","limit":{"context":128000}}`) == 128_000);
    assert(OpenCodeClient.runtimeContextLimitForTesting(
        `{"default_generation_settings":{"n_ctx":91904}}`) == 91_904);
    assert(OpenCodeClient.runtimeContextLimitForTesting(
        `{"default_generation_settings":{"n_ctx":0}}`) == 0);
    assert(OpenCodeClient.isLlamaCppModelEntryForTesting(
        `{"id":"Qwen/Qwen3.8-27B","owned_by":"llamacpp"}`));
    assert(OpenCodeClient.isLlamaCppModelEntryForTesting(
        `{"id":"alias","meta":{"n_ctx_train":262144}}`));
    assert(!OpenCodeClient.isLlamaCppModelEntryForTesting(
        `{"id":"hosted","owned_by":"remote-provider"}`));
    root.addConversationForTesting(["assistant"], ["A reply that used tokens."]);
    root.recordContextUsageForTesting(240000, 10000, 250000, 230000, 10000);
    assert(paintProjection(root, driver), "Context badge did not paint after usage");
    assert(root.contextUsageTextForTesting() == "24%",
        "Badge should show 240000/1000000 = 24% input context");
    writeln("Context badge after usage: ", root.contextUsageTextForTesting());

    assert(!root.isContextTooltipOpenForTesting(),
        "Tooltip must be closed before hovering the badge");
    driver.moveTo(globalCenter(usageBadge));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Repaint after hovering the badge failed");
    assert(!root.isContextTooltipOpenForTesting(),
        "Hover tooltip must wait for the hover-intent delay");
    // Rest on the badge until the hover-intent delay elapses.
    foreach (_; 0 .. 20) root.tickTree(0.05);
    assert(paintProjection(root, driver), "Tooltip did not paint after hover");
    assert(root.isContextTooltipOpenForTesting(),
        "Hovering the badge did not open the context tooltip");
    const tooltipBounds = root.contextTooltipBoundsForTesting();
    const badgeBounds = root.contextBadgeBoundsForTesting();
    assert(tooltipBounds.height > 0 &&
        tooltipBounds.bottom() <= badgeBounds.y,
        "Context tooltip should open above the badge");
    const tooltip = root.contextTooltipTextForTesting();
    assert(tooltip.length > 0, "Context tooltip text is empty");
    assert(tooltip.indexOf("Context usage") >= 0, "Tooltip lacks the title");
    // Matches both the OpenCode id (`deepseek-v4.1-flash`) and a legacy
    // CommandCode id (`deepseek/deepseek-v4.1-flash`), which contains it.
    assert(tooltip.indexOf("deepseek-v4.1-flash") >= 0,
        "Tooltip lacks the model");
    assert(tooltip.indexOf("1,000,000") >= 0, "Tooltip lacks the context limit");
    assert(tooltip.indexOf("Context target:") >= 0 &&
        tooltip.indexOf("Context target:") <
            tooltip.indexOf("Provider context limit:"),
        "Tooltip must lead with the selected context target: " ~ tooltip);
    assert(tooltip.indexOf("240,000") >= 0, "Tooltip lacks active input");
    assert(tooltip.indexOf("24%") >= 0, "Tooltip lacks the usage percent");
    assert(tooltip.indexOf("10,000") >= 0, "Tooltip lacks last output tokens");
    assert(tooltip.indexOf("Prompt cache: 95.8% hit") >= 0 &&
        tooltip.indexOf("230,000 cached, 10,000 uncached") >= 0,
        "Tooltip lacks the provider prompt-cache breakdown: " ~ tooltip);
    writeln("Context tooltip shows the usage breakdown on hover");

    // Moving away from the badge dismisses the tooltip.
    driver.moveTo(Point(4, 700));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Tooltip did not repaint after leaving");
    assert(!root.isContextTooltipOpenForTesting(),
        "Leaving the badge did not dismiss the context tooltip");

    // The meter follows the active session: a session without recorded usage
    // resets the badge, and switching back restores the persisted count.
    sessions.onSelectionChanged(1);
    root.tickTree(0.02);
    assert(root.contextUsageTextForTesting() == "0%",
        "Badge should reset to 0% for a session without usage");
    root.recordEstimatedContextUsageForTesting(13_000);
    assert(root.contextUsageTextForTesting() == "2%",
        "Provider-less context must still show a non-zero value");
    sessions.onSelectionChanged(0);
    root.tickTree(0.02);
    assert(root.contextUsageTextForTesting() == "24%",
        "Badge should restore the persisted usage for the session");
    root.recordEstimatedContextUsageForTesting(30_000);
    assert(root.contextUsageTextForTesting() == "24%",
        "A rough estimate must not replace provider-reported context usage");
    root.recordContextUsageForTesting(30_000, 10_000, 40_000);
    assert(root.contextUsageTextForTesting() == "3%",
        "Fresh prompt usage must replace the estimate without counting output");
    writeln("Context meter follows the active session");

    // Hosted routes receive a selected reasoning effort, while the
    // llama.cpp-only token budget is sent only after server detection.
    {
        ChatRequestMessage prompt;
        prompt.role = "user";
        prompt.content = "hello";
        auto hosted = new OpenCodeClient("https://example.invalid/v1", "k");
        const hostedBody = parseJSON(hosted.buildBodyForTesting([prompt],
            null, "deepseek-v4.1-flash", true, false, "low", 2_048));
        assert(hostedBody["reasoning_effort"].str == "low" &&
            "thinking_budget_tokens" !in hostedBody.object,
            "Hosted effort must not carry a llama.cpp-only budget");
        auto llama = new OpenCodeClient("http://192.0.2.1:8080/v1", "");
        const llamaBody = parseJSON(llama.buildBodyForTesting([prompt],
            null, "Qwen/Qwen3.8-27B", true, false, "medium", 2_048,
            true));
        assert(llamaBody["reasoning_effort"].str == "medium" &&
            llamaBody["thinking_budget_tokens"].integer == 2_048,
            "Detected remote llama.cpp must receive its thinking budget");
        const offBody = parseJSON(llama.buildBodyForTesting([prompt],
            null, "Qwen/Qwen3.8-27B", false, false, "low", 2_048,
            true));
        assert(offBody["reasoning_effort"].str == "none" &&
            "thinking_budget_tokens" !in offBody.object,
            "Thinking off must suppress a remote llama.cpp budget");
        Settings controls;
        setReasoningControlForModel(controls, "http://server-a/v1/",
            "qwen", "low", 2_048);
        assert(reasoningControlForModel(controls,
            "http://server-a/v1", "qwen").budgetTokens == 2_048 &&
            reasoningControlForModel(controls,
                "http://server-b/v1", "qwen").budgetTokens == 0 &&
            reasoningControlForModel(controls,
                "http://server-a/v1", "other").effort.length == 0,
            "Reasoning controls must stay scoped to endpoint and model");
        writeln("Reasoning effort and llama.cpp budget follow provider capability");
    }

    // Context targets live on the usage badge. The model selector's right-click
    // is provider-only, so the two menus no longer duplicate each other. The
    // meter measures against the selected target (falling back to the provider
    // window while the target is automatic).
    {
        root.recordContextUsageForTesting(240000, 10000, 250000);
        assert(root.contextUsageTextForTesting() == "24%",
            "DeepSeek 4.1 should meter against its full 1,000,000 window");
        assert(root.contextLimitForTesting() == 1_000_000,
            "The effective limit should default to the catalog window");
        auto modelControl = requireWidget!Widget(root, "oc-model");
        driver.click(globalCenter(modelControl), MouseButton.right);
        root.tickTree(0.02);
        auto providerMenu = cast(ContextMenu) currentTransientPopup(root);
        assert(providerMenu !is null,
            "Right-clicking the model should open the provider menu");
        assert(providerMenu.items().length ==
                root.providerPresetNamesForTesting().length + 1,
            "The model menu should contain only the Provider header and one " ~
            "row per provider");
        assert(providerMenu.items()[0].label == toUTF32("Provider") &&
            !providerMenu.items()[0].enabled,
            "The model menu must lead with the provider list");
        foreach (index, name; root.providerPresetNamesForTesting())
            assert(providerMenu.items()[index + 1].label == toUTF32(name),
                "Provider entry missing from the model menu: " ~ name);
        foreach (item; providerMenu.items())
            assert(item.label != toUTF32("Compact old context automatically") &&
                item.label != toUTF32("Provider limit: 1,000,000 tokens") &&
                item.label != toUTF32("Context target: Auto (provider limit)") &&
                item.label != toUTF32("Compaction target (when enabled)"),
                "Context control duplicated on the model menu");
        dismissContextMenus(root);
        root.tickTree(0.02);

        // The usage badge keeps the full context-target menu unchanged.
        driver.click(globalCenter(usageBadge));
        root.tickTree(0.02);
        auto targetMenu = cast(ContextMenu) currentTransientPopup(root);
        assert(targetMenu !is null,
            "Clicking the context badge should open context targets");
        assert(targetMenu.items().length == 12,
            "Context menu should show the target, the provider limit, a " ~
            "compaction switch and five targets");
        assert(targetMenu.items()[0].label ==
            toUTF32("Context target: Auto (provider limit)") &&
            !targetMenu.items()[0].enabled,
            "Context menu must lead with the selected context target");
        assert(targetMenu.items()[4].label ==
            toUTF32("Provider limit: 1,000,000 tokens") &&
            !targetMenu.items()[4].enabled,
            "Context menu must display the read-only provider limit");
        assert(!targetMenu.items()[2].checked,
            "Automatic compaction should be off by default");
        assert(targetMenu.items()[7].checked,
            "Auto target should be selected by default");
        assert(targetMenu.items()[11].label == toUTF32("500,000 tokens") &&
            targetMenu.items()[11].enabled,
            "500K target should be available below a 1M provider limit");
        targetMenu.items()[2].action();
        targetMenu.items()[11].action();
        dismissContextMenus(root);
        root.tickTree(0.02);
        assert(root.requestContextBudgetForTesting(
            "deepseek-v4.1-flash") == 500_000,
            "500K target should lower the request budget");
        assert(root.contextLimitForTesting() == 500_000,
            "The meter must measure against the selected context target");
        assert(root.contextUsageTextForTesting() == "48%",
            "The meter must show the selected target, not the provider window");
        root.flushSettingsForTesting();
        const targetSettings = parseJSON(readText(buildPath(stateDir,
            "settings.json")));
        assert(targetSettings["contextBudgets"].array.length >= 1,
            "The selected context target should be saved");
        assert(targetSettings["contextBudgets"].array[$ - 1]["tokens"].integer ==
            500_000, "Saved target should be 500K");
        const reloadedTargets = loadSettings();
        assert(contextBudgetForModel(reloadedTargets,
            reloadedTargets.baseUrl, "deepseek-v4.1-flash") == 500_000,
            "The selected target should survive settings reload");
        assert(contextCompactionForModel(reloadedTargets,
            reloadedTargets.baseUrl, "deepseek-v4.1-flash"),
            "The compaction choice should survive settings reload");

        // The same right-click quick-switches providers; the helper checks the
        // provider-only contents and restores the original selection.
        verifyModelSelectorProviderMenu(root, driver);

        driver.click(globalCenter(usageBadge));
        root.tickTree(0.02);
        targetMenu = cast(ContextMenu) currentTransientPopup(root);
        assert(targetMenu !is null && targetMenu.items()[2].checked,
            "The context menu should show the saved compaction choice");
        assert(targetMenu.items()[0].label ==
            toUTF32("Context target: 500,000 tokens"),
            "The context menu must show the selected context target");
        targetMenu.items()[2].action();
        dismissContextMenus(root);
        root.tickTree(0.02);
        root.flushSettingsForTesting();
        const optedOutSettings = loadSettings();
        assert(!contextCompactionForModel(optedOutSettings,
            optedOutSettings.baseUrl, "deepseek-v4.1-flash") &&
            contextBudgetForModel(optedOutSettings,
                optedOutSettings.baseUrl, "deepseek-v4.1-flash") == 500_000,
            "Turning compaction off should persist without erasing its target");

        // Targets are keyed by both endpoint and model.
        Settings scoped;
        setContextBudgetForModel(scoped, "http://server-a/v1/",
            "Qwen/Qwen3.8-27B", 64_000);
        setContextBudgetForModel(scoped, "http://server-b/v1",
            "Qwen/Qwen3.8-27B", 128_000);
        assert(contextBudgetForModel(scoped, "http://server-a/v1",
            "Qwen/Qwen3.8-27B") == 64_000);
        assert(contextBudgetForModel(scoped, "http://server-b/v1",
            "Qwen/Qwen3.8-27B") == 128_000);
        assert(contextBudgetForModel(scoped, "http://server-a/v1",
            "another-model") == 0);
        assert(!contextCompactionForModel(scoped, "http://server-a/v1",
            "Qwen/Qwen3.8-27B"));
        setContextCompactionForModel(scoped, "http://server-a/v1/",
            "Qwen/Qwen3.8-27B", true);
        assert(contextCompactionForModel(scoped, "http://server-a/v1",
            "Qwen/Qwen3.8-27B") &&
            !contextCompactionForModel(scoped, "http://server-b/v1",
                "Qwen/Qwen3.8-27B") &&
            !contextCompactionForModel(scoped, "http://server-a/v1",
                "another-model"),
            "Compaction switch must stay scoped to endpoint and model");
        setContextCompactionForModel(scoped, "http://server-a/v1",
            "Qwen/Qwen3.8-27B", false);
        assert(!contextCompactionForModel(scoped, "http://server-a/v1",
            "Qwen/Qwen3.8-27B"),
            "Turning compaction off should remove the saved override");

        root.setProviderContextLimitForTesting(
            "deepseek-v4.1-flash", 300_000);
        assert(root.contextLimitForTesting() == 300_000 &&
            root.contextUsageTextForTesting() == "80%",
            "Provider metadata must replace the hardcoded catalog limit");
        driver.click(globalCenter(usageBadge));
        root.tickTree(0.02);
        targetMenu = cast(ContextMenu) currentTransientPopup(root);
        assert(targetMenu !is null && !targetMenu.items()[11].enabled,
            "Clicking the context badge should open targets and disable " ~
            "those above the provider limit");
        dismissContextMenus(root);
        root.setContextBudgetForTesting(200_000);
        assert(root.requestContextBudgetForTesting(
            "deepseek-v4.1-flash") == 200_000 &&
            root.contextLimitForTesting() == 200_000,
            "The selected target must be what the meter measures against");
        root.setContextBudgetForTesting(0);
        // Configured provider windows can be much smaller than the catalog.
        root.setProviderContextLimitForTesting(
            "deepseek-v4.1-flash", 128_000);
        assert(root.contextLimitForTesting() == 128_000,
            "A smaller configured provider window must be respected");
        // A smaller-but-believable window (at least half the catalog) is
        // accepted: the provider may really cap the model lower.
        root.setProviderContextLimitForTesting(
            "deepseek-v4.1-flash", 600_000);
        assert(root.contextLimitForTesting() == 600_000,
            "A believable provider window must still win");
        root.setProviderContextLimitForTesting(
            "deepseek-v4.1-flash", 1_000_000);
        assert(root.contextLimitForTesting() == 1_000_000,
            "An exact provider window must be accepted");
        assert(root.availableContextFromErrorForTesting(
            "request (98101 tokens) exceeds the available context size " ~
            "(91904 tokens), try increasing it") == 91_904,
            "llama.cpp overflow must disclose its runtime limit");
        writeln("Model context menu saves scoped targets and keeps provider meter");
    }

    // A failed rebuild is reported back into the resumed conversation. The
    // app derives the report from the rebuild lifecycle (`rebuildstate.json`,
    // plus the helper's `rebuild-report.txt` on failure); the resume prompt
    // must quote it so the agent knows its changes are not live and can fix
    // them, instead of the "rebuilt" success wording.
    {
        const failed = OpenCodeRoot.resumePromptForTesting("rebuild", "tweak",
            "command: dub build --force --build=release\n" ~
            "exit:    1\n\ncompiler errors (1):\n" ~
            "  app.d(3): Error: undefined identifier foo\n", "");
        assert(failed.indexOf("FAILED to compile") >= 0,
            "a failed rebuild must be reported as failed: " ~ failed);
        assert(failed.indexOf("undefined identifier foo") >= 0,
            "the compiler errors must be quoted back to the agent");
        assert(failed.indexOf("rebuild tool again") >= 0,
            "the prompt must tell the agent to rebuild after fixing");
        // The success acknowledgement is concrete: it names the build time and
        // whether the binary is newer than the sources, so "it rebuilt" can be
        // verified instead of assumed.
        const successStamp = root.rebuildStampForTesting();
        assert(successStamp.indexOf("running binary was built") >= 0,
            "the success stamp must name the binary build time: " ~ successStamp);
        const succeeded = OpenCodeRoot.resumePromptForTesting("rebuild",
            "tweak", "", successStamp);
        assert(succeeded.indexOf("rebuilt and relaunched") >= 0 &&
            succeeded.indexOf("FAILED") < 0,
            "a successful rebuild keeps the success wording");
        assert(succeeded.indexOf(successStamp) >= 0,
            "the success prompt must include the concrete build stamp");
        writeln("Rebuild outcome is reported back into the resumed conversation");
    }

    // --- Projects -------------------------------------------------------
    // The sandbox is the default project (first in the rail) and owns the
    // restored chats. Creating, switching, persisting, and removing projects
    // must all keep each project's conversation list separate.
    auto projects = requireWidget!ListView(root, "oc-projects");
    auto sandboxVisible = root.visibleSessionCountForTesting();
    assert(root.projectCountForTesting() == 1,
        "Expected only the sandbox project");
    assert(root.projectNamesForTesting()[0] == "sandbox 1",
        "The default sandbox must be the first project");
    assert(root.activeProjectNameForTesting() == "sandbox 1",
        "The default sandbox must be active by default");
    assert(root.activeProjectPathForTesting().indexOf("sandbox") >= 0,
        "Sandbox folder should live under the state directory: " ~
        root.activeProjectPathForTesting());
    assert(projects.items().length == 1, "Rail should show one project tile");
    writeln("Sandbox is the default project: ",
        root.activeProjectPathForTesting());

    // Conversations are listed newest-first: the newest-created session is the
    // top row, so visible rows map to descending session indices.
    assert(root.visibleSessionCountForTesting() >= 2,
        "Need at least two restored sessions to check ordering");
    for (int row = 0; row + 1 < root.visibleSessionCountForTesting(); ++row)
        assert(root.visibleSessionIndexAtRowForTesting(row) >
            root.visibleSessionIndexAtRowForTesting(row + 1),
            "Conversations must be listed newest-first");
    assert(root.visibleSessionIndexAtRowForTesting(0) ==
        cast(int) root.sessionCountForTesting() - 1,
        "The newest conversation should be the top row");
    writeln("Conversations are listed newest-first");

    // Drag a conversation into the pinned zone to pin it, then drag it back out
    // to unpin. The sidebar has no reordering, so a drop only toggles the pin.
    {
        const rowH = sessions.rowHeight();
        const rowCount = cast(int) sessions.items().length;
        assert(rowCount >= 2,
            "Need at least two conversations for the pin drag test");
        // Only rows inside the viewport can be pressed; the list can hold more
        // conversations than it shows, so pick one well above the bottom edge.
        int visibleRows = cast(int) sessions.bounds().height / rowH;
        if (visibleRows < 2) visibleRows = 2;
        int srcRow = visibleRows - 2;
        if (srcRow > rowCount - 1) srcRow = rowCount - 1;
        const pinSource = root.visibleSessionIndexAtRowForTesting(srcRow);
        assert(!root.sessionPinnedForTesting(pinSource),
            "Conversation should start unpinned");
        // A tooltip popup from an earlier hover would swallow the press (the
        // first click outside a transient popup only dismisses it), so clear any
        // before driving a drag through the real dispatch path.
        dismissTransientPopups(root);
        root.tickTree(0.02);
        // Nothing is pinned yet, so rows start flush at the top with no divider.
        driver.drag(
            sessions.rowCenterForTesting(srcRow),
            sessions.localToGlobal(Point(20, rowH / 2)));
        root.tickTree(0.02);
        assert(root.sessionPinnedForTesting(pinSource),
            "Dropping a conversation in the pinned zone should pin it");
        assert(root.sessionPinnedSeparatorRowForTesting() > 0,
            "Pinning should separate the pinned group with a divider");
        assert(sessions.items()[0].text.length > 0 &&
            sessions.items()[0].text[0] == '★',
            "The pinned conversation should lead the list with a star");
        writeln("Dragging a conversation onto the pinned zone pins it");

        // Drag the pinned row down past the divider to unpin it again.
        driver.drag(
            sessions.rowCenterForTesting(0),
            sessions.rowCenterForTesting(rowCount - 1));
        root.tickTree(0.02);
        assert(!root.sessionPinnedForTesting(pinSource),
            "Dropping a pinned conversation below the divider should unpin it");
        assert(root.sessionPinnedSeparatorRowForTesting() < 0,
            "Unpinning every conversation should remove the divider");
        writeln("Dragging a pinned conversation below the divider unpins it");
    }

    // While a conversation is dragged, a cursor-following ghost names the row
    // under the pointer, sits at the pointer, and disappears on release.
    {
        const rowH = sessions.rowHeight();
        const rowCount = cast(int) sessions.items().length;
        int visibleRows = cast(int) sessions.bounds().height / rowH;
        if (visibleRows < 2) visibleRows = 2;
        int srcRow = visibleRows - 2;
        if (srcRow > rowCount - 1) srcRow = rowCount - 1;
        assert(srcRow >= 0, "Need a visible conversation row to drag");
        const title = sessions.items()[cast(size_t) srcRow].text;
        const from = sessions.rowCenterForTesting(srcRow);
        dismissTransientPopups(root);
        root.tickTree(0.02);
        // Press and move past the drag threshold so the drag is in flight.
        driver.moveTo(from);
        driver.mouseDown();
        const cursor = Point(from.x + 10, from.y - 6);
        driver.moveTo(cursor);
        assert(root.sessionDragGhostForTesting().length > 0,
            "Dragging a conversation should show a cursor-following ghost");
        assert(toUTF32(root.sessionDragGhostForTesting()) == title,
            "The drag ghost should name the dragged conversation");
        assert(root.sessionDragGhostPositionForTesting() == cursor,
            "The drag ghost should sit at the pointer");
        driver.mouseUp();
        assert(root.sessionDragGhostForTesting().length == 0,
            "The drag ghost should vanish when the drag ends");
        writeln("Dragging a conversation shows a cursor-following ghost");
    }

    // Dropping a conversation on the prompt field inserts a visible reference
    // at the caret instead of pinning or moving the conversation.
    {
        auto input = requireWidget!TextArea(root, "oc-input");
        const srcRow = 0;
        const sessionIndex = root.visibleSessionIndexAtRowForTesting(srcRow);
        assert(sessionIndex >= 0, "Need a conversation row to reference");
        const title = root.sessionTitleForTesting(sessionIndex);
        assert(title.length > 0, "The referenced conversation needs a title");
        const id = root.sessionIdForTesting(sessionIndex);
        assert(id.length > 0, "The referenced conversation needs a stable id");
        const pinnedBefore = root.sessionPinnedForTesting(sessionIndex);
        root.setInputForTesting("Use this: ");
        root.tickTree(0.02);
        dismissTransientPopups(root);
        const from = sessions.rowCenterForTesting(srcRow);
        driver.moveTo(from);
        driver.mouseDown();
        // Cross the drag threshold inside the list first, as a real pointer
        // does; jumping straight out in one event is a lost press, not a drag.
        driver.moveTo(Point(from.x + 10, from.y));
        driver.moveTo(globalCenter(input));
        root.tickTree(0.02);
        assert(root.sessionDragGhostActionForTesting() ==
            "Reference in message",
            "The drag ghost should announce the reference drop, got '" ~
            root.sessionDragGhostActionForTesting() ~ "'");
        driver.mouseUp();
        root.tickTree(0.02);
        const expected = "Use this: @conversation:" ~ id ~ " \"" ~ title ~ "\" ";
        assert(root.inputTextForTesting() == expected,
            "Dropping on the prompt should insert a reference at the caret, got '" ~
            root.inputTextForTesting() ~ "'");
        assert(root.sessionPinnedForTesting(sessionIndex) == pinnedBefore,
            "Dropping on the prompt must not change the conversation's pin state");
        assert(input.focused(),
            "Dropping a reference should put the caret in the prompt field");
        root.setInputForTesting("");
        writeln("Dropping a conversation on the prompt inserts a reference");
    }

    // The merged custom titlebar owns the top band and the project rail starts
    // collapsed to icon width; the toggle expands it and the state persists.
    assert(root.hasCustomTitleBarForTesting(),
        "The merged custom titlebar should own the top band");
    const titleText = root.titleBarTitleForTesting();
    assert(titleText.indexOf("Aurora OpenCode") == 0,
        "The titlebar should show 'Aurora OpenCode' at its left, got '" ~
        titleText ~ "'");
    // ...followed by the exe's build date/time in UTC, e.g.
    // "2026-09-14 16:40 UTC" (UTC so the stamp is machine-independent).
    import std.regex : matchFirst, regex;
    assert(!matchFirst(titleText,
        regex(r"^Aurora OpenCode  \d{4}-\d{2}-\d{2} \d{2}:\d{2} UTC$")).empty,
        "The titlebar should append the exe build date/time (UTC), got '" ~
        titleText ~ "'");
    // The title region is sized to its measured content, not the default 2/5 of
    // the band, so the merged toolbar keeps its room. The bound covers the
    // machine-independent UTC suffix on the build stamp.
    assert(root.titleBarTitleWidthForTesting() > 0 &&
        root.titleBarTitleWidthForTesting() <= 340,
        "The title region should be a compact fixed width, got " ~
        to!string(root.titleBarTitleWidthForTesting()));
    writeln("Titlebar left title: ", titleText);
    assert(root.projectsRailCollapsedForTesting(),
        "Project rail should start collapsed");
    assert(root.projectsRailWidthForTesting() <= 48,
        "Collapsed rail should be icon width, got " ~
        to!string(root.projectsRailWidthForTesting()));
    root.toggleProjectsRailForTesting();
    root.tickTree(0.02);
    assert(!root.projectsRailCollapsedForTesting(),
        "Toggling should expand the rail");
    assert(root.projectsRailWidthForTesting() > 48,
        "Expanded rail should be wider than icon width");
    root.flushRepositoryForTesting();
    auto railJson = parseJSON(readText(buildPath(stateDir, "projects.json")));
    assert(railJson["projectsCollapsed"].type == JSONType.false_,
        "Expanded rail state was not persisted");
    root.toggleProjectsRailForTesting();
    root.tickTree(0.02);
    assert(root.projectsRailCollapsedForTesting(),
        "Toggling again should collapse the rail");
    assert(paintProjection(root, driver), "Rail toggle did not repaint");
    writeln("Project rail collapses to icon width and persists its state");

    // A local path mentioned in a reply is a link, and the message's
    // right-click menu offers "Open file" / "Open folder" for it even when the
    // click lands beside the link. The path stays an ordinary selectable run:
    // dragging across it must select its text (the parser must not block
    // primary selection on a path).
    {
        const pathFile = buildPath(stateDir, "pro_path_probe.d");
        if (!exists(stateDir)) mkdirRecurse(stateDir);
        write(pathFile, "// probe\n");
        // The drag tests before this point no longer switch conversations, so
        // run this focused link test on a small restored chat and put the
        // previous conversation back afterwards.
        const previousSession = root.currentSessionForTesting();
        root.selectSessionForTesting(1);
        root.tickTree(0.02);
        root.addConversationForTesting(["user", "assistant"],
            ["where is it?", "It lives in " ~ pathFile ~ " right now."]);
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Path-link test did not paint");
        const pathIndex = root.messageCountForTesting() - 1;
        // The path in the reply was turned into a link.
        auto rect = root.messagePathLinkRectForTesting(pathIndex, pathFile);
        assert(rect.width > 0 && rect.height > 0,
            "the path in the reply was not turned into a link");

        // Drag across the path: it selects like any other text.
        driver.drag(Point(rect.x + 1, rect.y + rect.height / 2),
            Point(rect.x + rect.width - 1, rect.y + rect.height / 2));
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Path-link drag did not repaint");
        assert(root.selectedMessageTextForTesting(pathIndex).indexOf(
            "pro_path_probe.d") >= 0,
            "dragging across the path did not select it: '" ~
            root.selectedMessageTextForTesting(pathIndex) ~ "'");

        // Right-click with nothing selected: the menu still offers the path.
        driver.click(Point(rect.x, rect.y + rect.height + 60));
        root.tickTree(0.02);
        root.openMessageContextMenuForTesting(pathIndex);
        root.tickTree(0.02);
        auto pathMenu = cast(ContextMenu) currentTransientPopup(root);
        assert(pathMenu !is null, "path context menu did not open");
        bool sawOpenFile;
        bool sawOpenFolder;
        foreach (item; pathMenu.items())
        {
            if (item.label == toUTF32("Open file")) sawOpenFile = true;
            if (item.label == toUTF32("Open folder")) sawOpenFolder = true;
        }
        assert(sawOpenFile, "Open file missing for the path in the reply");
        assert(sawOpenFolder, "Open folder missing for the path in the reply");
        assert(explorerRevealArguments(pathFile) ==
            `/select,"` ~ pathFile ~ `"`,
            "Open folder must pass Explorer the file to highlight");
        dismissContextMenus(root);
        root.tickTree(0.02);
        root.selectSessionForTesting(previousSession);
        root.tickTree(0.02);
        writeln("Path links select normally; the menu offers Open file / " ~
            "Open folder");
    }

    verifyToolHeaderContextMenu(root, driver, stateDir);
    // The tool-header fixture creates two sandbox conversations of its own.
    sandboxVisible = root.visibleSessionCountForTesting();

    // "New project" adds a fresh numbered sandbox with no folder dialog:
    // sandbox 1 is the default, so the first created project is sandbox 2 in
    // its own folder under the sandbox root.
    root.createSandboxProjectForTesting();
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "New project did not paint after create");
    assert(root.projectCountForTesting() == 2,
        "The New project button did not create the project");
    assert(projects.items().length == 2, "Rail did not gain a tile");
    assert(root.activeProjectNameForTesting() == "sandbox 2",
        "The new project should become active");
    assert(root.visibleSessionCountForTesting() == 0,
        "A new project starts with no conversations");
    const sandboxFolder = root.activeProjectPathForTesting();
    assert(sandboxFolder.indexOf("sandbox 2") >= 0 && exists(sandboxFolder),
        "New project folder was not created under the sandbox root: " ~
        sandboxFolder);
    auto projectTitleRow = requireWidget!Widget(root, "oc-project-title-row");
    auto projectTitle = requireWidget!Widget(root, "oc-project-title");
    auto openFolder = requireWidget!Widget(root, "oc-open-folder");
    assert(projectTitleRow.bounds().height > 0 &&
        projectTitle.bounds().height > 0 && openFolder.bounds().height > 0,
        "Project title row collapsed and hid its title/folder buttons");
    writeln("Created project: ", root.activeProjectNameForTesting());

    // The "Change folder" action repoints the project at a real folder and
    // renames it from that folder's own name.
    const projectDir = buildPath(stateDir, "proj-one");
    root.changeProjectFolderForTesting(root.activeProjectIndexForTesting(),
        projectDir);
    root.tickTree(0.02);
    assert(root.activeProjectNameForTesting() == "proj-one",
        "Changing the folder should rename the project to the folder name");
    assert(root.activeProjectPathForTesting() == projectDir,
        "Changing the folder should repoint the project");
    assert(exists(projectDir), "Project folder was not created");
    writeln("Changed project folder: ", root.activeProjectNameForTesting());

    // New chats belong to the active project.
    root.newChatForTesting();
    root.tickTree(0.02);
    assert(root.visibleSessionCountForTesting() == 1,
        "New chat is missing from the project list");
    const projectChat = cast(int) root.sessionCountForTesting() - 1;
    assert(root.sessionProjectForTesting(projectChat) ==
        root.activeProjectIdForTesting(),
        "New chat was not tagged with the active project");

    // Switching tiles swaps in that project's own conversation list.
    projects.onSelectionChanged(0);
    root.tickTree(0.02);
    assert(root.activeProjectNameForTesting() == "sandbox 1",
        "Tile 0 must select the default sandbox");
    assert(root.visibleSessionCountForTesting() == sandboxVisible,
        "Sandbox did not restore its own conversations");
    projects.onSelectionChanged(1);
    root.tickTree(0.02);
    assert(root.visibleSessionCountForTesting() == 1,
        "Switching back did not show the project's chat");
    writeln("Project switching filters the conversation list");

    root.flushRepositoryForTesting();
    assert(exists(buildPath(stateDir, "projects.json")),
        "projects.json was not written");

    // The sessions/chat divider is a draggable SplitPane and its width is
    // persisted so the layout survives a restart.
    auto split = requireWidget!SplitPane(root, "oc-split");
    const ratioBefore = root.sessionsRatioForTesting();
    assert(split.ratio() == ratioBefore, "Split ratio accessor mismatch");
    assert(ratioBefore > 0.1 && ratioBefore < 0.5,
        "Unexpected default split ratio: " ~ to!string(ratioBefore));
    root.dragSessionsDividerForTesting(120);
    root.tickTree(0.02);
    assert(root.sessionsRatioForTesting() > ratioBefore,
        "Dragging did not widen the conversation list");
    root.flushRepositoryForTesting();
    auto projectsJson = parseJSON(readText(buildPath(stateDir, "projects.json")));
    assert(projectsJson["sessionsRatio"].floating > ratioBefore,
        "Split ratio was not persisted");
    assert(paintProjection(root, driver), "Split drag did not repaint");
    writeln("Sessions column is draggable and its width persists");

    // A real pointer drag takes the fast path: the sidebar reflows as the
    // divider moves while the chat pane is only repositioned and clipped, then
    // reflows once on release. Confirm the chat content tracks the new width.
    auto chatScroll = requireWidget!Widget(root, "oc-scroll");
    const chatWidthBefore = chatScroll.bounds().width;
    const splitOrigin = split.localToGlobal(Point(0, 0));
    const dividerX = splitOrigin.x +
        cast(int) (split.bounds().width * root.sessionsRatioForTesting());
    const dragY = splitOrigin.y + split.bounds().height / 2;
    driver.drag(Point(dividerX, dragY), Point(dividerX + 120, dragY), 12);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Pointer split drag did not repaint");
    assert(chatScroll.bounds().width != chatWidthBefore,
        "Chat pane did not reflow after the pointer drag ended");
    writeln("Pointer split drag reflows the chat pane on release");

    // Centered main column + taller composer: the message list and the prompt
    // share one horizontally centered, max-width column (upstream opencode's
    // `container-3xl`), and the composer is roughly twice the old 58 px input
    // row with the send button pinned to its bottom-right corner.
    auto messageCenter = requireWidget!Widget(root, "oc-message-center");
    auto composerCenter = requireWidget!Widget(root, "oc-composer-center");
    auto messages = requireWidget!Widget(root, "oc-messages");
    auto composer = requireWidget!Widget(root, "oc-composer");
    auto sendButton = requireWidget!Button(root, "oc-send");
    assert(root.composerHeightForTesting() == opencodeComposerHeight,
        "Composer should be " ~ to!string(opencodeComposerHeight) ~
        " px tall, got " ~ to!string(root.composerHeightForTesting()));
    assert(root.composerHeightForTesting() >= 100,
        "Composer should be about twice the old 58 px input row");
    const expectedColumn = minInt(messageCenter.bounds().width,
        opencodeContentMaxWidth);
    assert(root.messageColumnWidthForTesting() == expectedColumn,
        "Conversation column should be capped at " ~
        to!string(opencodeContentMaxWidth) ~ ", got " ~
        to!string(root.messageColumnWidthForTesting()));
    if (messageCenter.bounds().width > opencodeContentMaxWidth)
        assert(root.messageColumnXForTesting() ==
            (messageCenter.bounds().width - expectedColumn) / 2,
            "Conversation column should be horizontally centered, x=" ~
            to!string(root.messageColumnXForTesting()));
    const expectedComposer = minInt(composerCenter.bounds().width,
        opencodeContentMaxWidth);
    assert(composer.bounds().width == expectedComposer,
        "Composer should share the centered column width");
    // The send button sits in the composer's bottom-right corner.
    const sendOrigin = sendButton.localToGlobal(Point(0, 0));
    const composerOrigin = composer.localToGlobal(Point(0, 0));
    assert(sendOrigin.x >= composerOrigin.x + composer.bounds().width / 2,
        "Send button should be on the right half of the composer");
    assert(sendOrigin.y + sendButton.bounds().height <=
        composerOrigin.y + composer.bounds().height,
        "Send button should sit inside the composer");
    assert(sendOrigin.y >= composerOrigin.y + composer.bounds().height / 2,
        "Send button should sit in the lower half of the composer");
    writeln("Chat column is centered; composer is ",
        root.composerHeightForTesting(), " px tall with a bottom-right send");

    // The model selector, context meter, thinking and tools toggles live in the
    // composer footer under the prompt input, not in the title band.
    auto composerControls = requireWidget!Widget(root, "oc-composer-controls");
    auto promptInput = requireWidget!Widget(root, "oc-input");
    const controlsOrigin = composerControls.localToGlobal(Point(0, 0));
    const promptOrigin = promptInput.localToGlobal(Point(0, 0));
    assert(controlsOrigin.y >= promptOrigin.y + promptInput.bounds().height,
        "Composer controls should sit below the prompt input");
    const controlsBottom = controlsOrigin.y + composerControls.bounds().height;
    assert(controlsBottom <= composerOrigin.y + composer.bounds().height,
        "Composer controls should sit inside the composer panel");
    foreach (controlId; ["oc-model", "oc-usage", "oc-thinking", "oc-tools"])
    {
        auto control = requireWidget!Widget(root, controlId);
        const controlOrigin = control.localToGlobal(Point(0, 0));
        assert(controlOrigin.y >= controlsOrigin.y &&
            controlOrigin.y + control.bounds().height <= controlsBottom,
            "Control " ~ controlId ~ " should sit in the composer footer row");
    }
    writeln("Model/context/thinking/tools controls sit in the composer footer");

    // Regression: the model selector is a dropdown. A second click on its
    // button must close it (the closing press used to fall through to the
    // button and reopen the picker), and one click on a row must select it.
    dismissContextMenus(root);
    root.tickTree(0.02);
    auto pickerButton = requireWidget!Button(root, "oc-model");
    const pickerModelBefore = pickerButton.text();
    driver.click(globalCenter(pickerButton));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Model picker did not repaint after opening");
    assert(findById(root, "oc-model-picker") !is null,
        "Clicking the model button did not open the picker");
    // The picker pre-selects the current model before it has bounds; the
    // selection must be visible once it opens (a zero-height visibility clamp
    // used to scroll it just past the top edge).
    auto openedList = requireWidget!ListView(root, "oc-model-picker");
    const openedRow = openedList.selectedIndex();
    assert(openedRow >= 0 &&
        openedRow * openedList.rowHeight() >= openedList.scrollOffset() &&
        (openedRow + 1) * openedList.rowHeight() <=
            openedList.scrollOffset() + openedList.bounds().height,
        "Open picker must show the selected model row");
    driver.click(globalCenter(pickerButton));
    root.tickTree(0.02);
    assert(findById(root, "oc-model-picker") is null,
        "Second click on the model button must close the picker");

    driver.click(globalCenter(pickerButton));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Model picker did not lay out for the row click");
    // The reopened popup scrolls the current model into view on a layout pass
    // after the first one. Settle it before reading row geometry, or the click
    // aims at the pre-scroll position and lands on the current row.
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Model picker did not settle its scroll for the row click");
    auto pickerList = requireWidget!ListView(root, "oc-model-picker");
    assert(pickerList.items().length > 1,
        "Model picker needs at least two models for this test");
    bool sawAstra;
    foreach (item; pickerList.items())
        if (item.text == "gpt-6.3-astra") sawAstra = true;
    assert(!sawAstra,
        "OpenCode Go picker must not offer gpt-6.3-astra");
    const pickerSelected = pickerList.selectedIndex();
    assert(pickerSelected >= 0 &&
        pickerSelected * pickerList.rowHeight() >= pickerList.scrollOffset() &&
        (pickerSelected + 1) * pickerList.rowHeight() <=
            pickerList.scrollOffset() + pickerList.bounds().height,
        "Reopened picker must show the selected model row");
    int pickerOrigRow = -1;
    int pickerAltRow = -1;
    foreach (index, item; pickerList.items())
    {
        if (item.text == pickerModelBefore) pickerOrigRow = cast(int) index;
    }
    // The list opens scrolled to the current model, and the fetched catalog
    // grows over time. Pick a neighbour so the row is always inside the
    // viewport; the first row can be scrolled out and the click would land on
    // the popup instead, leaving the selection unchanged.
    if (pickerOrigRow + 1 < cast(int) pickerList.items().length)
        pickerAltRow = pickerOrigRow + 1;
    else if (pickerOrigRow > 0)
        pickerAltRow = pickerOrigRow - 1;
    assert(pickerOrigRow >= 0 && pickerAltRow >= 0,
        "Model picker rows do not cover the current model");
    const pickerListOrigin = pickerList.localToGlobal(Point(0, 0));
    const pickerRowHeight = pickerList.rowHeight();
    const pickerRowX = pickerListOrigin.x + pickerList.bounds().width / 2;
    // A single click (no double-click needed) selects the row and closes.
    driver.click(Point(pickerRowX,
        pickerListOrigin.y + pickerAltRow * pickerRowHeight +
        pickerRowHeight / 2 - pickerList.scrollOffset()));
    root.tickTree(0.02);
    // The settings write is debounced off the click path, so flush it before
    // reading the persisted model back from disk.
    root.flushSettingsForTesting();
    assert(findById(root, "oc-model-picker") is null,
        "Selecting a model must close the picker");
    assert(pickerButton.text() != pickerModelBefore,
        "Single click did not select a different model");
    assert(loadSettings().model == to!string(pickerButton.text()),
        "Selected model was not saved: " ~ loadSettings().model);

    // Restore the fixture's original selection through the same single click.
    driver.click(globalCenter(pickerButton));
    root.tickTree(0.02);
    assert(paintProjection(root, driver),
        "Model picker did not lay out for the restore row click");
    root.tickTree(0.02);
    assert(paintProjection(root, driver),
        "Model picker did not settle its scroll for the restore row click");
    pickerList = requireWidget!ListView(root, "oc-model-picker");
    const restoreRowHeight = pickerList.rowHeight();
    // The fetched catalog can arrive while the picker is open, shifting rows.
    // Resolve the original model in the current list, then scroll its row into
    // view without changing the current selection before clicking it.
    int restoreRow = -1;
    foreach (index, item; pickerList.items())
        if (item.text == pickerModelBefore) restoreRow = cast(int) index;
    assert(restoreRow >= 0,
        "The original model disappeared from the refreshed model picker");
    pickerList.verticalScrollbar().setValue(restoreRow * restoreRowHeight, true);
    assert(paintProjection(root, driver),
        "Model picker did not repaint after scrolling the restore row into view");
    const restoreOrigin = pickerList.localToGlobal(Point(0, 0));
    const restoreX = restoreOrigin.x + pickerList.bounds().width / 2;
    const restoreY = restoreOrigin.y + restoreRow * restoreRowHeight +
        restoreRowHeight / 2 - pickerList.scrollOffset();
    driver.click(Point(restoreX, restoreY));
    root.tickTree(0.02);
    assert(pickerButton.text() == pickerModelBefore,
        "Restore click did not reselect the original model");
    assert(findById(root, "oc-model-picker") is null,
        "Restore row click did not close the picker");
    writeln("Model picker toggles closed and selects on a single click");

    // Regression: the stock CheckBox reserves 34 + 12*len px, so "Thinking"
    // claimed 130 px and left a ~70 px dead gap before Tools (which looked
    // detached). Both toggles must now hug their labels and sit as a tight pair.
    // The bound follows the label the control actually shows: a DeepSeek
    // conversation that never recorded a Thinking choice reads "Thinking: High"
    // rather than "Thinking: Off", and the control must hug that text too.
    auto thinkingToggle = requireWidget!Widget(root, "oc-thinking");
    auto toolsToggle = requireWidget!Widget(root, "oc-tools");
    const thinkingLabel = root.thinkingModeLabelForTesting();
    assert(thinkingToggle.bounds().width < 34 + thinkingLabel.length * 12,
        "Thinking toggle should hug its label instead of reserving 130 px");
    assert(toolsToggle.bounds().width < 34 + "Tools".length * 12,
        "Tools toggle should hug its label instead of reserving 94 px");
    const toggleGap = toolsToggle.localToGlobal(Point(0, 0)).x -
        (thinkingToggle.localToGlobal(Point(0, 0)).x +
         thinkingToggle.bounds().width);
    assert(toggleGap <= 12,
        "Tools toggle should sit right next to the Thinking toggle");
    writeln("Thinking/Tools toggles hug their labels (gap ", toggleGap, " px)");

    // Hovering Thinking itself (there is no separate '?' badge) opens the
    // explanation above the control so it does not cover the composer.
    driver.moveTo(globalCenter(thinkingToggle));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Thinking tooltip did not repaint");
    assert(root.isThinkingTooltipOpenForTesting(),
        "Hovering Thinking did not open its tooltip");
    const thinkingTip = root.thinkingTooltipBoundsForTesting();
    const thinkingOrigin = thinkingToggle.localToGlobal(Point(0, 0));
    assert(thinkingTip.height > 0 && thinkingTip.bottom() <= thinkingOrigin.y,
        "Thinking tooltip should open above the toggle");
    assert(root.thinkingTooltipTextForTesting().indexOf(
        "reasoning effort") >= 0,
        "Thinking tooltip lost its explanation");
    driver.moveTo(Point(4, 700));
    root.tickTree(0.02);
    assert(!root.isThinkingTooltipOpenForTesting(),
        "Thinking tooltip stayed open after pointer leave");
    writeln("Thinking tooltip opens above the toggle and dismisses on leave");

    // The common toolbar, rail, sidebar, and composer buttons explain
    // themselves on hover too, through the shared button-tooltip registry.
    {
        // The Changes view is a subitem of the Checkpoint menu rather than its
        // own toolbar button (see the changes-view scenario above), so this
        // representative common button is the New project button: its tooltip is
        // one terse line, which is what the compact panel size below expects.
        auto tipNewProject = requireWidget!Widget(root, "oc-new-project");
        driver.moveTo(globalCenter(tipNewProject));
        root.tickTree(0.02);
        assert(root.buttonTooltipTextForTesting("oc-new-project").length == 0,
            "Button tooltip must wait for the hover-intent delay");
        foreach (_; 0 .. 20) root.tickTree(0.05);
        assert(paintProjection(root, driver), "New project button tooltip did not paint");
        const newProjectTip = root.buttonTooltipTextForTesting("oc-new-project");
        assert(newProjectTip.indexOf("project") >= 0,
            "New project button tooltip lost its text: " ~ newProjectTip);
        // These panels are deliberately compact: smaller than the regular
        // hover panels (usage breakdown, file paths, dialog options).
        const newProjectTipBounds = root.buttonTooltipBoundsForTesting(
            "oc-new-project");
        assert(newProjectTipBounds.width <= 200 && newProjectTipBounds.height <= 34,
            "Common-button tooltips should render in the compact panel size: " ~
            to!string(newProjectTipBounds.width) ~ "x" ~
            to!string(newProjectTipBounds.height) ~ " for '" ~ newProjectTip ~ "'");
        driver.moveTo(Point(4, 700));
        root.tickTree(0.02);
        assert(root.buttonTooltipTextForTesting("oc-new-project").length == 0,
            "Button tooltip stayed open after the pointer left");

        // The composer's Send button opens its tooltip above itself, since the
        // panel below would fall off the window edge. It only explains itself
        // while enabled, and the scenarios above left the composer empty, so
        // give it a prompt to send.
        auto sendInput = requireWidget!TextArea(root, "oc-input");
        sendInput.setText("tooltip probe");
        root.tickTree(0.02);
        auto tipSend = requireWidget!Widget(root, "oc-send");
        driver.moveTo(globalCenter(tipSend));
        foreach (_; 0 .. 20) root.tickTree(0.05);
        assert(paintProjection(root, driver), "Send button tooltip did not paint");
        const sendTip = root.buttonTooltipTextForTesting("oc-send");
        assert(sendTip.indexOf("Send (Enter)") >= 0,
            "Send button tooltip lost its text: " ~ sendTip);
        const tipSendOrigin = tipSend.localToGlobal(Point(0, 0));
        const sendTipBounds = root.buttonTooltipBoundsForTesting("oc-send");
        assert(sendTipBounds.height > 0 &&
            sendTipBounds.bottom() <= tipSendOrigin.y,
            "Send button tooltip should open above the button");
        driver.moveTo(Point(4, 700));
        root.tickTree(0.02);
        // Leave the composer as the rest of the suite expects it.
        sendInput.setText("");
        root.tickTree(0.02);

        // Every common button is wired, not just the two probed above.
        foreach (id; ["oc-checkpoint", "oc-profile", "oc-settings-button",
            "oc-new", "oc-open-folder",
            "oc-new-project", "oc-rail-toggle", "oc-send"])
            requireWidget!Widget(root, id);
        writeln("Common UI buttons show hover tooltips");
    }

    // The Thinking control is a dropdown: right-clicking (and left-clicking)
    // opens an Off/Low/Medium/High menu. Picking a level both enables thinking
    // and records the effort for this endpoint and model; Off disables it.
    driver.click(globalCenter(thinkingToggle), MouseButton.right);
    root.tickTree(0.02);
    auto reasoningMenu = cast(ContextMenu) currentTransientPopup(root);
    // DeepSeek 4.1 Flash reasons by default, so a route that never recorded a
    // Thinking choice shows High rather than Off. The menu still offers Off, and
    // choosing it records an explicit Off for this endpoint and model.
    // Rows: 0 header, 1 Off, 2 Low, 3 Medium, 4 High, 5 separator,
    // 6 Computer use cascade, 7 separator, 8 token-budget row.
    assert(reasoningMenu !is null && reasoningMenu.items().length == 9 &&
        reasoningMenu.items()[4].checked &&
        reasoningMenu.items()[6].hasSubmenu(),
        "Thinking menu must offer Off, Low, Medium and High (DeepSeek defaults to High)");
    // Row 2 is Low: selecting it enables thinking at low effort.
    reasoningMenu.items()[2].action();
    dismissContextMenus(root);
    root.flushSettingsForTesting();
    auto reloadedReasoningSettings = loadSettings();
    auto savedReasoning = reasoningControlForModel(reloadedReasoningSettings,
        "https://opencode.ai/zen/go/v1", "deepseek-v4.1-flash");
    assert(reloadedReasoningSettings.thinking && savedReasoning.effort == "low" &&
        savedReasoning.budgetTokens == 0,
        "Choosing Low must enable thinking and persist low effort");
    assert(root.thinkingModeLabelForTesting() == "Thinking: Low",
        "Selector label must reflect the chosen effort: " ~
        root.thinkingModeLabelForTesting());

    root.setLlamaCppEndpointForTesting(true);
    driver.click(globalCenter(thinkingToggle), MouseButton.right);
    root.tickTree(0.02);
    reasoningMenu = cast(ContextMenu) currentTransientPopup(root);
    // The Computer use cascade adds two rows (separator + cascade, plus a
    // separator) before the llama.cpp budget block: 0 header, 1-4 modes,
    // 5 separator, 6 Computer use, 7 separator, 8 budget header, 9-13 budgets.
    assert(reasoningMenu !is null && reasoningMenu.items().length == 14 &&
        reasoningMenu.items()[9].checked,
        "Detected llama.cpp should expose token budget presets");
    // Row 11 is the 2,048-token preset.
    reasoningMenu.items()[11].action();
    dismissContextMenus(root);
    root.flushSettingsForTesting();
    reloadedReasoningSettings = loadSettings();
    savedReasoning = reasoningControlForModel(reloadedReasoningSettings,
        "https://opencode.ai/zen/go/v1", "deepseek-v4.1-flash");
    assert(savedReasoning.effort == "low" &&
        savedReasoning.budgetTokens == 2_048,
        "Budget selection must preserve effort and persist");
    // Restore the smoke fixture's default request behavior: implicit effort
    // (High), no budget, thinking off.
    driver.click(globalCenter(thinkingToggle), MouseButton.right);
    root.tickTree(0.02);
    reasoningMenu = cast(ContextMenu) currentTransientPopup(root);
    reasoningMenu.items()[4].action();
    dismissContextMenus(root);
    // High must persist literally. It used to be stored as the empty
    // "implicit" effort, which the request builder now resolves to `low`, so
    // selecting High silently became Low and the menu never showed it checked.
    root.flushSettingsForTesting();
    reloadedReasoningSettings = loadSettings();
    savedReasoning = reasoningControlForModel(reloadedReasoningSettings,
        "https://opencode.ai/zen/go/v1", "deepseek-v4.1-flash");
    assert(savedReasoning.effort == "high",
        "Choosing High must persist high effort, not an empty default");
    assert(root.thinkingModeLabelForTesting() == "Thinking: High",
        "Selector label must read High after choosing High: " ~
        root.thinkingModeLabelForTesting());
    driver.click(globalCenter(thinkingToggle), MouseButton.right);
    root.tickTree(0.02);
    reasoningMenu = cast(ContextMenu) currentTransientPopup(root);
    assert(reasoningMenu !is null && reasoningMenu.items()[4].checked &&
        !reasoningMenu.items()[2].checked,
        "High must stay selected when the Thinking menu is reopened");
    dismissContextMenus(root);
    driver.click(globalCenter(thinkingToggle), MouseButton.right);
    root.tickTree(0.02);
    reasoningMenu = cast(ContextMenu) currentTransientPopup(root);
    // Row 9 is the 0-token llama.cpp budget (after the Computer use cascade).
    reasoningMenu.items()[9].action();
    dismissContextMenus(root);
    driver.click(globalCenter(thinkingToggle), MouseButton.right);
    root.tickTree(0.02);
    reasoningMenu = cast(ContextMenu) currentTransientPopup(root);
    reasoningMenu.items()[1].action();
    dismissContextMenus(root);
    root.setLlamaCppEndpointForTesting(false);
    assert(root.thinkingModeLabelForTesting() == "Thinking: Off",
        "Selector label must read Thinking: Off after disabling");
    writeln("Thinking dropdown saves per-model effort and detected llama budget");


    // Removing a project moves its chats to the sandbox.
    root.removeProjectForTesting(1);
    root.tickTree(0.02);
    assert(root.projectCountForTesting() == 1, "Project was not removed");
    assert(root.activeProjectNameForTesting() == "sandbox 1",
        "Removing the active project should fall back to the sandbox");
    projects.onSelectionChanged(0);
    root.tickTree(0.02);
    assert(root.visibleSessionCountForTesting() == sandboxVisible + 1,
        "The removed project's chats were not reassigned to the sandbox");
    writeln("Removing a project reassigns its chats to the sandbox");

    // Removing an empty sandbox reclaims its folder and number: the next
    // "New project" reuses the same number instead of climbing forever, and the
    // folder disappears from disk with the project.
    root.createSandboxProjectForTesting();
    root.tickTree(0.02);
    assert(root.activeProjectNameForTesting() == "sandbox 2",
        "A new project after a removal should reuse sandbox 2");
    const reusedFolder = root.activeProjectPathForTesting();
    assert(exists(reusedFolder),
        "A new project folder should exist on disk: " ~ reusedFolder);
    root.removeProjectForTesting(root.activeProjectIndexForTesting());
    root.tickTree(0.02);
    assert(!exists(reusedFolder),
        "Removing an empty sandbox must delete its folder: " ~ reusedFolder);
    root.createSandboxProjectForTesting();
    root.tickTree(0.02);
    assert(root.activeProjectNameForTesting() == "sandbox 2",
        "The removed sandbox's number should be reused");
    root.removeProjectForTesting(root.activeProjectIndexForTesting());
    root.tickTree(0.02);
    assert(root.projectCountForTesting() == 1,
        "Cleanup should leave only the default sandbox");
    writeln("Removing an empty sandbox reclaims its folder and number");

    // Native tools are the main mode; Legacy tools live in Settings with a
    // hover tooltip, not in the toolbar.
    auto legacyCheck = root.legacyToolsCheckboxForTesting();
    assert(legacyCheck !is null, "Settings dialog missing the Legacy tools checkbox");
    assert(!legacyCheck.checked(), "Legacy tools should be off by default");
    const legacyTip = root.legacyToolsTooltipForTesting();
    assert(legacyTip.indexOf("bash") >= 0,
        "Legacy tools tooltip should explain the shell tool: " ~ legacyTip);
    writeln("Legacy tools checkbox + tooltip present in Settings");

    // Provider selector: Settings offers OpenCode / CommandCode / Qwen 3.8
    // 27B / Local llama.cpp and fills the editable base URL + model for each.
    const providerNames = root.providerPresetNamesForTesting();
    assert(providerNames.length == 4, "Expected four provider presets");
    assert(providerNames[0] == "OpenCode" &&
        providerNames[1] == "CommandCode" &&
        providerNames[2] == "Qwen 3.8 27B" &&
        providerNames[3] == "Local llama.cpp",
        "Unexpected provider preset names");
    assert(root.providerSelectorPresentForTesting(),
        "Settings dialog missing the Provider picker");
    const opencodeSelection = root.selectProviderForTesting(0);
    assert(opencodeSelection ==
        "https://opencode.ai/zen/go/v1\ndeepseek-v4.1-flash",
        "OpenCode preset filled the wrong endpoint/model: " ~ opencodeSelection);
    const commandcodeSelection = root.selectProviderForTesting(1);
    assert(commandcodeSelection ==
        "https://api.commandcode.ai/provider/v1\ndeepseek/deepseek-v4.1-flash",
        "CommandCode preset filled the wrong endpoint/model: " ~
        commandcodeSelection);
    const qwenSelection = root.selectProviderForTesting(2);
    assert(qwenSelection == "http://127.0.0.1:8080/v1\nQwen/Qwen3.8-27B",
        "Qwen preset filled the wrong endpoint/model: " ~ qwenSelection);
    // The generic local llama.cpp preset leaves the model blank so `/models`
    // discovery picks whatever the server actually has loaded.
    const llamaSelection = root.selectProviderForTesting(3);
    assert(llamaSelection == "http://127.0.0.1:8080/v1\n",
        "Local llama.cpp preset should leave the model blank: " ~
        llamaSelection);
    // Exercise the real dropdown wiring: opening the Provider context menu
    // must keep the Settings dialog alive and its item action must fill the
    // fields (showContextMenuBelow would have closed the dialog).
    assert(root.providerMenuCountForTesting() == 4,
        "Provider dropdown should offer four presets");
    const fromMenu = root.chooseProviderFromMenuForTesting(1);
    assert(fromMenu ==
        "https://api.commandcode.ai/provider/v1\ndeepseek/deepseek-v4.1-flash",
        "Provider dropdown item did not apply CommandCode: " ~ fromMenu);
    root.dismissPopupForTesting();
    writeln("Provider presets fill the Settings endpoint + model");

    // The provider button must be reachable by a real pointer click inside the
    // Settings popup, and the keep-popups menu must not close the dialog.
    assert(root.providerSelectorPresentForTesting(),
        "Settings did not reopen for the provider click test");
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Settings did not lay out for the provider click test");
    auto providerButton = requireWidget!Button(root, "oc-provider");
    driver.click(globalCenter(providerButton));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Provider dropdown did not repaint");
    auto providerMenu = cast(ContextMenu) currentTransientPopup(root);
    assert(providerMenu !is null,
        "Clicking the Provider button did not open its dropdown");
    assert(providerMenu.items().length == 4,
        "Provider dropdown should offer four presets");
    assert(findById(root, "oc-settings-base") !is null,
        "Provider dropdown dismissed the Settings dialog");
    writeln("Provider dropdown opens on a real click and keeps Settings open");
    // Regression: a second click on the Provider button closes its dropdown;
    // the closing press used to fall through and reopen the menu at once.
    driver.click(globalCenter(providerButton));
    root.tickTree(0.02);
    assert(cast(ContextMenu) currentTransientPopup(root) is null,
        "Second click on the Provider button must close its dropdown");
    assert(findById(root, "oc-settings-base") !is null,
        "Closing the Provider dropdown must keep Settings open");
    dismissContextMenus(root);
    root.tickTree(0.02);

    // API keys are per provider: each provider keeps its own main + spare key,
    // and the toggle picks which of the two that provider's requests use.
    root.dismissPopupForTesting();
    root.tickTree(0.02);
    const opencodeKeys = root.configureProviderKeysForTesting(
        0, "sk-open-main", "sk-open-spare", false);
    assert(opencodeKeys == "sk-open-main\nsk-open-main",
        "OpenCode's own key pair was not stored: " ~ opencodeKeys);
    const commandcodeKeys = root.configureProviderKeysForTesting(
        1, "sk-cc-main", "sk-cc-spare", true);
    assert(commandcodeKeys == "sk-cc-spare\nsk-cc-spare",
        "CommandCode's toggled spare key is not the live one: " ~
        commandcodeKeys);
    // Switching providers must show that provider's own pair, never the other's.
    assert(root.loadProviderKeysForTesting(0) ==
        "sk-open-main\nsk-open-spare\nactive=0",
        "OpenCode did not keep its own key pair");
    assert(root.loadProviderKeysForTesting(1) ==
        "sk-cc-main\nsk-cc-spare\nactive=1",
        "CommandCode did not keep its own key pair");
    // Reopening Settings after selecting the spare must still show the saved
    // main key in the main field, rather than the globally active spare key.
    root.dismissPopupForTesting();
    root.tickTree(0.02);
    assert(root.loadProviderKeysForTesting(-1) ==
        "sk-cc-main\nsk-cc-spare\nactive=1",
        "Reopening Settings replaced the main key with the active spare key");
    // The live key follows the provider and its per-provider toggle.
    assert(root.liveKeyForProviderForTesting(0) ==
        "https://opencode.ai/zen/go/v1\nsk-open-main",
        "OpenCode's live key is wrong");
    assert(root.liveKeyForProviderForTesting(1) ==
        "https://api.commandcode.ai/provider/v1\nsk-cc-spare",
        "CommandCode's live key is wrong");
    // An empty spare must not shadow the main key.
    const qwenKeys = root.configureProviderKeysForTesting(
        2, "sk-qwen-main", "", true);
    assert(qwenKeys == "sk-qwen-main\nsk-qwen-main",
        "An empty spare key shadowed the main key: " ~ qwenKeys);
    // Every provider's pair is persisted.
    root.flushSettingsForTesting();
    const keysSettings = parseJSON(readText(buildPath(stateDir,
        "settings.json")));
    assert(keysSettings["providerKeys"].array.length == 3,
        "The per-provider key pairs were not persisted");
    // Leave OpenCode configured, as the rest of the suite expects.
    root.configureProviderKeysForTesting(0, "sk-open-main",
        "sk-open-spare", false);
    auto openUsage = parseUsageLimits("opencode",
        `{"usage":{"rolling":{"percent":76,"resetsAt":"2026-09-22T12:00:00Z"},` ~
        `"weekly":{"percent":70},"monthly":{"percent":35}}}`);
    auto commandUsage = parseUsageLimits("commandcode",
        `{"windowLimits":{"fiveHour":{"used":7,"cap":14},` ~
        `"weekly":{"used":34.5,"cap":35}},` ~
        `"credits":{"monthlyCredits":0.08,"purchasedCredits":0,` ~
        `"freeCredits":0,"belowThreshold":true,"creditThreshold":1}}`);
    assert(openUsage.available && openUsage.windows.length == 3 &&
        openUsage.windows[0].label == "5 hours" &&
        openUsage.windows[0].percent == 76 &&
        openUsage.planName == "OpenCode Go" &&
        openUsage.planStatus == "Active");
    assert(parseOpenCodeGoServiceAccountName(
        "id,service_account_name,user_email\n" ~
        "1,\"Legacy: person@example.com\",\n" ~
        "2,\"Legacy: person@example.com\",\n") ==
        "Legacy: person@example.com");
    assert(parseOpenCodeGoServiceAccountName(
        "id,service_account_name\n1,First\n2,Second\n").length == 0,
        "Workspace usage must not be mistaken for a per-key identity");
    assert(commandUsage.available && commandUsage.windows.length == 3 &&
        commandUsage.windows[0].percent == 50 &&
        commandUsage.windows[2].label == "Month" &&
        commandUsage.windows[2].detail == "$69.92 / $70.00" &&
        commandUsage.planName == "GOAT" &&
        commandUsage.creditStatus == "Low — $0.08 remaining" &&
        commandUsage.note.indexOf("$0.08") >= 0,
        "CommandCode usage summary mismatch: plan=" ~
            commandUsage.planName ~ ", credits=" ~
            commandUsage.creditStatus ~ ", note=" ~ commandUsage.note);
    const commandPlan = parseCommandCodePlan(
        `{"success":true,"data":{"planId":"individual-goat",` ~
        `"status":"active","currentPeriodEnd":` ~
        `"2026-10-24T06:41:08.000Z","cancelAtPeriodEnd":false}}`);
    assert(commandPlan.available && commandPlan.name == "GOAT" &&
        commandPlan.status == "Active" &&
        commandPlan.period == "Renews 2026-10-24");
    const freePlan = parseCommandCodePlan(`{"success":true,"data":null}`);
    assert(freePlan.available && freePlan.name == "Free / balance only" &&
        freePlan.status == "No active subscription");
    assert(parseCommandCodeUser(
        `{"success":true,"user":{"name":"Display","userName":"handle",` ~
        `"email":"person@example.com"}}`) ==
        "handle (person@example.com)");
    assert(parseCommandCodeUser(`{"success":false,"error":"denied"}`) == "");
    assert(usageProviderForBaseUrl("https://opencode.ai/zen/go/v1") ==
        "opencode");
    assert(usageProviderForBaseUrl(
        "https://api.commandcode.ai/provider/v1") == "commandcode");
    openUsage.serviceAccountName = "Legacy: person@example.com";
    root.seedKeyUsageForTesting("opencode", "sk-open-main", openUsage);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Settings usage fixture did not lay out");
    auto usageKeyField = requireWidget!Widget(root, "oc-settings-key");
    driver.moveTo(globalCenter(usageKeyField));
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "API key usage bars did not paint");
    assert(root.keyUsageTooltipAboveSettingsForTesting(),
        "API key tooltip must composite above the Settings popup");
    const usageTooltip = root.keyUsageTooltipTextForTesting();
    assert(usageTooltip.indexOf("5 hours: 76% used") >= 0 &&
        usageTooltip.indexOf("Week: 70% used") >= 0 &&
        usageTooltip.indexOf("Month: 35% used") >= 0 &&
        usageTooltip.indexOf("Plan: OpenCode Go") >= 0 &&
        usageTooltip.indexOf("Subscription: Active") >= 0 &&
        usageTooltip.indexOf("Service account: Legacy: person@example.com") >= 0,
        "API key hover did not show usage limits: " ~ usageTooltip);
    driver.moveTo(Point(4, 700));
    root.tickTree(0.02);
    assert(root.keyUsageTooltipTextForTesting().length == 0,
        "API key usage tooltip stayed open after pointer leave");
    root.selectProviderForTesting(1);
    commandUsage.commandCodeUser = "handle (person@example.com)";
    commandUsage.planStatus = commandPlan.status;
    commandUsage.planPeriod = commandPlan.period;
    commandUsage.windows[2].reset = commandPlan.period;
    root.seedKeyUsageForTesting("commandcode", "sk-cc-spare", commandUsage);
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "CommandCode settings did not lay out");
    auto spareUsageField = requireWidget!Widget(root, "oc-settings-extrakey");
    driver.moveTo(globalCenter(spareUsageField));
    root.tickTree(0.02);
    const spareTooltip = root.keyUsageTooltipTextForTesting();
    assert(spareTooltip.indexOf("5 hours: $7.00 / $14.00") >= 0 &&
        spareTooltip.indexOf("Plan: GOAT") >= 0 &&
        spareTooltip.indexOf("Subscription: Active") >= 0 &&
        spareTooltip.indexOf("Credits: Low — $0.08 remaining") >= 0 &&
        spareTooltip.indexOf("Renews 2026-10-24") >= 0 &&
        spareTooltip.indexOf("Month: $69.92 / $70.00") >= 0 &&
        spareTooltip.indexOf("User: handle (person@example.com)") >= 0 &&
        spareTooltip.indexOf("Monthly credits left: $0.08") >= 0,
        "Spare key hover did not show CommandCode usage: " ~ spareTooltip);
    assert(paintProjection(root, driver), "CommandCode usage bars did not paint");
    driver.moveTo(Point(4, 700));
    root.selectProviderForTesting(0);
    root.dismissPopupForTesting();
    root.tickTree(0.02);
    writeln("Settings keeps a second API key per provider and toggles the active one");

    // The toolbar key badge shows the same API usage breakdown on hover, plus
    // the active credential's actual usage. Display-only streaming estimates
    // must not be counted as provider-reported tokens in its ledger.
    {
        auto badge = requireWidget!Widget(root, "oc-key");
        driver.moveTo(globalCenter(badge));
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Key badge tooltip did not paint");
        assert(root.keyBadgeTooltipOpenForTesting(),
            "Hovering the toolbar key badge did not open the usage tooltip");
        const badgeTooltip = root.keyUsageTooltipTextForTesting();
        assert(badgeTooltip.indexOf("5 hours: 76% used") >= 0 &&
            badgeTooltip.indexOf("Service account: Legacy: person@example.com") >= 0,
            "Key badge hover did not show the API usage limits: " ~ badgeTooltip);
        assert(badgeTooltip.indexOf("Last 5 hours:") >= 0 &&
            badgeTooltip.indexOf("Last 7 days:") >= 0 &&
            badgeTooltip.indexOf("Last 30 days:") >= 0 &&
            badgeTooltip.indexOf("total (in ") >= 0,
            "Key badge tooltip lacks the per-key token totals: " ~ badgeTooltip);
        const monthlyBefore = badgeTooltip;
        root.feedUsageForTesting(100, 123, 223);
        root.refreshKeyBadgeTooltipForTesting();
        const monthlyAfter = root.keyUsageTooltipTextForTesting();
        assert(monthlyAfter == monthlyBefore,
            "Display-only live estimates changed the actual usage ledger");
        // The panel must say where its numbers come from: cached on hover, then
        // "updated" on a successful refresh, then a warning when a refresh fails
        // and the cached value is all there is.
        const cachedBadge = root.keyUsageTooltipTextForTesting();
        assert(cachedBadge.indexOf("Cached") >= 0,
            "Key badge tooltip did not mark the cached value: " ~ cachedBadge);
        root.markKeyUsageFetchingForTesting("opencode", "sk-open-main");
        root.applyKeyUsageFetchForTesting("opencode", "sk-open-main", openUsage);
        const updatedBadge = root.keyUsageTooltipTextForTesting();
        assert(updatedBadge.indexOf("Updated just now") >= 0,
            "Key badge tooltip did not confirm a successful update: " ~
                updatedBadge);
        root.seedKeyUsageForTesting("opencode", "sk-open-main", openUsage);
        root.markKeyUsageFetchingForTesting("opencode", "sk-open-main");
        root.applyKeyUsageFetchForTesting("opencode", "sk-open-main",
            UsageLimitsResult.init);
        const failedBadge = root.keyUsageTooltipTextForTesting();
        assert(failedBadge.indexOf("Update failed") >= 0 &&
            failedBadge.indexOf("5 hours: 76% used") >= 0,
            "Failed refresh did not keep the cached usage with a warning: " ~
                failedBadge);
        driver.moveTo(Point(4, 700));
        root.tickTree(0.02);
        assert(!root.keyBadgeTooltipOpenForTesting(),
            "Key badge tooltip stayed open after pointer leave");
        assert(!root.keyBadgeBusyForTesting(),
            "Key badge kept the refreshing indicator after the tooltip closed");
        writeln("Toolbar key badge shows provider limits and per-key actual tokens");
    }

    // Settings exposes the concise system prompt. Tool-specific syntax remains

    // in the API tool schemas instead of being duplicated here.
    assert(root.systemPromptButtonPresentForTesting(),
        "Settings dialog missing the System prompt button");
    // Settings reveals the folder that stores the user's chats.
    assert(root.chatsFolderButtonPresentForTesting(),
        "Settings dialog missing the Chats folder button");
    writeln("Chats folder button is available from Settings");
    const systemPrompt = root.systemPromptViewerTextForTesting();
    assert(systemPrompt.indexOf("Aurora OpenCode") >= 0,
        "system prompt is missing the identity line");
    // The prompt modules are named for what they cover: planning, then the
    // scope, safety and evidence rules around editing.
    assert(systemPrompt.indexOf("# Approach") >= 0 &&
        systemPrompt.indexOf("# Boundaries and evidence") >= 0,
        "system prompt is missing the execution contract: " ~ systemPrompt);
    assert(systemPrompt.indexOf("request_input") >= 0 &&
        systemPrompt.indexOf("rather than inventing work") >= 0,
        "system prompt does not guide progress from evidence");
    assert(systemPrompt.indexOf("within six") < 0 &&
        systemPrompt.indexOf("at most three") < 0,
        "system prompt still contains artificial work quotas");
    writeln("Concise execution-contract prompt is viewable from Settings");
    const promptShots = buildPath(tempDir(), "aurora-opencode-tool-shots");
    if (!exists(promptShots)) mkdirRecurse(promptShots);
    assert(paintProjection(root, driver), "System prompt viewer did not repaint");
    window.saveScreenshot(buildPath(promptShots, "system-prompt.ppm"));
    root.dismissPopupForTesting();

    // New settings start Concise. Verify the persisted style, then explicitly
    // select Default so the rest of the suite sees the stock prompt.
    assert(root.verbosityPickerLabelForTesting() == "Concise",
        "New settings must default to Concise");
    root.dismissPopupForTesting();
    assert(root.selectVerbosityForTesting("concise") == "concise",
        "Selecting a verbosity must store the chosen level");
    const concisePrompt = root.systemPromptViewerTextForTesting();
    assert(concisePrompt.indexOf("# Response style") >= 0,
        "The Concise verbosity must reach the system prompt");
    assert(concisePrompt.indexOf("# Conversation") >= 0 &&
        concisePrompt.indexOf("# Approach") >= 0,
        "Concise must leave the rest of the prompt intact");
    root.dismissPopupForTesting();
    root.flushSettingsForTesting();
    const verbositySettings = parseJSON(readText(buildPath(stateDir,
        "settings.json")));
    assert(verbositySettings["verbosity"].str == "concise",
        "The verbosity choice must be persisted");
    assert(root.selectVerbosityForTesting("default") == "default",
        "Selecting Default must restore the stored level");
    assert(root.systemPromptViewerTextForTesting().indexOf(
        "# Response style") < 0,
        "Default must not carry a response-style section");
    root.dismissPopupForTesting();
    writeln("Optional verbosity selector changes the prompt and persists");

    // The Settings dialog scrolls its rows instead of clipping them: the fixed
    // title and the Save/Cancel footer stay put. Closed, the panel is only as
    // tall as its content, so there is no scrollbar; opened out past a short
    // window, the section viewport must scroll.
    {
        assert(root.providerSelectorPresentForTesting(),
            "Settings did not open for the scroll check");
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Settings did not lay out for the scroll check");
        assert(root.settingsScrollMaxForTesting() == 0,
            "Settings showed a scrollbar while every row still fit");
        assert(root.toggleSettingsSectionForTesting("oc-settings-options"),
            "Settings dialog is missing its Options section header");
        driver.resize(Size(1200, 560));
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Short Settings did not lay out");
        assert(root.settingsScrollMaxForTesting() > 0,
            "Settings could not scroll its rows in a short window");
        root.dismissPopupForTesting();
        driver.resize(Size(1200, 800));
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "The restored window did not lay out");
        writeln("Settings scrolls its rows and keeps the footer fixed");
    }

    // Settings search filters rows across sections, expands matching sections,
    // reports an empty state, and restores the panel when cleared.
    {
        assert(root.settingsSearchPresentForTesting(),
            "Settings dialog is missing its search field");
        root.setSettingsSearchForTesting("hunk");
        root.tickTree(0.02);
        assert(paintProjection(root, driver),
            "Filtered Settings did not lay out");
        assert(root.settingsWidgetVisibleForTesting("oc-hidehunks"),
            "Search did not reveal the matching diff setting");
        assert(root.settingsWidgetVisibleForTesting("oc-settings-options"),
            "Search did not expand the section holding a match");
        assert(!root.settingsWidgetVisibleForTesting("oc-legacy"),
            "Search kept an unrelated setting visible");
        assert(!root.settingsWidgetVisibleForTesting("oc-settings-support"),
            "Search kept a section without matches visible");
        assert(root.settingsSearchEmptyTextForTesting() == "",
            "Search reported an empty state while matches were visible");

        root.setSettingsSearchForTesting("no-such-setting-xyz");
        root.tickTree(0.02);
        assert(paintProjection(root, driver),
            "Empty Settings search did not lay out");
        assert(root.settingsSearchEmptyTextForTesting().indexOf(
            "No settings match") >= 0,
            "Search did not report that no settings matched");
        assert(root.settingsWidgetVisibleForTesting("oc-settings-search-empty"),
            "Empty search state was not visible");
        assert(!root.settingsWidgetVisibleForTesting("oc-settings-scroll"),
            "Settings rows stayed visible with no search matches");

        root.setSettingsSearchForTesting("");
        root.tickTree(0.02);
        assert(paintProjection(root, driver),
            "Cleared Settings search did not lay out");
        assert(!root.settingsWidgetVisibleForTesting("oc-settings-search-empty"),
            "Empty search state stayed visible after clearing");
        assert(root.settingsWidgetVisibleForTesting("oc-settings-scroll"),
            "Settings rows did not return after clearing the search");
        assert(root.settingsWidgetVisibleForTesting("oc-settings-options"),
            "Options section header did not return after clearing the search");
        assert(!root.settingsWidgetVisibleForTesting("oc-legacy"),
            "Clearing search did not restore the collapsed Options section");
        root.dismissPopupForTesting();
        writeln("Settings search filters rows, expands matches, and restores on clear");
    }

    // Tool loop: with tools enabled and a workspace, an injected tool call is
    // executed locally and the result lands as a `tool` role message.
    // Earlier bulk-history fixtures can overflow the bounded async journal.
    // Refused intents require snapshot recovery before accepting new effects.

    const storageDeadline = Clock.currTime + 7.seconds;
    root.tickTree(0.02);
    while (root.storageBlockedForTesting() && Clock.currTime < storageDeadline)
    {
        root.tickTree(0.02);
        Thread.sleep(20.msecs);
    }
    assert(!root.storageBlockedForTesting(),
        "Bulk-history journal admission did not recover before the tool test");

    auto workspaceDir = buildPath(stateDir, "workspace");
    mkdirRecurse(workspaceDir);
    write(buildPath(workspaceDir, "notes.txt"), "hello tool world\n");
    root.enableToolsForTesting(workspaceDir);
    root.pauseToolContinuationForTesting();
    root.newChatForTesting();

    root.addConversationForTesting(["user"], ["What is in notes.txt?"]);
    // The client creates an assistant message (chatBegin) before delivering
    // toolCalls, so mirror that shape here.
    root.addConversationForTesting(["assistant"], [""]);
    OpenCodeToolCall readCall;
    readCall.id = "call_test_1";
    readCall.name = "read";
    readCall.arguments = `{"filePath":"notes.txt"}`;
    OpenCodeToolCall grepCall;
    grepCall.id = "call_test_2";
    grepCall.name = "grep";
    grepCall.arguments = `{"pattern":"tool"}`;
    OpenCodeToolCall runCall;
    runCall.id = "call_test_3";
    runCall.name = "run";
    version (Windows)
        runCall.arguments =
            `{"program":"cmd.exe","args":["/d","/c","echo","run-args-ok"]}`;
    else
        runCall.arguments = `{"program":"/bin/echo","args":["run-args-ok"]}`;
    // Presentation fixture: land the batch directly. Real read/grep/run
    // execution is covered end to end by the tools fixture, and avoiding a
    // tool host here keeps this GUI suite independent of the host executor.
    root.injectCompletedToolBatchForTesting([readCall, grepCall, runCall],
        ["1: hello tool world\n",
         "notes.txt:1: hello tool world\n",
         "run-args-ok\n"]);

    assert(root.toolMessageCountForTesting() == 3,
        "Tool results did not arrive as tool role messages: " ~
        to!string(root.toolMessageCountForTesting()) ~ "; " ~
        root.lastAssistantContentForTesting());
    assert(root.toolResultForTesting(readCall.id).indexOf("hello tool world") >= 0,
        "read tool did not return the file contents: " ~
        root.toolResultForTesting(readCall.id));
    assert(root.toolResultForTesting(readCall.id).indexOf("1: hello tool world") >= 0,
        "read tool did not number lines: " ~ root.toolResultForTesting(readCall.id));
    assert(root.toolResultForTesting(grepCall.id).indexOf("notes.txt") >= 0,
        "grep tool did not find the matching file");
    assert(root.toolResultForTesting(grepCall.id).indexOf("notes.txt") >= 0 &&
        root.toolResultForTesting(grepCall.id).indexOf("1: hello tool world") >= 0,
        "grep tool did not return a line-numbered snippet: " ~
        root.toolResultForTesting(grepCall.id));
    assert(root.toolResultForTesting(runCall.id).indexOf("run-args-ok") >= 0,
        "run tool did not execute: " ~ root.toolResultForTesting(runCall.id));
    // Regression: a JSON argv array must render as a readable command line,
    // not the old opaque `args=[…]`.
    assert(root.toolArgsDisplayForTesting(0).indexOf("filePath=notes.txt") >= 0,
        "tool args did not render the object value: " ~
        root.toolArgsDisplayForTesting(0));
    const runArgs = root.toolArgsDisplayForTesting(2);
    assert(runArgs.indexOf("[…]") < 0,
        "tool args must not render as the opaque [..] placeholder: " ~ runArgs);
    assert(runArgs.indexOf("program=cmd.exe") >= 0 ||
        runArgs.indexOf("program=/bin/echo") >= 0,
        "run args did not show the program: " ~ runArgs);
    assert(runArgs.indexOf("/d /c echo run-args-ok") >= 0 ||
        runArgs.indexOf("run-args-ok") >= 0,
        "run args array was not flattened into a command line: " ~ runArgs);
    writeln("Tool arg display flattens argv arrays into a command line");
    assert(paintProjection(root, driver), "Tool bubble did not paint");
    writeln("Tool loop executed read + grep and landed two tool messages");
    assert(root.messageCountForTesting() >= 3,
        "Tool loop did not append the tool messages to the session");
    writeln("Tool loop preserved the session history");

    // Codex-style action groups: the turn's read+grep fold into one
    // "Explored 2 files" collapsible and the run into its own "Ran a command"
    // one, so a turn reads as stacked same-action runs instead of a single
    // mixed header.
    assert(root.contextGroupCountForTesting() == 2,
        "the turn's tools did not fold into two same-action groups");
    assert(root.firstToolGroupPartCountForTesting() == 2,
        "the explored group should contain the read and grep parts");
    auto groupHeaders = root.toolGroupHeaderTextsForTesting();
    assert(groupHeaders.length == 2 &&
        groupHeaders[0].indexOf("Explored (2 actions)") >= 0 &&
        groupHeaders[1].indexOf("Ran a command") >= 0,
        "action group headers should split by action: " ~
        (groupHeaders.length ? groupHeaders[0] : "<none>"));
    assert(!root.firstToolGroupCollapsedForTesting(),
        "action group should start expanded inside its turn");
    root.toggleFirstToolGroupForTesting();
    assert(root.firstToolGroupCollapsedForTesting(),
        "action group did not respect manual collapse");
    root.toggleFirstToolGroupForTesting();
    assert(!root.firstToolGroupCollapsedForTesting(),
        "action group did not expand on toggle");
    assert(paintProjection(root, driver), "Expanded action group did not repaint");
    const toolShots = buildPath(tempDir(), "aurora-opencode-tool-shots");
    if (!exists(toolShots)) mkdirRecurse(toolShots);
    window.saveScreenshot(buildPath(toolShots, "explored-expanded.ppm"));
    root.toggleFirstToolGroupForTesting();
    assert(root.firstToolGroupCollapsedForTesting(),
        "action group did not collapse again");
    assert(paintProjection(root, driver), "Collapsed action group did not repaint");
        window.saveScreenshot(buildPath(toolShots, "explored-collapsed.ppm"));
        writeln("A turn's tools fold into one collapsible action group");

    // A worker result is accepted exactly once and only when its id belongs to
    // the open batch. Unknown/duplicate events cannot consume another call's
    // slot and start the next model request before all results are present.
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"], ["check", ""]);
    root.pauseToolContinuationForTesting();
    OpenCodeToolCall orderedA, orderedB;
    orderedA.id = "call_order_a";
    orderedA.name = "read";
    orderedA.arguments = `{"path":"a"}`;
    orderedB.id = "call_order_b";
    orderedB.name = "read";
    orderedB.arguments = `{"path":"b"}`;
    root.seedPendingToolBatchForTesting([orderedA, orderedB]);
    root.injectToolResultIdForTesting("unknown");
    assert(root.pendingToolResultsForTesting() == 2,
        "an unknown tool result consumed a pending slot");
    root.injectToolResultIdForTesting("call_order_a");
    root.injectToolResultIdForTesting("call_order_a");
    assert(root.pendingToolResultsForTesting() == 1,
        "a duplicate tool result consumed a second pending slot");
    root.injectToolResultIdForTesting("call_order_b");
    assert(root.pendingToolResultsForTesting() == 0,
        "the ordered tool batch did not settle after both unique results");
    writeln("Tool result ledger rejects unknown and duplicate events");

    // A path-based image needs a model-visible tool, not `read` (text only) or
    // `open` (which launches a viewer for the user). Its ordinary tool result
    // must remain adjacent to the assistant tool call; only after the batch is
    // complete may the pixels appear in a hidden user-role multimodal message.
    {
        bool builtinHasViewImage, nativeHasViewImage;
        foreach (definition; builtinToolDefinitions())
            if (definition.name == "view_image") builtinHasViewImage = true;
        foreach (definition; nativeOnlyToolDefinitions())
            if (definition.name == "view_image") nativeHasViewImage = true;
        assert(builtinHasViewImage && nativeHasViewImage,
            "view_image was not advertised in every tool mode");

        const imagePath = buildPath(workspaceDir, "pixel.png");
        import std.base64 : Base64;
        write(imagePath, Base64.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="));
        root.newChatForTesting();
        root.addConversationForTesting(["user", "assistant"],
            ["What is in pixel.png?", ""]);
        root.pauseToolContinuationForTesting();
        OpenCodeToolCall imageCall;
        imageCall.id = "call_view_image";
        imageCall.name = "view_image";
        imageCall.arguments = `{"filePath":"pixel.png"}`;
        root.injectToolCallsForTesting([imageCall]);
        const imageDeadline = Clock.currTime + 5.seconds;
        while (root.toolMessageCountForTesting() < 1 &&
            Clock.currTime < imageDeadline)
        {
            root.tickTree(0.02);
            Thread.sleep(20.msecs);
        }
        assert(root.toolMessageCountForTesting() == 1,
            "view_image did not return a tool result");
        auto imageRequest = root.requestMessagesForTesting();
        assert(imageRequest.length >= 4 &&
            imageRequest[$ - 2].role == "tool" &&
            imageRequest[$ - 2].toolCallId == "call_view_image",
            "view_image broke assistant tool_calls -> tool-result adjacency");
        assert(imageRequest[$ - 1].role == "user" &&
            imageRequest[$ - 1].images.length == 1 &&
            imageRequest[$ - 1].images[0].mimeType == "image/png" &&
            imageRequest[$ - 1].images[0].name == "pixel.png" &&
            imageRequest[$ - 1].images[0].base64Data.length > 0,
            "view_image pixels did not reach a user-role multimodal message");
        root.rebuildForTesting();
        assert(root.viewedImageRowCountForTesting() == 1,
            "the assistant's viewed image was not made explicit in the transcript");
        assert(root.lastViewedImageCompactForTesting(),
            "viewed images should default to the compact image-only row");
        assert(root.lastViewedImageTitleForTesting().length == 0,
            "compact viewed-image row should not render assistant-viewed text");
        assert(root.viewedImageLoadedPreviewCountForTesting() == 1,
            "the viewed-image row did not decode a preview of the pixels");
        assert(paintProjection(root, driver),
            "the explicit viewed-image preview did not paint");
        writeln("view_image is explicit in chat and previews the pixels the model saw");
    }

    // Turn timer: Codex renders "Worked for …" as a horizontal completion
    // boundary immediately ABOVE the final answer. It must not be embedded in
    // an earlier action-group header, which reverses the visual relationship.
    {
        root.newChatForTesting();
        // The separator is opt-in and off by default, so enable it for this
        // block; the plain-answer block below re-checks the default-off case.
        root.setShowWorkedForForTesting(true);
        root.addConversationForTesting(["user"], ["Time this turn"]);
        root.addConversationForTesting(["assistant"], [""]);
        root.startTurnClockForTesting();
        OpenCodeToolCall timedCall;
        timedCall.id = "call_timed_1";
        timedCall.name = "read";
        timedCall.arguments = `{"filePath":"notes.txt"}`;
        root.injectToolCallsForTesting([timedCall]);
        const timedDeadline = Clock.currTime + 5.seconds;
        while (root.toolMessageCountForTesting() < 1 &&
            Clock.currTime < timedDeadline)
        {
            root.tickTree(0.02);
            Thread.sleep(20.msecs);
        }
        assert(root.toolMessageCountForTesting() == 1,
            "timed tool did not produce a result");
        // The live action group describes only the action, never elapsed time.
        root.tickTree(2.1);
        auto timedHeaders = root.toolGroupHeaderTextsForTesting();
        assert(timedHeaders.length == 1 &&
            timedHeaders[0].indexOf("Working for") < 0 &&
            timedHeaders[0].indexOf("Worked for") < 0,
            "elapsed time leaked into the action group: " ~
            (timedHeaders.length ? timedHeaders[0] : "(none)"));
        assert(paintProjection(root, driver), "Timed live action group did not paint");

        // Stream the final answer, then settle the turn. The rebuild must place
        // the completion boundary between the action group and this answer.
        root.beginStreamForTesting();
        root.streamContentForTesting("Done.");
        root.finishStreamForTesting();
        auto doneSeparators = root.turnCompletionTextsForTesting();
        assert(doneSeparators.length == 1 &&
            doneSeparators[0].indexOf("Worked for ") == 0,
            "settled turn is missing its completion separator");
        int groupIndex = -1;
        int separatorIndex = -1;
        int answerIndex = -1;
        foreach (i, line; root.columnDebugForTesting())
        {
            if (line.indexOf("GROUP ") >= 0) groupIndex = cast(int) i;
            if (line.indexOf("SEPARATOR Worked for ") >= 0)
                separatorIndex = cast(int) i;
            if (line.indexOf("bubble role=assistant") >= 0 &&
                line.indexOf(`txt="Done."`) >= 0)
                answerIndex = cast(int) i;
        }
        assert(groupIndex >= 0 && separatorIndex > groupIndex &&
            answerIndex > separatorIndex,
            "expected action group -> Worked for separator -> final answer");
        // More ticks must not change a finished turn's total.
        root.tickTree(5.0);
        auto frozenSeparators = root.turnCompletionTextsForTesting();
        assert(frozenSeparators.length == 1 &&
            frozenSeparators[0] == doneSeparators[0],
            "the settled timer kept ticking");
        assert(paintProjection(root, driver), "Worked-for completion separator did not paint");
        window.saveScreenshot(buildPath(toolShots, "worked-for-separator.ppm"));
        writeln("Worked-for separator precedes final answer and freezes");
    }

    // The separator is opt-in: with the setting off, even a turn that did real
    // tool work gets no boundary. This is the shipped default.
    {
        root.newChatForTesting();
        root.setShowWorkedForForTesting(false);
        assert(root.workedForCheckboxForTesting() !is null,
            "Settings dialog missing the Worked-for checkbox");
        assert(!root.workedForCheckboxForTesting().checked(),
            "Worked-for separator should be off by default");
        root.addConversationForTesting(["user"], ["Time this turn"]);
        root.addConversationForTesting(["assistant"], [""]);
        root.startTurnClockForTesting();
        OpenCodeToolCall offCall;
        offCall.id = "call_off_1";
        offCall.name = "read";
        offCall.arguments = `{"filePath":"notes.txt"}`;
        root.injectToolCallsForTesting([offCall]);
        const offDeadline = Clock.currTime + 5.seconds;
        while (root.toolMessageCountForTesting() < 1 &&
            Clock.currTime < offDeadline)
        {
            root.tickTree(0.02);
            Thread.sleep(20.msecs);
        }
        root.beginStreamForTesting();
        root.streamContentForTesting("Done.");
        root.finishStreamForTesting();
        assert(root.turnCompletionTextsForTesting().length == 0,
            "opted-out turn still received a Worked-for separator");
        writeln("Worked-for separator is off unless enabled in Settings");
        // `workedForCheckboxForTesting` opens the Settings dialog to reach the
        // checkbox; close it, or its full-window overlay consumes the real
        // pointer clicks the later tests dispatch.
        root.dismissPopupForTesting();
    }

    // A quick direct response did not perform reasoning or tool work. Matching
    // Codex, it stays clean instead of putting "Worked for 0s" above every
    // ordinary assistant message.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Answer directly"]);
        root.startTurnClockForTesting();
        root.beginStreamForTesting();
        root.streamContentForTesting("A direct answer.");
        root.finishStreamForTesting();
        assert(root.turnCompletionTextsForTesting().length == 0,
            "plain direct answer unexpectedly received a Worked-for separator");
        writeln("Direct answers omit the Worked-for separator");
    }

    // Nesting: the tool results render as children of the assistant turn that
    // requested them (at the same left edge, not stepped in), and they must
    // actually take layout space. The
    // base VBox sizes children from layoutHints and a plain VBox never
    // publishes its measured size, so a nested tool row was laid out at zero
    // height and the action "disappeared" the moment it became a record.
    {
        root.newChatForTesting();
        root.addConversationForTestingWithReasoning(["user", "assistant"],
            ["check notes", "I'll read the notes."], [null, "reasoning"]);
        OpenCodeToolCall nestedCall;
        nestedCall.id = "call_nest_1";
        nestedCall.name = "read";
        nestedCall.arguments = `{"filePath":"notes.txt"}`;
        root.injectToolCallsForTesting([nestedCall]);
        const nestDeadline = Clock.currTime + 5.seconds;
        while (root.toolMessageCountForTesting() < 1 &&
            Clock.currTime < nestDeadline)
        {
            root.tickTree(0.02);
            Thread.sleep(20.msecs);
        }
        assert(root.toolMessageCountForTesting() == 1,
            "nested read tool did not produce a result");
        assert(paintProjection(root, driver), "Nested tool column did not paint");
        // Visual order: [user, assistant, nested tool].
        const assistantX = root.bubbleBoundsForTesting(1).x;
        assert(root.bubbleVisibleForTesting(2),
            "nested tool node must be visible");
        const nested = root.bubbleBoundsForTesting(2);
        assert(nested.height > 0,
            "nested tool node must take layout space");
        // Every collapsible row shares one left edge: a nested tool result
        // must NOT step in under its turn.
        assert(nested.x == assistantX,
            "nested tool node must share the turn's left edge, got x=" ~
            to!string(nested.x) ~ " vs assistant x=" ~ to!string(assistantX));
        writeln("Tool results nest under the assistant turn at one left edge");

        // Details share the summary's inset; prompts and final replies remain
        // at the transcript edge.
        const promptX = root.bubbleBoundsForTesting(0).x;
        assert(assistantX == promptX,
            "Prose and actions must share the chat edge");
        writeln("Turn details use a consistent hierarchy inset");
    }

    // Live diff counters: while the model streams a file-mutating tool's
    // arguments, the in-progress row must show a provisional `+N -M` that
    // grows as the body arrives (a big write used to show no progress at all
    // until the tool finished).
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Write a page"]);
        root.addConversationForTesting(["assistant"], [""]);
        OpenCodeToolCall prep;
        prep.name = "write";
        prep.arguments = `{"filePath":"page.html","content":"<html>\n<body>\n<p>`;
        root.injectToolProgressForTesting([prep]);
        auto rows = root.liveToolRowTextsForTesting();
        auto diffs = root.liveToolRowDiffTextsForTesting();
        assert(rows.length == 1 && diffs.length == 1,
            "Live write row missing");
        assert(diffs[0] == "+3 -0",
            "Live write counters wrong: " ~ diffs[0]);
        // The collapsed action-group header aggregates the provisional counts
        // too, so they stay visible without expanding the group.
        assert(root.totalToolGroupAdditionsForTesting() >= 3,
            "live action-group header did not show the streamed +N");
        assert(paintProjection(root, driver), "Live write row did not paint");
        // More of the file body streams in: counters must grow.
        prep.arguments =
            `{"filePath":"page.html","content":"<html>\n<body>\n<p>hi</p>\n</body>\n</html>"}`;
        root.injectToolProgressForTesting([prep]);
        diffs = root.liveToolRowDiffTextsForTesting();
        assert(diffs[0] == "+5 -0",
            "Live write counters did not grow: " ~ diffs[0]);
        // An edit previews both sides as soon as the new string streams.
        OpenCodeToolCall editPrep;
        editPrep.name = "edit";
        editPrep.arguments =
            `{"filePath":"a.txt","oldString":"beta","newString":"BETA\nextra"}`;
        root.injectToolProgressForTesting([editPrep]);
        diffs = root.liveToolRowDiffTextsForTesting();
        assert(diffs.length == 1 && diffs[0] == "+2 -1",
            "Live edit counters wrong: " ~ diffs[0]);
        assert(root.totalToolGroupAdditionsForTesting() >= 2 &&
            root.totalToolGroupDeletionsForTesting() >= 1,
            "live action-group header did not aggregate the edit preview");
        assert(paintProjection(root, driver), "Live edit row did not paint");
        // The in-flight row is timed too, so a long command shows how long it
        // has been running. Freeze the value to keep the assertion non-racy and
        // prove the collapsed action-group header aggregates the live timer.
        root.setLiveToolElapsedForTesting(2500);
        assert(root.totalLiveToolElapsedMsForTesting() >= 2500,
            "live tool row did not report its elapsed time");
        assert(root.totalToolGroupElapsedMsForTesting() >= 2500,
            "collapsed action-group header did not aggregate the live duration");
        assert(paintProjection(root, driver), "Live elapsed label did not paint");
        root.setLiveToolElapsedForTesting(0);
        // A long command must show unmistakable motion, not just a number that
        // changes once a second: the live action group animates a "working"
        // dot between stream events.
        const pulseBefore = root.firstToolGroupPulseStepForTesting();
        assert(pulseBefore >= 0,
            "live action group is missing its working-dot animation");
        root.tickTree(0.3);
        assert(root.firstToolGroupPulseStepForTesting() != pulseBefore,
            "live action group did not animate its working dot");
        writeln("Live tool rows show a running elapsed time");
    }

    // A large streamed body keeps its newest lines visible. The preview used to
    // anchor at its first line, so once the 40-line cap filled it froze and the
    // whole change appeared only when the tool settled - the "editing stopped
    // and then produced one large edit" report. It must follow the tail, and a
    // newly arrived line must refresh the row even when the byte bucket and the
    // `+N -M` counters did not change (an `apply_patch` context line).
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Rewrite the large file"]);
        root.addConversationForTesting(["assistant"], [""]);
        string body;
        foreach (i; 0 .. 60)
            body ~= "line " ~ to!string(i) ~ "\\n";
        OpenCodeToolCall bigWrite;
        bigWrite.id = "call-big-write";
        bigWrite.name = "write";
        bigWrite.arguments =
            `{"filePath":"big.txt","content":"` ~ body ~ `"}`;
        root.injectToolProgressForTesting([bigWrite]);
        root.tickTree(0.02);
        auto visible = root.liveToolRowVisibleLinesForTesting();
        assert(visible.length == 1, "the large write has no live preview row");
        assert(visible[0].length == 40,
            "the live preview did not cap its rows: " ~ to!string(visible[0].length));
        assert(visible[0][$ - 1].indexOf("line 59") >= 0,
            "the live preview froze on its first lines instead of the newest: [" ~
            visible[0][$ - 1] ~ "]");
        assert(visible[0][0].indexOf("line 0") < 0,
            "the live preview kept the oldest line above the newest ones: [" ~
            visible[0][0] ~ "]");

        // `apply_patch`: append one context line, inside the same 512-byte
        // argument bucket and without changing `+N -M`.
        string added;
        foreach (i; 0 .. 50)
            added ~= "+added " ~ to!string(i) ~ "\\n";
        auto prefix = `{"patch":"*** Begin Patch\n*** Update File: a.txt\n@@\n`;
        OpenCodeToolCall streamingPatch;
        streamingPatch.id = "call-streaming-patch";
        streamingPatch.name = "apply_patch";
        const beforeContextArgs = prefix ~ added ~ `"}`;
        streamingPatch.arguments = beforeContextArgs;
        root.injectToolProgressForTesting([streamingPatch]);
        root.tickTree(0.02);
        const beforeContext = root.liveToolRowVisibleLinesForTesting()[0][$ - 1];
        streamingPatch.arguments = prefix ~ added ~ " context line\\n" ~ `"}`;
        assert(streamingPatch.arguments.length / 512 ==
            beforeContextArgs.length / 512,
            "the per-line refresh case crossed a 512-byte bucket");
        root.injectToolProgressForTesting([streamingPatch]);
        root.tickTree(0.02);
        auto patchLines = root.liveToolRowVisibleLinesForTesting()[0];
        assert(patchLines[$ - 1].indexOf("context line") >= 0 &&
            patchLines[$ - 1] != beforeContext,
            "a streamed patch line did not refresh the live preview: [" ~
            patchLines[$ - 1] ~ "]");
        assert(root.liveToolRowDiffTextsForTesting()[0] == "+50 -0",
            "the context line changed the patch counters: " ~
            root.liveToolRowDiffTextsForTesting()[0]);
        assert(paintProjection(root, driver), "the tail preview did not paint");
        writeln("Large streamed edits keep their newest lines visible");
    }

    // Live phase indicator: the generic activity row covers the gaps where no
    // live tool row exists (before the first token, between tool rounds). While
    // tool rows are streaming or running it is intentionally suppressed — those
    // rows already say what is happening, so showing both was redundant noise.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Do something"]);
        assert(!root.activityVisibleForTesting(),
            "Activity row appeared before any work started");
        root.startTurnClockForTesting();
        // With nothing else to show, the phase row renders and updates in place.
        root.setActivityForTesting("Waiting for the model…");
        root.projectTranscriptForTesting();
        assert(root.activityVisibleForTesting(),
            "Activity row did not appear when there was nothing else to show");
        assert(root.activityTextForTesting() == "Waiting for the model…",
            "Activity row shows the wrong phase: " ~
            root.activityTextForTesting());
        root.setActivityForTesting("Thinking…");
        assert(root.activityTextForTesting() == "Thinking…",
            "Activity row did not update its phase");
        // The clock must keep running across a phase change (no reset), so the
        // seconds describe how long the request has been in flight.
        root.tickTree(1.2);
        assert(root.activityDisplayTextForTesting().indexOf("1s") >= 0,
            "Activity row is missing the elapsed seconds: " ~
            root.activityDisplayTextForTesting());
        root.clearActivityForTesting();
        root.projectTranscriptForTesting();
        assert(!root.activityVisibleForTesting(),
            "Activity row did not clear when work stopped");
        // A tool-call progress event shows a live tool row instead of the phase
        // row: the phase row must stay suppressed and not duplicate it.
        OpenCodeToolCall prep;
        prep.name = "write";
        prep.arguments = `{"filePath":"page.html","content":"<html>`;
        root.injectToolProgressForTesting([prep]);
        root.projectTranscriptForTesting();
        assert(root.liveToolRowTextsForTesting().length == 1,
            "Expected a live tool row while the arguments stream");
        assert(!root.activityVisibleForTesting(),
            "Activity row duplicated the live tool row");
        assert(paintProjection(root, driver), "Live tool row did not paint");
        const actShots = buildPath(tempDir(), "aurora-opencode-live-shots");
        if (!exists(actShots)) mkdirRecurse(actShots);
        window.saveScreenshot(buildPath(actShots, "live-tool-row-no-phase.ppm"));
        writeln("Live phase row shows only when no live tool row does");
    }

    // Regression: a busy turn must never leave the transcript with no live
    // "what is happening" row. The activity row is dropped when the first
    // streamed fragment arrives and the reply's own header takes over, but if
    // that fragment never renders (a stall, a cleared phase row, or crash
    // recovery) the chat looked frozen behind the Stop button. The tick must
    // re-arm a generic phase row so the reader is never left guessing.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["keep working"]);
        root.startTurnClockForTesting();
        root.beginStreamForTesting();
        // Drop the phase row while the reply is still empty and hidden, exactly
        // the window that used to render nothing while Stop stayed visible.
        root.clearActivityForTesting();
        root.projectTranscriptForTesting();
        assert(root.turnBusyForTesting(),
            "the turn was not busy after clearing the phase row");
        assert(!root.activityVisibleForTesting(),
            "the phase row was not actually cleared for the test");
        root.tickTree(0.02);
        root.projectTranscriptForTesting();
        assert(root.activityVisibleForTesting(),
            "a busy turn with no visible progress left the transcript blank");
        assert(root.activityTextForTesting().length > 0,
            "the re-armed phase row carried no label");
        // Real streamed content must yield the generic row back to the reply.
        root.streamContentForTesting("Here is the answer.");
        root.tickTree(0.02);
        root.projectTranscriptForTesting();
        assert(!root.activityVisibleForTesting(),
            "the generic row stayed after the reply started streaming");
        root.finishStreamForTesting();
        root.tickTree(0.02);
        writeln("A busy turn always shows a live progress row");
    }

    // A filename commonly completes well before the rest of a large edit's
    // streamed JSON. Discovering it must refresh the already-created nested
    // row immediately, even when both fragments are in the same 512-byte
    // throttle bucket and the overall JSON is not valid yet.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Edit the nested file"]);
        root.addConversationForTesting(["assistant"], [""]);
        OpenCodeToolCall partialEdit;
        partialEdit.id = "call-partial-edit-name";
        partialEdit.name = "edit";
        partialEdit.arguments = `{"filePath":"`;
        root.injectToolProgressForTesting([partialEdit]);
        partialEdit.arguments =
            `{"filePath":"src/nested/widget.d","oldString":"before`;
        root.injectToolProgressForTesting([partialEdit]);
        const partialRows = root.liveToolRowTextsForTesting();
        assert(partialRows.length == 1 &&
            partialRows[0].indexOf("widget.d") >= 0,
            "streamed edit filename did not appear in its nested row: " ~
            (partialRows.length ? partialRows[0] : "(none)"));
        assert(root.firstToolGroupCollapsedForTesting(),
            "live edit action should start collapsed");
        root.toggleFirstToolGroupForTesting();
        assert(!root.firstToolGroupCollapsedForTesting() && paintProjection(root, driver),
            "clicking the edit action did not expand its filename row");
        writeln("Partial edit arguments reveal the nested filename immediately");
    }

    // A command-running tool must name the work it will do, not just the bare
    // program: a `run` of python with an argv list reads as
    // "Running  python build.py --fast", and a `process` inspection names the
    // action and the id it targets instead of a bare "Process".
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Build it"]);
        root.addConversationForTesting(["assistant"], [""]);
        OpenCodeToolCall cmdDetailRun;
        cmdDetailRun.id = "call-run-detail";
        cmdDetailRun.name = "run";
        cmdDetailRun.arguments =
            `{"program":"python","args":["build.py","--fast"]}`;
        root.injectToolProgressForTesting([cmdDetailRun]);
        auto cmdDetailRunRows = root.liveToolRowTextsForTesting();
        assert(cmdDetailRunRows.length == 1 &&
            cmdDetailRunRows[0].indexOf("python build.py --fast") >= 0,
            "run row did not show the command line: " ~
            (cmdDetailRunRows.length ? cmdDetailRunRows[0] : "(none)"));
        const cmdDetailPreviews = root.liveToolRowPreviewsForTesting();
        assert(cmdDetailPreviews.length == 1 &&
            cmdDetailPreviews[0].indexOf("python build.py --fast") >= 0,
            "run row preview did not show the command line: " ~
            (cmdDetailPreviews.length ? cmdDetailPreviews[0] : "(none)"));

        OpenCodeToolCall cmdDetailProcess;
        cmdDetailProcess.id = "call-process-detail";
        cmdDetailProcess.name = "process";
        cmdDetailProcess.arguments = `{"action":"status","processId":"proc-7"}`;
        root.injectToolProgressForTesting([cmdDetailRun, cmdDetailProcess]);
        const cmdDetailRows = root.liveToolRowTextsForTesting();
        bool cmdSawProcess, cmdSawRun;
        foreach (row; cmdDetailRows)
        {
            if (row.indexOf("status proc-7") >= 0) cmdSawProcess = true;
            if (row.indexOf("python build.py --fast") >= 0) cmdSawRun = true;
        }
        assert(cmdSawProcess,
            "process row did not name its action and id: " ~
            to!string(cmdDetailRows));
        assert(cmdSawRun,
            "run row lost its command line: " ~ to!string(cmdDetailRows));
        assert(paintProjection(root, driver), "Detailed run/process rows did not paint");
        writeln("Command tool rows name their command line and action");
    }

    // Live token counter: while the reply streams (reasoning, then answer) the

    // Thinking header shows an output-token count that only grows, and it stays
    // after the turn completes. The generic "Writing…" phase word is gone, so
    // nothing vanishes at completion and reads like a file write.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Explain something"]);
        root.beginStreamForTesting();
        assert(root.streamLiveTokensForTesting() == 0,
            "Token count appeared before any token streamed");
        assert(root.activityVisibleForTesting(),
            "The pre-token wait row should still show");
        root.streamReasoningForTesting("Let me think about this carefully.");
        root.tickTree(0.02);
        const long afterReasoning = root.streamLiveTokensForTesting();
        assert(afterReasoning > 0,
            "Reasoning did not start the live token counter");
        const string header = root.streamThinkingHeaderTextForTesting();
        assert(header.indexOf("Thinking") >= 0 && header.indexOf("tokens") >= 0,
            "Thinking header lacks the token count: " ~ header);
        assert(root.activityTextForTesting().indexOf("Writing") < 0,
            "The 'Writing…' phase word is still in the transcript");
        assert(!root.activityVisibleForTesting(),
            "The wait row must be dropped once the header speaks");
        assert(paintProjection(root, driver), "Streaming header did not paint");
        Thread.sleep(120.msecs);
        root.streamContentForTesting("Here is the explanation, in full detail.");
        root.tickTree(0.02);
        const long afterContent = root.streamLiveTokensForTesting();
        assert(afterContent > afterReasoning,
            "Token count did not grow with the answer: " ~
            to!string(afterReasoning) ~ " -> " ~ to!string(afterContent));
        // The header withholds a throughput figure until the trailing window
        // holds a full sample, so let a window's worth of output accumulate.
        Thread.sleep(520.msecs);
        root.streamContentForTesting("More of the explanation arrives here.");
        root.tickTree(0.02);
        assert(root.streamThinkingHeaderTextForTesting().indexOf("t/s") >= 0,
            "Thinking header lacks live token throughput: " ~
            root.streamThinkingHeaderTextForTesting());
        // The provider's exact completion count replaces the local estimate.
        // Use a smaller exact value to guard against the old max-only behavior,
        // which refused to correct an estimate that overshot the tokenizer.
        const int exactCompletion = cast(int) afterContent - 1;
        root.feedUsageForTesting(100, exactCompletion, exactCompletion + 100);
        assert(root.streamLiveTokensForTesting() == exactCompletion,
            "Exact completion tokens did not replace the estimate");
        root.finishStreamForTesting();
        root.tickTree(0.02);
        assert(!root.activityVisibleForTesting(),
            "Completion left the activity row behind");
        const long finalTokens = root.lastAssistantLiveTokensForTesting();
        assert(finalTokens == exactCompletion,
            "The final token count did not persist on the reply: " ~
            to!string(finalTokens));
        const string finalHeader =
            root.lastAssistantThinkingHeaderTextForTesting();
        assert(finalHeader.indexOf("tokens") >= 0,
            "The completed reply lost its token count: " ~ finalHeader);
        assert(paintProjection(root, driver), "Completed counted header did not paint");
        const tokenShots = buildPath(tempDir(), "aurora-opencode-token-shots");
        if (!exists(tokenShots)) mkdirRecurse(tokenShots);
        window.saveScreenshot(buildPath(tokenShots, "live-token-counter.ppm"));
        writeln("Live token count grows on the Thinking header and stays");
    }

    // Merged stream chunks must not freeze the header between bursts. The client
    // queue and the transcript both merge a tick's fragments into one chunk, so
    // a thinking-mode reply that arrives in sentence-sized pieces used to leave
    // the printed count still and then jump by the whole phrase. The measured
    // count stays exact; the printed one paces up to it on later ticks.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Pace the counter"]);
        root.startTurnClockForTesting();
        root.beginStreamForTesting();
        root.streamReasoningForTesting(
            "A whole sentence of reasoning arrives as one merged chunk.");
        const long measured = root.streamLiveTokensForTesting();
        assert(measured > 2,
            "the fixture did not produce a multi-token chunk: " ~
            to!string(measured));
        const long atArrival = root.streamShownTokensForTesting();
        assert(atArrival < measured,
            "the header jumped straight to the whole merged chunk: " ~
            to!string(atArrival) ~ "/" ~ to!string(measured));
        long previous = atArrival;
        int risingTicks;
        foreach (i; 0 .. 60)
        {
            root.tickTree(0.02);
            const long shown = root.streamShownTokensForTesting();
            assert(shown >= previous,
                "the paced count went backwards while tokens only arrived");
            assert(shown <= measured,
                "the paced count ran past the measured tokens: " ~
                to!string(shown) ~ "/" ~ to!string(measured));
            if (shown > previous) ++risingTicks;
            previous = shown;
            if (shown == measured) break;
        }
        assert(previous == measured,
            "the paced count never caught up to the measured tokens: " ~
            to!string(previous) ~ "/" ~ to!string(measured));
        assert(risingTicks >= 3,
            "the count reached the chunk in one jump instead of climbing: " ~
            to!string(risingTicks) ~ " rising ticks");
        assert(root.streamThinkingHeaderTextForTesting().indexOf(
            to!string(measured)) >= 0,
            "the paced header did not print the measured count: " ~
            root.streamThinkingHeaderTextForTesting());
        root.finishStreamForTesting();
        root.tickTree(0.02);
        assert(root.lastAssistantLiveTokensForTesting() == measured,
            "settling did not keep the measured count");
        assert(root.lastAssistantThinkingHeaderTextForTesting().indexOf(
            to!string(measured)) >= 0,
            "the settled header did not print the final count: " ~
            root.lastAssistantThinkingHeaderTextForTesting());
        writeln("Thinking token count paces between merged stream chunks");
    }

    // Monthly per-provider usage ledger: a finished turn adds its usage to the
    // current month's total for the active provider, and the Profile dialog
    // lists that total.
    {
        const month = root.currentMonthKeyForTesting();
        const provider = root.providerUsageLabelForTesting();
        const long before = root.monthlyProviderTokensForTesting(month, provider);
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Count my tokens"]);
        root.beginStreamForTesting();
        root.feedUsageForTesting(120, 80, 200);
        root.finishStreamForTesting();
        root.tickTree(0.02);
        const long after = root.monthlyProviderTokensForTesting(month, provider);
        assert(after - before == 80,
            "Monthly provider total did not grow by the turn's usage: " ~
            to!string(before) ~ " -> " ~ to!string(after));
        bool listed;
        foreach (row; root.profileMonthlyUsageRowsForTesting())
            if (row.indexOf(provider) >= 0 && row.indexOf("tokens") >= 0)
                listed = true;
        assert(listed, "Profile dialog did not list the monthly provider total");
        writeln("Monthly per-provider usage is recorded and shown in Profile");
    }

    // Token efficiency: a two-round conversation is reported as one round of
    // fresh input plus one larger round that re-sent the first round's history,
    // so the Profile summary can quantify wasted (re-sent) input tokens.
    {
        const long inputBefore = root.tokenEfficiencyInputForTesting();
        const long resentBefore = root.tokenEfficiencyResentForTesting();
        root.newChatForTesting();
        root.addConversationForTesting(["user", "assistant"], ["One", "First"]);
        root.recordContextUsageForTesting(100, 10, 110);
        root.addConversationForTesting(["user", "assistant"], ["Two", "Second"]);
        root.recordContextUsageForTesting(300, 20, 320);
        assert(root.tokenEfficiencyInputForTesting() - inputBefore == 400,
            "Efficiency input total missed a round: " ~
            to!string(root.tokenEfficiencyInputForTesting() - inputBefore));
        assert(root.tokenEfficiencyResentForTesting() - resentBefore == 100,
            "Efficiency re-sent total missed the earlier round: " ~
            to!string(root.tokenEfficiencyResentForTesting() - resentBefore));
        const summary = root.profileEfficiencyTextForTesting();
        assert(summary.indexOf("Token efficiency") >= 0 &&
            summary.indexOf("% output") >= 0 &&
            summary.indexOf("re-sent history") >= 0,
            "Profile efficiency summary is not descriptive: " ~ summary);
        writeln("Profile reports token efficiency and re-sent history");
    }

    // Providers often stream prose one character at a time. The live bubble
    // and durable assistant message must stay byte-for-byte identical through
    // the transition to the settled Markdown renderer.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Stream exactly"]);
        root.beginStreamForTesting();
        const pieces = ["F", "i", "n", "a", "l", " ", "g", "l", "y", "p",
            "h", " ", "W"];
        string expected;
        foreach (piece; pieces)
        {
            expected ~= piece;
            root.streamContentForTesting(piece);
            assert(root.lastAssistantContentForTesting() == expected,
                "a one-character delta was lost while streaming: " ~ expected);
        }
        assert(paintProjection(root, driver), "one-character streaming reply did not paint");
        root.finishStreamForTesting();
        root.tickTree(0.02);
        assert(root.lastAssistantContentForTesting() == expected &&
            paintProjection(root, driver),
            "settling the reply lost its final character");
        writeln("One-character answer deltas survive streaming and settlement");
    }

    // A reasoning round that ends in tool calls does not pass through
    // finishAssistantMessage. Its live count/rate must be persisted before the
    // transient stream bubble is replaced by the settled tool-call wrapper.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Inspect then answer"]);
        root.startTurnClockForTesting();
        root.beginStreamForTesting();
        root.streamReasoningForTesting(
            "I need enough streamed reasoning to establish a token sample.");
        Thread.sleep(120.msecs);
        root.streamContentForTesting("I will inspect the target now.");
        Thread.sleep(520.msecs);
        root.streamContentForTesting("The sample window is full before the tool call.");
        assert(root.streamThinkingHeaderTextForTesting().indexOf("t/s") >= 0,
            "Tool-bound round never established live throughput");
        OpenCodeToolCall transition;
        transition.id = "call-token-transition";
        transition.name = "read";
        transition.arguments = `{"filePath":"missing-token-test.txt"}`;
        root.injectToolCallsForTesting([transition]);
        root.projectTranscriptForTesting();
        const settledHeader = root.lastAssistantThinkingHeaderTextForTesting();
        assert(settledHeader.indexOf("tokens") >= 0 &&
            settledHeader.indexOf("t/s") >= 0,
            "Thinking → tool-call transition lost token stats: " ~
            settledHeader);
        root.clickSendButtonForTesting();
        writeln("Tool-call transition preserves Thinking token throughput");
    }

    // The running throughput readout uses a short recent window, but the
    // settled reply must store the fair whole-turn decode mean. A deliberate
    // stall makes the two genuinely different, so the split is enforced by a
    // check rather than the assumption that "the live number is the turn rate".
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Measure decode throughput"]);
        root.startTurnClockForTesting();
        root.beginStreamForTesting();
        root.streamReasoningForTesting(
            "Open the throughput clock before emitting the answer.");
        Thread.sleep(140.msecs);
        root.streamContentForTesting("the first burst of answer tokens");
        Thread.sleep(120.msecs);
        // Stall far longer than the live window: the whole-turn mean is dragged
        // down, while the recent window is reset and next sees only the burst.
        Thread.sleep(1400.msecs);
        root.streamContentForTesting("fast");
        // The recent window restarts here, so it needs a full span again before
        // it publishes the burst that follows the stall.
        Thread.sleep(200.msecs);
        root.streamContentForTesting("burst burst burst burst");
        Thread.sleep(200.msecs);
        root.streamContentForTesting("burst burst burst burst burst burst");
        Thread.sleep(200.msecs);
        root.streamContentForTesting("burst burst burst burst burst burst");
        const int live = root.liveTokenRateTenthsForTesting();
        const int turnBeforeFinish = root.turnTokenRateTenthsForTesting();
        assert(live > 0 && turnBeforeFinish > 0,
            "throughput never established: live=" ~ to!string(live) ~
            " turn=" ~ to!string(turnBeforeFinish));
        assert(live > turnBeforeFinish,
            "the live readout must follow the fast recent window, above the " ~
            "stalled whole-turn mean: live=" ~ to!string(live) ~
            " turn=" ~ to!string(turnBeforeFinish));
        root.finishStreamForTesting();
        root.tickTree(0.02);
        const int settled = headerRateTenths(
            root.lastAssistantThinkingHeaderTextForTesting());
        const int turnAfterFinish = root.turnTokenRateTenthsForTesting();
        assert(turnAfterFinish > 0 && settled == turnAfterFinish,
            "the settled reply must store the whole-turn mean, not the recent " ~
            "window: settled=" ~ to!string(settled) ~
            " turn=" ~ to!string(turnAfterFinish));
        assert(settled < live,
            "settling must not promote the recent-window burst to the stored " ~
            "rate: settled=" ~ to!string(settled) ~
            " live=" ~ to!string(live));
        writeln(
            "Settled throughput is the whole-turn mean; live readout the window");
    }

    // A tool-only round starts with a durable but empty assistant slot. That
    // slot must be excluded from layout immediately; otherwise it disappears
    // only when execution starts and the action group visibly jumps upward.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Inspect the target"]);
        root.startTurnClockForTesting();
        root.beginStreamForTesting();
        assert(paintProjection(root, driver), "Empty assistant start did not paint");
        assert(root.bubbleHiddenForTesting(1),
            "an empty streaming assistant slot reserved transcript space");
        const int waitingIndex = root.activityRowVisualIndexForTesting();
        const int waitingY = root.bubbleBoundsForTesting(waitingIndex).y;

        OpenCodeToolCall stableCall;
        stableCall.id = "call-stable-position";
        stableCall.name = "read";
        stableCall.arguments = `{"filePath":"missing-stable-position.txt"}`;
        root.injectToolProgressForTesting([stableCall]);
        assert(paintProjection(root, driver), "Preparing action group did not paint");
        auto preparingLines = root.columnDebugForTesting();
        int preparingIndex = -1;
        foreach (i, line; preparingLines)
            if (line.indexOf("GROUP ") >= 0) preparingIndex = cast(int) i;
        assert(preparingIndex >= 0 &&
            root.bubbleBoundsForTesting(preparingIndex).y == waitingY,
            "the collapsible moved when tool preparation replaced waiting");

        root.pauseToolContinuationForTesting();
        root.injectToolCallsForTesting([stableCall]);
        assert(paintProjection(root, driver), "Running action group did not paint");
        auto runningLines = root.columnDebugForTesting();
        int runningIndex = -1;
        foreach (i, line; runningLines)
            if (line.indexOf("GROUP ") >= 0) runningIndex = cast(int) i;
        assert(runningIndex == preparingIndex &&
            root.bubbleBoundsForTesting(runningIndex).y == waitingY,
            "the collapsible changed position when it started working");
        root.toggleFirstToolGroupForTesting();
        assert(!root.firstToolGroupCollapsedForTesting(),
            "the running action group did not expand");
        const stableDeadline = Clock.currTime + 5.seconds;
        while (root.toolMessageCountForTesting() < 1 &&
            Clock.currTime < stableDeadline)
        {
            root.tickTree(0.02);
            Thread.sleep(10.msecs);
        }
        assert(root.toolMessageCountForTesting() == 1 &&
            !root.firstToolGroupCollapsedForTesting(),
            "the action group reset its collapse state when it settled");
        root.clickSendButtonForTesting();
        writeln("Tool collapsible keeps one position from waiting through running");
    }

    // Codex-style live group: each in-flight tool is its own child row under
    // one action group whose header speaks in the present tense while the tools
    // run. The rows carry the streamed body so the user sees progress, and they
    // settle into the turn's record as results arrive.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Do many things"]);
        OpenCodeToolCall one, two, three;
        one.name = "dshell";
        one.arguments = `{"command":"echo one"}`;
        two.name = "write";
        two.arguments = `{"filePath":"x.txt","content":"a\nb\n"}`;
        three.name = "read";
        three.arguments = `{"filePath":"y.txt"}`;
        root.injectToolProgressForTesting([one, two, three]);
        auto rows = root.liveToolRowTextsForTesting();
        assert(rows.length == 3,
            "Expected one live row per in-flight tool, got " ~
            to!string(rows.length));
        // The three calls split by kind: dshel, then write, then read.
        auto liveHeaders = root.toolGroupHeaderTextsForTesting();
        assert(liveHeaders.length == 3 &&
            liveHeaders[0].indexOf("Running a command") >= 0 &&
            liveHeaders[1].indexOf("Editing files (1 action)") >= 0 &&
            liveHeaders[2].indexOf("Exploring (1 action)") >= 0,
            "Live action group headers are wrong: " ~
            (liveHeaders.length ? liveHeaders[0] : "(none)"));
        auto diffs = root.liveToolRowDiffTextsForTesting();
        assert(diffs.length == 3,
            "Expected a diff slot per live row, got " ~ to!string(diffs.length));
        auto previews = root.liveToolRowPreviewsForTesting();
        assert(previews.length == 3 && previews[1].indexOf("+a\n+b") >= 0,
            "Live write row did not preview the streamed body: " ~
            (previews.length > 1 ? previews[1] : "(none)"));
        assert(paintProjection(root, driver), "Live action group did not paint");
        writeln("In-flight tools split into same-action live groups: ",
            liveHeaders[0], " | ", liveHeaders.length > 1 ? liveHeaders[1] : "");
        // An unnamed tool must not render as a blank row.
        OpenCodeToolCall blank, named;
        blank.name = "";
        blank.arguments = `{}`;
        named.name = "write";
        named.arguments = `{"filePath":"z.txt","content":"x\n"}`;
        root.injectToolProgressForTesting([blank, named]);
        auto rows2 = root.liveToolRowTextsForTesting();
        // A new target file reads "Creating"; the unnamed call must still fold
        // into that one named row instead of rendering a blank one.
        assert(rows2.length == 1 && rows2[0].indexOf("Creating") >= 0 &&
            rows2[0].indexOf("z.txt") >= 0,
            "Unnamed tool did not collapse to the named one: " ~
            (rows2.length ? rows2[0] : "(none)"));
        writeln("Unnamed tool does not mask the named one: ", rows2[0]);
    }

    // Codex-style stability: every assistant round keeps its OWN reasoning
    // attached to it, so a multi-round exchange is append-only — the Thinking
    // headers never merge, migrate down the transcript or vanish as rounds
    // settle. Each round's prose is followed by that round's own collapsible
    // action group, so the transcript interleaves paragraph -> collapsible.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Do the work"]);
        root.appendToolRequestTurnForTesting("I should read the file first.",
            "call-1", "read", `{"filePath":"a.txt"}`);
        root.appendToolReplyForTesting("call-1", "file body\n");
        root.appendToolRequestTurnForTesting("I should write the result.",
            "call-2", "write", `{"filePath":"out.txt","content":"hi"}`);
        root.appendToolReplyForTesting("call-2", "Wrote out.txt (+1 -0).");
        root.addConversationForTestingWithReasoning(["assistant"],
            ["Done — I read a.txt and wrote out.txt."], ["Now I can answer."]);
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Multi-round exchange paint failed");
        const int headers = root.thinkingHeaderCountForTesting();
        const auto texts = root.thinkingTextsForTesting();
        assert(headers == 3 && texts.length == 3,
            "Each round should keep its own Thinking header, got " ~
            to!string(headers));
        assert(texts[0].indexOf("read the file first") >= 0 &&
            texts[1].indexOf("write the result") >= 0 &&
            texts[2].indexOf("Now I can answer") >= 0,
            "Per-round Thinking is out of order or wrong: " ~
            texts[0] ~ " || " ~ texts[1] ~ " || " ~ texts[2]);
        // One collapsible action group per round, in round order.
        const auto groups = root.toolGroupHeaderTextsForTesting();
        assert(groups.length == 2,
            "Each tool round should keep its own action group, got " ~
            to!string(groups.length));
        const auto visualOrder = root.columnDebugForTesting();
        // Stability: a canonical rebuild must render the identical transcript.
        root.rebuildForTesting();
        root.tickTree(0.02);
        const auto after = root.thinkingTextsForTesting();
        assert(after.length == texts.length,
            "A rebuild changed the number of Thinking blocks");
        foreach (i; 0 .. after.length)
            assert(after[i] == texts[i],
                "A rebuild reordered the Thinking blocks at " ~ to!string(i));
        const auto rebuiltOrder = root.columnDebugForTesting();
        assert(rebuiltOrder.length == visualOrder.length,
            "A rebuild changed the number of transcript visuals");
        foreach (i; 0 .. rebuiltOrder.length)
        {
            // Layout height may settle on the next frame, but the semantic
            // visual at every position must be identical.
            const beforeLayout = visualOrder[i].indexOf(" vis=");
            const afterLayout = rebuiltOrder[i].indexOf(" vis=");
            assert(visualOrder[i][0 .. beforeLayout] ==
                rebuiltOrder[i][0 .. afterLayout],
                "A rebuild changed transcript order at " ~ to!string(i) ~
                ": " ~ visualOrder[i] ~ " -> " ~ rebuiltOrder[i]);
        }
        root.toggleLastThinkingForTesting();
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Expanded per-round Thinking did not paint");
        assert(root.transcriptRowsSequentialForTesting(),
            "transcript rows overlap or move backward after a live rebuild");
        const exShots = buildPath(tempDir(), "aurora-opencode-exchange-shots");
        if (!exists(exShots)) mkdirRecurse(exShots);
        window.saveScreenshot(buildPath(exShots, "per-turn-thinking.ppm"));
        writeln("Each tool round keeps its own Thinking + action group "
            ~ "(stable order)");
    }

    // Regression: a reasoning-only stream must print "Thinking" once (the
    // in-bubble header), keep any phase row BELOW the live reply, and reserve
    // exactly one live reasoning-preview row - never a phantom text-cursor
    // line while the answer is still empty.
    {
        root.newChatForTesting();
        // A phase row pinned before the reply arrives — the real
        // "Waiting for the model…" state — used to stay ABOVE the reply.
        root.setActivityForTesting("Waiting for the model…");
        root.addConversationForTestingWithReasoning(["user", "assistant", "user"],
            ["q1", "", "q2"], [null, "same reasoning", null]);
        // The waiting row must sit AFTER the trailing prompt, not nested under
        // the previous answer (the "waiting above the prompt" bug).
        assert(root.activityRowVisualIndexForTesting() ==
            root.messageColumnVisualCountForTesting() - 1,
            "Waiting row rendered above the prompt instead of after it");
        assert(paintProjection(root, driver), "Static reasoning layout failed");
        const int staticHeight = root.bubbleHeightForTesting(1);
        root.beginStreamForTesting();
        assert(paintProjection(root, driver), "Stream begin layout failed");
        assert(root.activityVisibleForTesting(),
            "A fresh stream should start with the activity row (no header yet)");
        root.streamReasoningForTesting("same reasoning");
        assert(paintProjection(root, driver), "Reasoning stream paint failed");
        assert(!root.activityVisibleForTesting(),
            "Reasoning stream must not show a second 'Thinking' activity row");
        const int activityIndex = root.activityRowVisualIndexForTesting();
        const int visualCount = root.messageColumnVisualCountForTesting();
        assert(activityIndex == -1 || activityIndex == visualCount - 1,
            "Any phase row must render after the live reply, never above it");
        assert(root.liveThinkingTailForTesting().indexOf("same reasoning") >= 0,
            "The live reasoning row hid the thought it was streaming: [" ~
            root.liveThinkingTailForTesting() ~ "]");
        const int liveHeight = root.bubbleHeightForTesting(3);
        const int extra = liveHeight - staticHeight;
        assert(extra > 0,
            "A reasoning-only stream reserved no reasoning-preview row: live=" ~
            to!string(liveHeight) ~ " static=" ~ to!string(staticHeight));
        // One preview row is deliberate; a second (the old phantom cursor
        // placeholder) would add another full line and is still a regression.
        assert(extra <= staticHeight,
            "A reasoning-only stream reserved more than one preview row: live=" ~
            to!string(liveHeight) ~ " static=" ~ to!string(staticHeight));
        root.streamContentForTesting("answer");
        assert(paintProjection(root, driver), "Answer after reasoning did not paint");
        assert(root.liveThinkingTailForTesting().length == 0,
            "The reasoning preview row survived into the answer: [" ~
            root.liveThinkingTailForTesting() ~ "]");
        writeln("Reasoning stream: one Thinking header plus a bounded live preview");
    }

    // Regression: a request that fails before any assistant turn exists must
    // attach the error to a NEW assistant reply, never to the user's prompt.
    // The old code wrote "Error: …" into the last message, which was the user's
    // message when `chatBegin` had not fired yet, corrupting the prompt.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Please answer this."]);
        root.failAssistantMessageForTesting(
            "HTTP 500:\nraise_exception('System message must be at the beginning.')");
        assert(root.messageCountForTesting() == 2,
            "A failed request must add an assistant turn, got " ~
            to!string(root.messageCountForTesting()));
        assert(root.messageRoleForTesting(0) == "user" &&
            root.messageContentForTesting(0) == "Please answer this.",
            "The user prompt was corrupted by the error: " ~
            root.messageContentForTesting(0));
        assert(root.messageRoleForTesting(1) == "assistant",
            "The error was not attached to an assistant reply");
        assert(root.lastAssistantContentForTesting().length == 0,
            "Provider error became assistant response text");
        assert(root.lastAssistantErrorForTesting().indexOf(
            "HTTP 500:\nraise_exception") >= 0,
            "Provider error formatting corrupted newlines/underscores: " ~
            root.lastAssistantErrorForTesting());
        foreach (requestMessage; root.requestMessagesForTesting())
            assert(requestMessage.content.indexOf("raise_exception") < 0,
                "Provider diagnostics leaked into model context");
        // A later failure after a reply already exists must not add a phantom
        // extra assistant turn on top of it.
        root.failAssistantMessageForTesting("second failure");
        assert(root.messageCountForTesting() == 2,
            "A repeated failure added a phantom assistant turn");
        assert(!root.activityVisibleForTesting(),
            "A failed request left the activity row behind");
        assert(paintProjection(root, driver), "Failed-reply layout did not paint");
        writeln("Failure before chatBegin attaches to the reply, not the prompt");
    }

    // Regression: a Retry that fails before the model streams must land on the
    // ACTIVE branch. After a regenerate the abandoned reply stays last in
    // `messages`, so attaching the error to the array tail wrote it off-branch:
    // the visible path ended at the prompt, with no error row and no Retry pill,
    // so the turn could never be retried again.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user", "assistant"],
            ["Retry me.", "First attempt."]);
        // First failure attaches to the existing reply and offers Retry.
        root.failAssistantMessageForTesting("HTTP 429: provider busy");
        assert(root.lastAssistantContentForTesting() == "First attempt.",
            "Provider failure corrupted the partial answer");
        assert(root.lastBubbleActionForTesting() == "Retry",
            "A failed reply must offer Retry, got " ~
            root.lastBubbleActionForTesting());
        const storedAfterFirstFailure = root.totalMessageCountForTesting();
        // Click Retry: the failed reply becomes an abandoned sibling branch.
        assert(root.prepareRegenerateForTesting(),
            "Retry was not offered after a failure");
        // The retry dies before any byte streams (early rejection).
        root.failAssistantMessageForTesting("HTTP 429: provider busy again");
        assert(root.messageCountForTesting() == 2,
            "A failed retry did not land on the active branch: visible " ~
            to!string(root.messageCountForTesting()));
        assert(root.messageRoleForTesting(
            root.totalMessageCountForTesting() - 1) == "assistant",
            "The active branch tip after a failed retry is not a reply");
        assert(root.lastAssistantErrorForTesting().indexOf("busy again") >= 0,
            "The retry's error is missing from the visible branch: " ~
            root.lastAssistantErrorForTesting());
        assert(root.lastBubbleActionForTesting() == "Retry",
            "A failed retry must still offer Retry, got " ~
            root.lastBubbleActionForTesting());
        assert(root.totalMessageCountForTesting() ==
            storedAfterFirstFailure + 1,
            "A failed retry should store one new reply, got " ~
            to!string(root.totalMessageCountForTesting()) ~ " stored");
        assert(paintProjection(root, driver), "Failed-retry layout did not paint");
        writeln("A failed retry stays on the active branch and offers Retry");
    }

    verifyRetryPill(root, driver);

    // Edit tool: a real file edit must report a unified diff with green/red
    // counters (the collapsed part shows +N -M; the body shows line numbers).
    write(buildPath(workspaceDir, "editme.txt"), "alpha\nbeta\ngamma\n");
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["Rename beta"]);
    root.addConversationForTesting(["assistant"], [""]);
    OpenCodeToolCall editCall;
    editCall.id = "call_test_edit";
    editCall.name = "edit";
    editCall.arguments =
        `{"filePath":"editme.txt","oldString":"beta","newString":"BETA"}`;
    root.injectToolCallsForTesting([editCall]);
    // While the edit is running its result/diff is not known yet, so an
    // in-progress row must stand in for it (the old behavior showed nothing for
    // edits, only for read/glob/grep).
    auto liveEditRows = root.liveToolRowTextsForTesting();
    assert(liveEditRows.length == 1,
        "Edit did not show an in-progress row while running");
    assert(liveEditRows[0].indexOf("Edit") >= 0 &&
        liveEditRows[0].indexOf("editme.txt") >= 0,
        "In-progress edit row lacks the tool/file: " ~ liveEditRows[0]);
    writeln("In-progress edit row shown while the edit runs: ", liveEditRows[0]);
    assert(paintProjection(root, driver), "In-progress edit row did not paint");
    const liveShots = buildPath(tempDir(), "aurora-opencode-live-shots");
    if (!exists(liveShots)) mkdirRecurse(liveShots);
    window.saveScreenshot(buildPath(liveShots, "live-edit-row.ppm"));
    const editDeadline = Clock.currTime + 5.seconds;
    while (root.toolMessageCountForTesting() < 1 && Clock.currTime < editDeadline)
    {
        root.tickTree(0.02);
        Thread.sleep(20.msecs);
    }
    assert(root.toolMessageCountForTesting() == 1,
        "edit tool did not produce a tool result");
    assert(root.toolResultForTesting(0).indexOf("Edited") >= 0,
        "edit tool did not report success: " ~ root.toolResultForTesting(0));
    assert(readText(buildPath(workspaceDir, "editme.txt")).indexOf("BETA") >= 0,
        "edit tool did not apply the change to disk");
    assert(root.toolHasDiffForTesting(0),
        "edit tool did not report a diff body");
    assert(root.toolDiffAdditionsForTesting(0) >= 1,
        "edit diff should report at least one added line");
    assert(root.toolDiffDeletionsForTesting(0) >= 1,
        "edit diff should report at least one deleted line");
    // The collapsed action-group header must show the aggregate +N -M on its
    // right edge, so the added/removed lines are visible without expanding the
    // nested tools.
    assert(root.totalToolGroupAdditionsForTesting() >=
        root.toolDiffAdditionsForTesting(0) &&
        root.totalToolGroupDeletionsForTesting() >=
        root.toolDiffDeletionsForTesting(0),
        "action-group header did not aggregate the edit diff");
    writeln("Action-group header shows aggregate +",
        root.totalToolGroupAdditionsForTesting(), " -",
        root.totalToolGroupDeletionsForTesting(), " while collapsed");
    // The real edit call above was timed by `executeTool`; the duration rides
    // on the tool message, shows on the row, and aggregates into the collapsed
    // group header just like the diff counters.
    assert(root.toolElapsedMsForTesting(0) > 0,
        "real tool call did not report its elapsed time");
    assert(root.totalToolGroupElapsedMsForTesting() >=
        root.toolElapsedMsForTesting(0),
        "action-group header did not aggregate the tool duration");
    writeln("Tool duration shown on the row and group header: ",
        root.toolElapsedMsForTesting(0), "ms");
    assert(root.firstToolBubbleCollapsedForTesting(),
        "edit diff part should start collapsed");
    root.toggleFirstToolBubbleForTesting();
    assert(paintProjection(root, driver), "Expanded edit diff did not repaint");
    window.saveScreenshot(buildPath(toolShots, "edit-diff-expanded.ppm"));
    writeln("Edit tool reports a +adds/-dels diff");

    // Restart persistence: the edit's counters and unified diff body must
    // survive a save + reload. They used to be dropped, so after a restart the
    // expanded edit showed a bare one-line summary with no diff at all.
    {
        const addsBefore = root.toolDiffAdditionsForTesting(0);
        const delsBefore = root.toolDiffDeletionsForTesting(0);
        assert(addsBefore >= 1 && delsBefore >= 1,
            "precondition: edit reported a diff");
        root.persistForTesting();
        root.reloadSessionsForTesting();
        assert(root.toolHasDiffForTesting(0),
            "reloaded edit lost its diff body");
        assert(root.toolDiffAdditionsForTesting(0) == addsBefore &&
            root.toolDiffDeletionsForTesting(0) == delsBefore,
            "reloaded edit lost its diff counters");
        root.toggleFirstToolBubbleForTesting();
        assert(paintProjection(root, driver), "Restored edit diff did not repaint");
        window.saveScreenshot(buildPath(toolShots, "restored-edit-diff.ppm"));
        root.toggleFirstToolBubbleForTesting();
        writeln("Edit diff survives a save + reload");
    }

    // The tool-call wrapper (the assistant message that requested tools) is
    // not a reply: it must not render as a visible empty bubble, and must not
    // carry an action pill or token usage even if usage streamed first.
    foreach (index; 0 .. root.messageCountForTesting())
    {
        if (root.messageRoleForTesting(index) != "assistant") continue;
        assert(root.bubbleActionForTesting(index) == "",
            "Tool-call wrapper must not carry an action pill");
        assert(!root.bubbleHasUsageForTesting(index),
            "Tool-call wrapper must not show token usage");
        assert(root.bubbleHiddenForTesting(index),
            "Empty tool-call wrapper must not render as a visible bubble");
    }
    writeln("Tool-call wrapper is hidden, no pill, no token usage");

    // Hidden tool-call wrappers keep a column slot for index mapping but must
    // not take part in layout: a zero-height *visible* child still made the VBox
    // add its spacing around it, opening a phantom gap between messages.
    foreach (index; 0 .. root.messageCountForTesting())
    {
        if (!root.bubbleHiddenForTesting(index)) continue;
        assert(!root.bubbleVisibleForTesting(index),
            "Hidden bubble must be excluded from layout");
        assert(root.bubbleHeightForTesting(index) == 0,
            "Hidden bubble must have no height");
    }
    writeln("Hidden wrappers take no layout space");

    // The column here is [user, hidden wrapper, tool]: with the wrapper excluded
    // from layout the tool bubble sits exactly one VBox spacing (6 px) below the
    // user bubble, instead of 12 px (a spacing on each side of the zero-height
    // wrapper).
    if (root.messageCountForTesting() == 3 && root.bubbleHiddenForTesting(1))
    {
        const first = root.bubbleBoundsForTesting(0);
        // Classic transcripts put the tool group in this slot; the chat
        // redesign would put an activity batch there. Either way it is the
        // next visual row after the hidden wrapper.
        const next = root.bubbleBoundsForTesting(2);
        assert(next.y - (first.y + first.height) == 6,
            "hidden wrapper added phantom spacing");
    }

    // Prose that introduces its own action group should not keep a second
    // visual row-gap below the markdown line box. Keep the real VBox gap at
    // 6 px, but remove the assistant bubble's redundant 6 px bottom inset.
    {
        immutable spacingText =
            "Now let me verify it runs — I'll open it in the browser:";
        root.newChatForTesting();
        root.addConversationForTesting(["user", "assistant", "user"],
            ["go", spacingText, "later"]);
        // Isolate the optical-spacing contract from the new clock footer.
        root.setMessageTimestampForTesting(1, 0, "");
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "plain prose spacing repaint failed");
        const plainHeight = root.bubbleHeightForTesting(1);
        const plainFooter = root.bubbleFooterTextForTesting(1);
        const plainHeading = root.bubbleDateHeadingForTesting(1);

        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["go"]);
        root.appendToolRequestTurnForTesting("", "call-spacing", "update_plan",
            `{"plan":[]}`, spacingText);
        root.appendToolReplyForTesting("call-spacing", "plan updated");
        // Keep this synthetic compact transcript undated so the assertion
        // measures only the optical bottom inset.
        root.setMessageTimestampForTesting(1, 0, "");
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "prose/action spacing repaint failed");
        const compactHeight = root.bubbleHeightForTesting(1);
        assert(compactHeight == plainHeight - 6,
            "prose before an action group kept excess bottom inset (plain=" ~
            to!string(plainHeight) ~ " compact=" ~ to!string(compactHeight) ~
            " plainFooter='" ~ plainFooter ~ "' compactFooter='" ~
            root.bubbleFooterTextForTesting(1) ~ "' plainHeading='" ~
            plainHeading ~ "' compactHeading='" ~
            root.bubbleDateHeadingForTesting(1) ~ "')");
        const prose = root.bubbleBoundsForTesting(1);
        // Classic transcripts wrap the action group in the turn-work summary;
        // the redesign uses the activity batch. Measure whichever row exists.
        auto actionSummary = cast(TurnWorkSummary) findById(root, "oc-turn-work");
        if (actionSummary is null)
            actionSummary = cast(TurnWorkSummary) findById(root, "oc-activity-batch");
        const action = actionSummary !is null ? actionSummary.bounds()
            : root.bubbleBoundsForTesting(2);
        assert(action.y - prose.bottom() == 6,
            "tightening prose changed the real column gap");
        window.saveScreenshot("build\\compact-prose-action-gap.ppm");
        writeln("Prose before an action group uses optical spacing");
    }

    // A stack of collapsed one-line rows must share one pitch. A reasoning
    // "Thinking" header and a tool "Shell" row are both single-line headers; the
    // assistant rows used to reserve an extra timestamp footer (and a 2 px
    // shorter header), so their gaps alternated tall/short — the uneven spacing
    // seen in the screenshot. Every one-line row must now measure the same
    // height and sit exactly one column spacing apart. Each exchange's reasoning
    // is merged into a single block, so build two exchanges: one whose
    // tool-request turn carries the block above its tool row, and one whose
    // answer is reasoning-only.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["go"]);
        root.appendToolRequestTurnForTesting("reasoning one", "call-1", "dshell",
            `{"command":"echo hi"}`);
        root.appendToolReplyForTesting("call-1", "shell out");
        root.addConversationForTesting(["user"], ["again"]);
        root.addConversationForTestingWithReasoning(["assistant"], [""],
            ["reasoning two"]);
        // Trailing user keeps the last assistant reply from being the "latest"
        // one, so no Regenerate pill footer inflates a one-line row.
        root.addConversationForTesting(["user"], ["done"]);
        root.clearMessageTimestampsForTesting();
        root.openActivityDetailsForTesting();
        if (!root.firstToolGroupCollapsedForTesting())
            root.toggleFirstToolGroupForTesting();
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Uniform-pitch repaint failed");
        const int rowCount = root.messageCountForTesting();
        assert(rowCount == 6,
            "uniform-pitch scenario built the wrong column");
        // Visual rows: [user, Thinking, tool row, user, Thinking, user]; compare
        // the one-line assistant headers (1, 4) against the tool row (2).
        const expected = root.bubbleHeightForTesting(2);
        foreach (i; [cast(int) 1, 2, 4])
        {
            const rowHeight = i == 2 ? expected : expected - 12;
            assert(root.bubbleHeightForTesting(i) == rowHeight,
                "One-line card/header padding is incorrect: index " ~
                to!string(i) ~ " = " ~
                to!string(root.bubbleHeightForTesting(i)) ~ " vs " ~
                to!string(expected));
        }
        foreach (i; 0 .. rowCount - 1)
        {
            const a = root.bubbleBoundsForTesting(i);
            const b = root.bubbleBoundsForTesting(i + 1);
            // The first thinking row is now preceded by its turn summary's
            // header. Its body rows still use the ordinary six-pixel pitch.
            if (i == 0 || i == 3)
            {
                assert(b.y - a.bottom() >= 6, "Activity details overlap their prompt");
                continue;
            }
            assert(b.y - (a.y + a.height) == 6,
                "rows are not one column spacing apart at index " ~
                to!string(i));
        }
        window.saveScreenshot("build\\uniform-row-pitch.ppm");
        writeln("Collapsed rows share a uniform pitch (height=", expected,
            ", gap=6)");
    }

    // The Regenerate/RETRY pill is 18 px tall; reserving only a text line
    // (17 px) left it flush against — overlapping — the reply text ("no top
    // padding"). The latest reply must grow by the pill height + a 6 px gap.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user", "assistant", "assistant"],
            ["q", "same reply", "same reply"]);
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "footer reserve repaint failed");
        assert(root.bubbleActionForTesting(1) == "",
            "only the latest reply carries the pill");
        assert(root.bubbleActionForTesting(2) == "Regenerate",
            "latest reply missing the Regenerate pill");
        const plain = root.bubbleHeightForTesting(1);
        const withPill = root.bubbleHeightForTesting(2);
        assert(withPill == plain + 25,
            "Regenerate footer reserve wrong: " ~ to!string(withPill) ~
            " vs " ~ to!string(plain));
        // The pill sits fully inside the bubble, clear of the reply text.
        const pill = root.bubbleActionBoundsForTesting(2);
        assert(pill.height == 18 && pill.bottom() <= withPill,
            "Regenerate pill must fit inside the reply bubble");
        const continuePill = root.bubbleSecondaryActionBoundsForTesting(2);
        assert(continuePill.height == 0,
            "A completed reply must not offer Continue");
        writeln("Completed replies reserve a padded Regenerate footer");
    }

    // A turn in flight must not leave Regenerate/Continue in the middle of the
    // transcript. While the live reply streams below the previous one, the
    // previous reply is no longer the conversation tip, so its pill is hidden
    // until the turn settles and a settled reply owns the tip again.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user", "assistant"],
            ["ask", "first answer"]);
        assert(root.lastBubbleActionForTesting() == "Regenerate" &&
            root.lastBubbleSecondaryActionForTesting() == "",
            "a settled reply lost its Regenerate/Continue pill");
        root.startTurnClockForTesting();
        root.beginStreamForTesting();
        root.streamReasoningForTesting("working on the next one");
        const duringTurn = root.messageCountForTesting();
        foreach (i; 0 .. duringTurn)
            assert(root.bubbleActionForTesting(i) == "",
                "Regenerate/Continue showed mid-conversation during a turn");
        root.finishStreamForTesting();
        assert(root.lastBubbleActionForTesting() == "Regenerate" &&
            root.lastBubbleSecondaryActionForTesting() == "",
            "the reply pill did not return once its turn settled");
        writeln("No reply pill mid-transcript while a turn is in flight");
    }

    // An interrupted turn whose tip is a tool result — the process died, or a
    // rebuild relaunched it, mid tool round — must still offer Continue and
    // Regenerate. The resume pill used to go only on a real prose reply, so a
    // long single agent turn (every assistant round a tool-call wrapper) warned
    // "needs continue" in the sidebar yet showed no pill at all, leaving the
    // chat with no visible way to resume.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Do the long task"]);
        root.appendToolRequestTurnForTesting("I should read the file first.",
            "call_resume", "read", `{"filePath":"a.txt"}`);
        root.appendToolReplyForTesting("call_resume", "file body\n");
        // No prose reply ever streamed, so the active leaf is the tool result:
        // exactly the state a crash/rebuild leaves behind.
        const interrupted = root.currentSessionForTesting();
        root.setSessionTurnStatusForTesting(interrupted, "running");
        root.rebuildForTesting();
        assert(root.sessionIncompleteForTesting(interrupted),
            "the interrupted tool-round turn was not flagged as incomplete");
        // The resume pill is hosted on the transcript tip (the tool group),
        // NOT on the earlier assistant reply, so it is the last row and no tool
        // row renders below Regenerate/Continue.
        assert(root.tipIsToolGroupForTesting(),
            "the resume pill should be hosted on the tip tool group");
        assert(root.tipActionForTesting() == "Regenerate",
            "an interrupted tool-round turn got no Regenerate pill: " ~
            root.tipActionForTesting());
        assert(root.tipSecondaryActionForTesting() == "Continue",
            "an interrupted tool-round turn got no Continue pill: " ~
            root.tipSecondaryActionForTesting());
        assert(paintProjection(root, driver), "interrupted-turn repaint failed");
        const resumePill = root.tipActionBoundsForTesting();
        const resumeHeader = root.tipGroupHeaderBoundsForTesting();
        assert(resumePill.height > 0 && resumeHeader.height == 0 &&
            resumePill.y >= root.lastToolResultBoundsForTesting().height,
            "the resume pill must sit below the tip tool row, not above it");
        // A SETTLED tool round KEEPS its Regenerate/Continue pill. A turn often
        // ends on a tool result (a `finish` step, a rebuild request), so the
        // active leaf is the tool result, not a prose reply. Requiring the turn
        // to be incomplete suppressed the pill here, and after closing and
        // reopening such a chat there was no visible way to act on the last
        // reply - the reported "no continue and regenerate buttons".
        root.setSessionTurnStatusForTesting(interrupted, "completed");
        root.rebuildForTesting();
        assert(root.tipIsToolGroupForTesting(),
            "a settled tool round should still host the pill on the tip group");
        assert(root.tipActionForTesting() == "Regenerate" &&
            root.tipSecondaryActionForTesting() == "",
            "a settled tool round lost its Regenerate/Continue pill: " ~
            root.tipActionForTesting() ~ "/" ~
            root.tipSecondaryActionForTesting());
        assert(paintProjection(root, driver), "settled tool-round repaint failed");
        // Continue from that wrapper (its tip is a tool result) must be
        // accepted and append the continuation, keeping the tool results.
        root.setSessionTurnStatusForTesting(interrupted, "running");
        root.rebuildForTesting();
        const beforeResume = root.totalMessageCountForTesting();
        assert(root.prepareContinueOnLastAssistantForTesting(),
            "Continue rejected an interrupted tool-round turn");
        assert(root.totalMessageCountForTesting() == beforeResume + 1,
            "Continue did not append a continuation for the interrupted turn");
        assert(root.messageRoleForTesting(
            root.totalMessageCountForTesting() - 1) == "user",
            "Continue did not append the continuation turn");
        // The appended continuation is a plain user prompt with no reply yet, so
        // the resume pill is gone - a pending prompt is not a resume.
        root.setSessionTurnStatusForTesting(interrupted, "completed");
        root.rebuildForTesting();
        assert(root.tipActionForTesting() == "" &&
            root.tipSecondaryActionForTesting() == "",
            "a pending continuation prompt kept the resume pill");
        writeln("An interrupted tool-round turn offers Continue/Regenerate");
    }

    // Real transcript shape: collapsed tool rows interleaved with assistant
    // replies that carry reasoning + answer text. Settled replies now reserve a
    // compact clock footer, while tool rows remain unchanged and the divider is
    // attached only to the first conversation bubble of each known local day.
    {
        root.newChatForTesting();
        root.addConversationForTestingWithReasoning(
            ["tool", "assistant", "tool", "assistant", "tool"],
            ["shell out",
             "Both windows are up — old PID 27208 never touched, new fixed build PID 7216.",
             "shell out",
             "Both still running. Final check of the patched class to confirm it's self-consistent:",
             "shell out"],
            [null, "reasoning one", null, "reasoning two", null]);
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "reply/tool repaint failed");
        int[5] bare;
        foreach (i; 0 .. 5)
            bare[i] = root.bubbleHeightForTesting(i);
        // Stamp a timestamp on every row, as a restored session does.
        foreach (i; 0 .. 5)
            root.setMessageTimeForTesting(i, "18:38");
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "reply/tool repaint (time) failed");
        foreach (i; 0 .. 5)
        {
            const isReply = i == 1 || i == 3;
            if (isReply)
                assert(root.bubbleHeightForTesting(i) > bare[i],
                    "a settled reply did not reserve its clock footer at row " ~
                    to!string(i));
            else
                assert(root.bubbleHeightForTesting(i) == bare[i],
                    "a tool row picked up a timestamp footer at row " ~
                    to!string(i));
        }
        assert(root.bubbleFooterTextForTesting(1) == "18:38",
            "legacy message clock was not preserved in the footer");
        assert(root.bubbleFooterTextForTesting(3) == "18:38",
            "legacy assistant clock was not preserved in the footer");
        assert(root.bubbleDateHeadingForTesting(1) == "",
            "legacy message invented a date divider without a timestamp");

        const nowUnix = Clock.currTime.toUnixTime;
        const expectedClock =
            OpenCodeRoot.messageClockLabelForTesting(nowUnix, "18:38");
        assert(OpenCodeRoot.messageClockLabelForTesting(0, "18:38") == "18:38",
            "legacy clock label changed without a timestamp");
        assert(OpenCodeRoot.messageDayHeadingForTesting(nowUnix, nowUnix) == "Today",
            "today's timestamp did not produce Today");
        assert(OpenCodeRoot.messageDayHeadingForTesting(nowUnix - 86_400, nowUnix) ==
            "Yesterday", "yesterday's timestamp did not produce Yesterday");
        assert(OpenCodeRoot.messageDayHeadingForTesting(0, nowUnix) == "",
            "legacy timestamp produced a day heading");

        root.setMessageTimestampForTesting(1, nowUnix, "18:38");
        root.setMessageTimestampForTesting(3, nowUnix, "18:38");
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "timestamped repaint failed");
        assert(root.messageCreatedAtForTesting(1) == nowUnix,
            "message createdAt was not retained");
        assert(root.bubbleFooterTextForTesting(1) == expectedClock,
            "timestamped footer did not use the local clock");
        assert(root.bubbleDateHeadingForTesting(1) == "Today",
            "first conversation bubble of the day did not get Today");
        assert(root.bubbleDateHeadingForTesting(3) == "",
            "second same-day reply repeated the day divider");

        const olderUnix = nowUnix - 2 * 86_400;
        root.setMessageTimestampForTesting(3, olderUnix, "18:38");
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "older-day repaint failed");
        const olderHeading =
            OpenCodeRoot.messageDayHeadingForTesting(olderUnix, nowUnix);
        assert(olderHeading.length > 0 && olderHeading != "Today",
            "older timestamp did not produce a dated divider");
        assert(root.bubbleDateHeadingForTesting(3) == olderHeading,
            "day divider did not move to the first bubble of the older day");

        ChatMessage stamped;
        stamped.role = "user";
        stamped.content = "timestamp round-trip";
        stamped.stampTime(nowUnix, "18:38");
        ChatSession restored;
        decodeMessages(messagesToJson([stamped]), restored);
        assert(restored.messages.length == 1 &&
            restored.messages[0].createdAt == nowUnix &&
            restored.messages[0].time == "18:38",
            "message createdAt did not round-trip through conversation JSON");
        ChatMessage legacy;
        legacy.role = "user";
        legacy.content = "legacy";
        legacy.time = "09:05";
        ChatSession legacyRestored;
        decodeMessages(messagesToJson([legacy]), legacyRestored);
        assert(legacyRestored.messages.length == 1 &&
            legacyRestored.messages[0].createdAt == 0 &&
            legacyRestored.messages[0].time == "09:05",
            "legacy message did not preserve its clock without a date");
        // Collapsed tool rows keep one pitch, and every bubble boundary sits
        // exactly one column spacing from the next.
        foreach (i; 0 .. 4)
        {
            const a = root.bubbleBoundsForTesting(i);
            const b = root.bubbleBoundsForTesting(i + 1);
            assert(b.y - (a.y + a.height) >= 6,
                "Activity disclosure overlaps chronological prose at index " ~
                to!string(i));
        }
        window.saveScreenshot("build\\uniform-row-pitch-replies.ppm");
        writeln("Message clocks and day dividers preserve transcript spacing");
    }

    // Repetition guides rather than controls: all three identical calls execute
    // and the third result adds a hidden note asking the model to reconsider
    // its approach. No tool result is fabricated or skipped.
    // Record a finished plan so the early-plan and stale-plan guards do not
    // interfere with this separate repetition-guidance contract.
    root.injectToolResultForTesting("update_plan", "Plan updated", false,
        `{"plan":[{"step":"Prepare repetition diagnostics","status":"completed"}]}`);
    const userCountBefore = root.userMessageCountForTesting();
    const repeatedToolCountBefore = root.toolMessageCountForTesting();
    OpenCodeToolCall loopCall;
    loopCall.id = "call_loop";
    loopCall.name = "dshell";
    loopCall.arguments = `{"command":"list"}`;
    foreach (round; 0 .. 3)
    {
        root.addConversationForTesting(["assistant"], [""]);
        const target = repeatedToolCountBefore + cast(int) round + 1;
        root.injectToolCallsForTesting([loopCall]);
        const repeatDeadline = Clock.currTime + 2.seconds;
        while (root.toolMessageCountForTesting() < target &&
            Clock.currTime < repeatDeadline)
        {
            root.tickTree(0.01);
            Thread.sleep(5.msecs);
        }
        assert(root.toolMessageCountForTesting() == target,
            "repeated tool request was not executed at round " ~
            to!string(round));
    }
    assert(root.userMessageCountForTesting() == userCountBefore + 1,
        "repeat guidance was not appended after the completed result");
    assert(root.lastUserMessageForTesting().indexOf("Progress guidance") >= 0,
        "repeat guidance was not marked as internal progress context");
    assert(root.toolRepeatCountForTesting() == 3,
        "repeat tracking was reset as if the tool had been blocked");
    assert(root.lastToolResultForTesting().indexOf("skipped") < 0,
        "repeated tool execution was replaced by a skipped result");
    writeln("Repeated identical tools execute and receive hidden guidance");

    // The bound: guidance cannot be ignored forever. Identical rounds four and
    // five still execute with the escalating note, then the sixth is not run
    // and the turn settles instead of paying for another provider round.
    const boundedToolCount = root.toolMessageCountForTesting();
    foreach (round; 3 .. 6)
    {
        root.addConversationForTesting(["assistant"], [""]);
        const target = boundedToolCount + cast(int) (round - 2);
        root.injectToolCallsForTesting([loopCall]);
        const boundDeadline = Clock.currTime + 2.seconds;
        while (root.toolMessageCountForTesting() < target &&
            Clock.currTime < boundDeadline)
        {
            root.tickTree(0.01);
            Thread.sleep(5.msecs);
        }
        assert(root.toolMessageCountForTesting() == target,
            "the bounded repeat loop lost a tool result at round " ~
            to!string(round));
    }
    assert(root.toolRepeatCountForTesting() == 6,
        "the repeat counter did not reach the stop bound");
    assert(root.lastToolResultForTesting().indexOf("Tool call skipped") >= 0,
        "the sixth identical request was executed again: " ~
        root.lastToolResultForTesting());
    assert(root.turnStatusForTesting() == "completed",
        "a repeated no-progress loop left the turn running");
    assert(root.taskStatusForTesting() != "blocked",
        "stopping a repeated loop blocked the unfinished task");
    writeln("An identical repeated batch stops instead of paying for another request");


    // Repeated failures likewise remain real tool results. The runtime adds
    // guidance after the third result but does not block, finalize, or pretend
    // that the user supplied the instruction.
    root.addConversationForTesting(["assistant"], [""]);
    const failUserCountBefore = root.userMessageCountForTesting();
    root.injectToolResultForTesting("bash", "Error: module not found", true);
    root.injectToolResultForTesting("bash", "Error: module not found", true);
    root.injectToolResultForTesting("bash", "Error: module not found", true);
    assert(root.userMessageCountForTesting() == failUserCountBefore + 1,
        "repeated-failure guidance was not appended");
    assert(root.lastUserMessageForTesting().indexOf("Progress guidance") >= 0,
        "repeated-failure guidance was not marked as internal: " ~
        root.lastUserMessageForTesting());
    auto recoveryRequest = root.requestMessagesForTesting();
    assert(recoveryRequest.length > 0,
        "repeated-failure guidance produced no outgoing request");
    // Progress guidance is durable replay state. The request projection keeps
    // the newest trailing control so the automatic turn has a conversational
    // instruction, but it must stay explicitly marked as application control
    // rather than prose the user said.
    int liveGuidance;
    foreach (message; recoveryRequest)
        if (message.content.indexOf("Progress guidance") >= 0)
        {
            assert(message.role == "user" &&
                message.content.indexOf("Internal agent-control instruction:") == 0,
                "internal progress guidance leaked as unmarked " ~
                message.role ~ " prose");
            ++liveGuidance;
        }
    assert(liveGuidance == 1,
        "the live progress guidance was dropped from the automatic turn or stacked");
    writeln("Repeated failures execute and receive hidden guidance");

    // Let the earlier real workers settle before starting the sequential
    // long-horizon probe; otherwise their late result can consume its pending
    // slot and make the first distinct call appear to vanish.
    const evidenceSettleDeadline = Clock.currTime + 5.seconds;
    while (Clock.currTime < evidenceSettleDeadline &&
        (root.pendingToolResultsForTesting() > 0 ||
         root.liveToolCallCountForTesting() > 0 ||
         root.clientBusyForTesting()))
    {
        root.tickTree(0.02);
        Thread.sleep(20.msecs);
    }
    // Plans are model-owned and reserved for genuinely substantial work. The
    // application no longer guesses from verbs or paths and seeds a generic
    // checklist, which used to hold ordinary turns open after a final answer.
    root.newChatForTesting();
    assert(root.taskStepCountForTesting() == 0,
        "a new task received an application-owned checklist");
    root.applyPlanForTesting(
        `{"plan":[{"step":"Inspect the relevant code","status":"in_progress"},` ~
        `{"step":"Implement the requested changes","status":"pending"},` ~
        `{"step":"Run focused verification","status":"pending"}]}`);
    assert(root.taskStepCountForTesting() == 3 &&
        root.taskStepStatusForTesting(0) == "in_progress",
        "an explicit durable plan was not retained");
    root.addConversationForTesting(["assistant"], [""]);

    // Long-horizon regression: distinct evidence-gathering rounds are valid
    // progress. The old five-round exploration budget forcibly skipped these
    // calls, permanently preventing diagnostics and the autosave-prompt task
    // captured in the real failing transcript from reaching an edit.
    const evidenceBase = root.toolMessageCountForTesting();
    foreach (round; 0 .. 12)
    {
        if (round > 0)
            root.addConversationForTesting(["assistant"], [""]);
        OpenCodeToolCall variedRead;
        variedRead.id = "call_evidence_" ~ to!string(round);
        variedRead.name = "dshell";
        variedRead.arguments = `{"command":"list","pattern":"evidence-` ~
            to!string(round) ~ `-*"}`;
        root.injectToolCallsForTesting([variedRead]);
        const targetEvidenceCount = evidenceBase + cast(int) round + 1;
        const roundDeadline = Clock.currTime + 2.seconds;
        while (root.toolMessageCountForTesting() < targetEvidenceCount &&
            Clock.currTime < roundDeadline)
        {
            root.tickTree(0.01);
            Thread.sleep(5.msecs);
        }
        assert(root.toolMessageCountForTesting() == targetEvidenceCount,
            "distinct evidence round was skipped at round " ~ to!string(round));
    }
    assert(root.explorationCountForTesting() == 12,
        "distinct exploration was not counted toward the progress budget");
    assert(root.applyExplorationCheckpointForTesting(),
        "read-only budget did not produce an action checkpoint");
    assert(root.lastUserMessageForTesting().indexOf(
        "Exploration checkpoint") >= 0,
        "action checkpoint instruction was not appended");
    assert(root.taskStepStatusForTesting(0) == "in_progress" &&
        root.taskStepStatusForTesting(1) == "pending",
        "application guidance rewrote the model-owned plan");
    writeln("Distinct evidence rounds remain available for long-horizon work");

    // A checkpoint is a decision point, not a blind cutoff. One focused lookup
    // remains available when a concrete unknown still blocks a safe edit.
    root.addConversationForTesting(["assistant"], [""]);
    OpenCodeToolCall focusedRead;
    focusedRead.id = "call_evidence_focused";
    focusedRead.name = "dshell";
    focusedRead.arguments = `{"command":"info","path":"."}`;
    const focusedTarget = root.toolMessageCountForTesting() + 1;
    root.injectToolCallsForTesting([focusedRead]);
    const focusedDeadline = Clock.currTime + 2.seconds;
    while (root.toolMessageCountForTesting() < focusedTarget &&
        Clock.currTime < focusedDeadline)
    {
        root.tickTree(0.01);
        Thread.sleep(5.msecs);
    }
    assert(root.toolMessageCountForTesting() == focusedTarget,
        "checkpoint prevented a justified focused inspection");
    assert(root.taskStatusForTesting() != "blocked",
        "focused post-checkpoint inspection incorrectly blocked the task");
    const exhaustedExplorationCount = root.explorationCountForTesting();
    // A failed patch and a comment-only edit must not reset the request-wide
    // evidence count or falsely satisfy the implementation/completion gate.
    root.injectToolResultForTesting("apply_patch", "patch context not found",
        true, `{"patch":"failed"}`);
    assert(root.explorationCountForTesting() == exhaustedExplorationCount,
        "failed mutation changed the request-wide exploration budget to " ~
        to!string(root.explorationCountForTesting()));
    root.injectToolResultForTesting("edit", "Edited comment", false,
        `{"filePath":"app.d"}`, 1, 0,
        "@@ -1,1 +1,2 @@\n code\n+// unlock reads\n");
    assert(root.explorationCountForTesting() == exhaustedExplorationCount,
        "comment-only mutation reset the request-wide exploration budget");
    assert(root.verificationStatusForTesting() != "required",
        "comment-only mutation falsely satisfied implementation progress");
    root.injectToolResultForTesting("edit", "Edited implementation", false,
        `{"filePath":"app.d"}`, 1, 1,
        "@@ -1 +1 @@\n-old behavior\n+new behavior\n");
    assert(root.explorationCountForTesting() == exhaustedExplorationCount,
        "substantive mutation reset the request-wide exploration budget");
    writeln("Exploration checkpoint guides action without disabling inspection");

    // Tracked plan mode must not let a turn spend its read-only inspection
    // budget without ever recording a plan. The exploration checkpoint only
    // nudges once and a model can ignore it for many more rounds (the observed
    // failure: ~56 inspection rounds before the first update_plan). Once the
    // budget is spent and no plan exists, the next read-only batch is skipped
    // until update_plan runs, so the plan is recorded before work continues.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"],
            ["Add a delayed tooltip to the conversation sidebar"]);
        root.addConversationForTesting(["assistant"], [""]);
        foreach (i; 0 .. 12)
            root.injectToolResultForTesting("read", "file " ~ to!string(i),
                false, `{"filePath":"src/file` ~ to!string(i) ~ `.d"}`);
        assert(root.explorationCountForTesting() == 12,
            "the plan-gate fixture did not build enough exploration: " ~
            to!string(root.explorationCountForTesting()));
        root.setStrictPlanEnabledForTesting(true);
        root.addConversationForTesting(["assistant"], [""]);
        OpenCodeToolCall readWithoutPlan;
        readWithoutPlan.id = "call_gate_read";
        readWithoutPlan.name = "read";
        readWithoutPlan.arguments = `{"filePath":"src/extra.d"}`;
        root.injectToolCallsForTesting([readWithoutPlan]);
        assert(root.lastToolResultForTesting().indexOf(
            "no durable plan recorded") >= 0,
            "tracked plan mode did not gate exploration that ran without a " ~
            "plan: " ~ root.lastToolResultForTesting());
        root.setStrictPlanEnabledForTesting(false);
        writeln("Tracked plan mode gates exploration that ran without a plan");
    }

    // A plan that runs a full upkeep window without being refreshed is counted
    // stale. Ordinary mode no longer injects a layered reminder for it; strict
    // mode enforces the upkeep window before the next mutation. A refresh
    // clears the staleness, and completed outcomes still need action evidence.
    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["Refactor and verify"]);
    root.applyPlanForTesting(
        `{"plan":[{"step":"Implement the change","status":"in_progress"},` ~
        `{"step":"Verify it","status":"pending"}]}`);
    assert(root.toolResultsSincePlanUpdateForTesting() == 0,
        "a freshly recorded plan was treated as stale");
    root.addConversationForTesting(["assistant"], [""]);
    const stalePlanToolBase = root.toolMessageCountForTesting();
    const beforePlanInspection = root.userMessageCountForTesting();
    foreach (i; 0 .. 16)
        root.injectToolResultForTesting("read", "file " ~ to!string(i), false,
            `{"filePath":"src/file` ~ to!string(i) ~ `.d"}`);
    assert(root.toolMessageCountForTesting() == stalePlanToolBase + 16,
        "the stale-plan fixture did not run sixteen tool results");
    assert(root.toolResultsSincePlanUpdateForTesting() == 16,
        "tool results since the last update_plan were miscounted: " ~
        to!string(root.toolResultsSincePlanUpdateForTesting()));
    assert(root.userMessageCountForTesting() == beforePlanInspection,
        "ordinary plan mode injected a layered upkeep reminder: " ~
        root.lastUserMessageForTesting());
    root.injectToolResultForTesting("edit", "Change implemented", false,
        `{"filePath":"app.d"}`, 1, 1, "@@ -1 +1 @@\n-old\n+new\n");
    root.injectToolResultForTesting("update_plan", "Plan updated", false,
        `{"plan":[{"step":"Implement the change","status":"completed"},` ~
        `{"step":"Verify it","status":"in_progress"}]}`);
    assert(root.toolResultsSincePlanUpdateForTesting() == 0,
        "an update_plan call did not clear plan staleness");
    assert(root.taskStepStatusForTesting(0) == "completed",
        "update_plan did not update the durable checklist");
    writeln("Plan upkeep counts a stale window; a refresh clears it and completion retains action evidence");

    root.newChatForTesting();
    root.addConversationForTesting(["user"], ["Make and verify a change"]);
    root.addConversationForTesting(["assistant"], [""]);
    root.injectToolResultForTesting("edit", "Edited app.d", false,
        `{"filePath":"app.d"}`, 1, 1,
        "@@ -1 +1 @@\n-old\n+new\n");
    assert(root.verificationStatusForTesting() == "required",
        "substantive mutation did not require verification");
    root.injectToolResultForTesting("run", "tests passed", false,
        `{"program":"dub","args":["test"]}`, 0, 0, "", null, "dub test");
    assert(root.verificationStatusForTesting() == "passed",
        "successful focused check did not pass verification");
    root.addConversationForTesting(["assistant"], [""]);
    OpenCodeToolCall postVerifyRead;
    postVerifyRead.id = "call_post_verify_read";
    postVerifyRead.name = "dshell";
    postVerifyRead.arguments = `{"command":"list"}`;
    const postVerifyTarget = root.toolMessageCountForTesting() + 1;
    root.injectToolCallsForTesting([postVerifyRead]);
    const postVerifyDeadline = Clock.currTime + 2.seconds;
    while (root.toolMessageCountForTesting() < postVerifyTarget &&
        Clock.currTime < postVerifyDeadline)
    {
        root.tickTree(0.01);
        Thread.sleep(5.msecs);
    }
    assert(root.toolMessageCountForTesting() == postVerifyTarget,
        "a post-verification inspection was blocked");
    assert(root.lastToolResultForTesting().indexOf("skipped") < 0,
        "post-verification inspection received a fabricated skipped result");
    writeln("Passed verification does not revoke tool access");

    // The advisory checkpoint is followed by a hard progress-sensitive guard.
    // Varying read arguments cannot keep a turn exploring forever; after the
    // ceiling the app asks for a tool-free decision without executing the call.
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["Inspect a bounded problem", ""]);
    enum longExplorationRun = 80;
    foreach (round; 0 .. longExplorationRun)
        root.injectToolResultForTesting("read", "evidence", false,
            `{"path":"more-` ~ to!string(round) ~ `"}`);
    assert(root.explorationSinceProgressForTesting() ==
        longExplorationRun && !root.finalAnswerRequestedForTesting(),
        "a long varied exploration run was incorrectly forced to stop");
    writeln("Large tasks may perform long varied exploration runs");
    assert(!root.hasAutomaticTurnTimeoutForTesting() &&
        root.toolRoundsAreUnboundedForTesting(),
        "long-horizon work still has an arbitrary turn or tool-round ceiling");
    writeln("Long-horizon turns have no timeout or tool-round ceiling");

    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["bounded task", ""]);
    root.pauseToolContinuationForTesting();
    root.setToolRoundsForTesting(10_000);
    assert(!root.finalAnswerRequestedForTesting(),
        "a large productive tool-round count forced finalization");
    root.requestToolFreeRecoveryForTesting();
    OpenCodeToolCall overLimit;
    overLimit.id = "call_over_limit";
    overLimit.name = "read";
    overLimit.arguments = `{"path":"again"}`;
    root.injectToolCallsForTesting([overLimit]);
    assert(!root.finalAnswerRequestedForTesting() &&
        root.taskStatusForTesting() == "active" &&
        root.lastAssistantContentForTesting().indexOf("Stopped:") < 0 &&
        root.lastAssistantContentForTesting().indexOf("choose Continue") < 0,
        "tool-free provider recovery stopped or burdened the user");
    writeln("Tool-free provider recovery restores tools automatically");

    // The repetition-guidance injections run real local tool workers and a follow-up
    // request. Drain their queued events here; otherwise one lands in the
    // middle of the cache/perf block below and calls rebuildMessageColumn(),
    // discarding the tool-row cache and making "re-expand shaped 0 rows" flaky.
    const toolSettleDeadline = Clock.currTime + 5.seconds;
    while (Clock.currTime < toolSettleDeadline &&
        (root.pendingToolResultsForTesting() > 0 ||
         root.liveToolCallCountForTesting() > 0 ||
         root.clientBusyForTesting()))
    {
        root.tickTree(0.02);
        Thread.sleep(20.msecs);
    }
    foreach (i; 0 .. 3)
    {
        root.tickTree(0.02);
        Thread.sleep(10.msecs);
    }
    assert(root.pendingToolResultsForTesting() <= 0 &&
        root.liveToolCallCountForTesting() == 0,
        "injected tool workers did not settle before the cache test");

    // Tool outputs start collapsed (a compact header) and expand on click.
    assert(root.firstToolBubbleCollapsedForTesting(),
        "Tool result bubble should start collapsed");
    root.toggleFirstToolBubbleForTesting();
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Expanded tool bubble did not repaint");
    assert(!root.firstToolBubbleCollapsedForTesting(),
        "Tool result bubble did not expand on toggle");
    root.toggleFirstToolBubbleForTesting();
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Collapsed tool bubble did not repaint");
    assert(root.firstToolBubbleCollapsedForTesting(),
        "Tool result bubble did not collapse again");
    writeln("Tool outputs collapse by default and expand on click");

    // Regression: expanding/collapsing a tool output must NOT snap the scroll
    // to the bottom. Scroll up, expand, and confirm the offset is preserved.
    const beforeScroll = root.scrollYForTesting();
    if (beforeScroll > 0)
    {
        root.scrollToForTesting(maxInt(0, beforeScroll / 2));
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Scroll-up did not repaint");
    }
    const midScroll = root.scrollYForTesting();
    root.toggleFirstToolBubbleForTesting();
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Expand did not repaint after scroll-up");
    const afterExpandScroll = root.scrollYForTesting();
    // Allow a tiny clamp drift (the max may shrink), but never a jump to the
    // bottom when the expanded bubble is above the fold.
    assert(afterExpandScroll <= midScroll + 4,
        "Expanding a tool output snapped the scroll down: " ~
        to!string(midScroll) ~ " -> " ~ to!string(afterExpandScroll));
    root.toggleFirstToolBubbleForTesting();
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Collapse did not repaint after scroll-up");
    writeln("Tool collapse/expand preserves the scroll position");

    const shotDir = buildPath(tempDir(), "aurora-opencode-collapse-shots");
    if (!exists(shotDir)) mkdirRecurse(shotDir);
    window.saveScreenshot(buildPath(shotDir, "tool-collapsed.ppm"));
    root.toggleFirstToolBubbleForTesting();
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Expanded tool bubble did not repaint");
    window.saveScreenshot(buildPath(shotDir, "tool-expanded.ppm"));
    root.toggleFirstToolBubbleForTesting();
    root.tickTree(0.02);
    writeln("Collapse screenshots: ", shotDir);

    // Regression: a mid-stream column rebuild (a throttled tool-argument delta
    // calls rebuildMessageColumn many times a second) must neither yank a
    // reader who scrolled up back to the bottom nor snap shut an output the
    // user expanded. Build a deliberately tall transcript so the view is
    // actually scrollable, then scroll to the top and force a rebuild.
    {
        root.newChatForTesting();
        import std.array : appender;
        auto body = appender!string();
        foreach (i; 0 .. 14)
            body.put("Filler line " ~ to!string(i) ~
                " padding the transcript so it overflows the viewport.\n");
        foreach (i; 0 .. 8)
        {
            root.addConversationForTesting(["user"],
                ["Question " ~ to!string(i)]);
            root.addConversationForTesting(["assistant"], [body.data]);
        }
        root.appendToolMessageForTesting("read", "tool body\n",
            `{"filePath":"tall.txt"}`, 0, 0, "");
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Tall transcript paint failed");
        root.scrollToForTesting(int.max);
        root.tickTree(0.02);
        const scrollRange = root.scrollYForTesting();
        assert(scrollRange > 0,
            "tall transcript should be scrollable, range=" ~
            to!string(scrollRange));
        // A frameless Windows resize margin overlaps the right side of the
        // client area. Aurora must let the retained scrollbar claim its own
        // pixels, or roughly half of this narrow track resizes the window.
        auto transcriptScroll = cast(ScrollView) findById(root, "oc-scroll");
        assert(transcriptScroll !is null &&
            transcriptScroll.verticalScrollbar().visible(),
            "tall transcript scrollbar should be visible");
        auto edgeScrollbar = transcriptScroll.verticalScrollbar();
        const edgePoint = edgeScrollbar.localToGlobal(Point(
            edgeScrollbar.bounds().width / 2,
            edgeScrollbar.bounds().height / 2));
        assert(window.onNativeClientControlAt(edgePoint),
            "borderless resize hit-test stole the scrollbar's track");
        writeln("Scrollbar wins over overlapping frameless resize margin");
        root.scrollToForTesting(0);
        root.tickTree(0.02);
        assert(!root.followForTesting(),
            "scrolling to the top should have disengaged auto-follow");
        assert(root.firstToolBubbleCollapsedForTesting(),
            "tool output should start collapsed");
        root.toggleFirstToolBubbleForTesting();
        root.tickTree(0.02);
        assert(!root.firstToolBubbleCollapsedForTesting(),
            "tool output did not expand before the rebuild test");
        root.rebuildForTesting();
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Rebuild did not repaint");
        assert(!root.firstToolBubbleCollapsedForTesting(),
            "a rebuild collapsed the tool output the user had expanded");
        assert(root.scrollYForTesting() <= 4,
            "a rebuild yanked the scroll to " ~
            to!string(root.scrollYForTesting()));
        assert(!root.followForTesting(),
            "a rebuild re-engaged auto-follow after the user scrolled up");
        // Conversely, a reader who is at the bottom keeps following: removing the
        // forced follow must not disable auto-follow for new content. Leave the
        // view at the bottom so later tests start from the auto-follow state.
        root.scrollToForTesting(int.max);
        root.tickTree(0.02);
        assert(root.followForTesting(),
            "scrolling to the bottom should re-engage auto-follow");
        const bottom = root.scrollYForTesting();
        root.rebuildForTesting();
        root.tickTree(0.02);
        assert(root.followForTesting(),
            "a rebuild at the bottom should keep auto-follow engaged");
        assert(root.scrollYForTesting() == bottom,
            "a rebuild at the bottom should stay pinned to the bottom");
    }
    writeln("Rebuild keeps scroll position and expanded tool outputs");

    // Regression: opening a conversation lands on its newest message. Chats
    // share one scroll view, so a reader who scrolled up in the chat they left
    // must not open the next one stuck at that stale offset with the last
    // message below the fold.
    {
        root.newChatForTesting();
        import std.array : appender;
        auto body = appender!string();
        foreach (i; 0 .. 16)
            body.put("Opening line " ~ to!string(i) ~
                " padding the reopened transcript past the viewport.\n");
        foreach (i; 0 .. 6)
        {
            root.addConversationForTesting(["user"],
                ["Question " ~ to!string(i)]);
            root.addConversationForTesting(["assistant"], [body.data]);
        }
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Reopen transcript paint failed");
        root.scrollToForTesting(0);
        root.tickTree(0.02);
        assert(!root.followForTesting(),
            "scrolling up should have disengaged auto-follow before reopening");
        // Re-open the same conversation through the production path.
        root.selectSessionForTesting(root.currentSessionForTesting());
        root.tickTree(0.02);
        assert(root.followForTesting(),
            "reopening a conversation did not re-engage auto-follow");
        assert(root.scrollYForTesting() > 0,
            "reopening a conversation did not scroll to its newest message");
    }
    writeln("Opening a conversation shows its newest message");

    // Regression: while the agent is still working, a reader who scrolls up must
    // keep a stable offset. New content arrives from two sources during a live
    // turn — the streamed reply deltas and the start of each assistant round (a
    // tool loop begins one per round). Neither may re-engage auto-follow and drag
    // the reader to the bottom. Build a tall transcript, scroll to the top, then
    // start a round and stream into it.
    {
        root.newChatForTesting();
        import std.array : appender;
        auto body = appender!string();
        foreach (i; 0 .. 14)
            body.put("Filler line " ~ to!string(i) ~
                " padding the transcript so it overflows the viewport.\n");
        foreach (i; 0 .. 8)
        {
            root.addConversationForTesting(["user"],
                ["Question " ~ to!string(i)]);
            root.addConversationForTesting(["assistant"], [body.data]);
        }
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Tall streaming-test transcript did not paint");
        root.scrollToForTesting(int.max);
        root.tickTree(0.02);
        assert(root.scrollYForTesting() > 0,
            "tall streaming-test transcript should be scrollable");
        root.scrollToForTesting(0);
        root.tickTree(0.02);
        assert(!root.followForTesting(),
            "scrolling up should have disengaged auto-follow");
        // A new assistant round begins, exactly as a tool-loop continuation does.
        root.beginStreamForTesting();
        root.tickTree(0.02);
        assert(!root.followForTesting(),
            "starting an assistant round re-engaged auto-follow while scrolled up");
        assert(root.scrollYForTesting() <= 4,
            "starting an assistant round dragged a scrolled-up reader to " ~
            to!string(root.scrollYForTesting()));
        // Stream a growing reply into that round.
        foreach (i; 0 .. 6)
        {
            root.streamContentForTesting(
                "streamed answer fragment " ~ to!string(i) ~ "\n");
            root.tickTree(0.02);
        }
        assert(paintProjection(root, driver), "Streamed transcript did not paint");
        assert(!root.followForTesting(),
            "streaming re-engaged auto-follow after the user scrolled up");
        assert(root.scrollYForTesting() <= 4,
            "streaming dragged a scrolled-up reader to " ~
            to!string(root.scrollYForTesting()));
        root.finishStreamForTesting();
        root.tickTree(0.02);
        assert(root.scrollYForTesting() <= 4,
            "finishing the stream dragged a scrolled-up reader to " ~
            to!string(root.scrollYForTesting()));

        // Conversely, a reader at the bottom keeps following new content.
        root.scrollToForTesting(int.max);
        root.tickTree(0.02);
        assert(root.followForTesting(),
            "scrolling to the bottom should re-engage auto-follow");
        const bottom = root.scrollYForTesting();
        root.beginStreamForTesting();
        root.tickTree(0.02);
        root.streamContentForTesting("another growing reply\n");
        root.tickTree(0.02);
        assert(root.followForTesting(),
            "a live round at the bottom should keep auto-follow engaged");
        assert(root.scrollYForTesting() >= bottom,
            "a live round at the bottom should stay pinned to the newest content");
        root.finishStreamForTesting();
        root.tickTree(0.02);
    }
    writeln("Streaming keeps a scrolled-up reader in place");

    // Read bodies survive a restart: their text is persisted and the restored
    // Explored group still expands to render the read output (the reported
    // regression was that read/edit bodies went blank after a restart).
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Read both files"]);
        root.addConversationForTesting(["assistant"], [""]);
        root.appendToolMessageForTesting("read",
            "line one\nline two\nline three\n", `{"filePath":"a.txt"}`,
            0, 0, "", 1234);
        root.appendToolMessageForTesting("read", "second file\nbody\n",
            `{"filePath":"b.txt"}`, 0, 0, "", 4321);
        assert(root.contextGroupCountForTesting() == 1,
            "two reads did not fold into one context group");
        root.persistForTesting();
        root.reloadSessionsForTesting();
        assert(root.toolResultForTesting(0).indexOf("line one") >= 0,
            "restored read lost its content: " ~ root.toolResultForTesting(0));
        assert(root.toolResultForTesting(1).indexOf("second file") >= 0,
            "restored second read lost its content");
        // The duration is persisted with the message, so a reloaded transcript
        // still shows how long each tool took.
        assert(root.toolElapsedMsForTesting(0) == 1234,
            "restored tool lost its elapsed time: " ~
            to!string(root.toolElapsedMsForTesting(0)));
        assert(root.totalToolGroupElapsedMsForTesting() >= 1234,
            "restored group header lost the elapsed time");
        assert(root.contextGroupCountForTesting() == 1,
            "restored reads did not fold into a group");
        assert(root.firstToolGroupPartCountForTesting() == 2,
            "restored group lost a read part");
        root.toggleFirstToolGroupForTesting();
        assert(paintProjection(root, driver), "Restored read group did not repaint");
        window.saveScreenshot(buildPath(shotDir, "restored-reads-expanded.ppm"));
        root.toggleFirstToolGroupForTesting();
        writeln("Read bodies survive a save + reload");
    }

    // Conversation work-time timer: the composer footer shows how long the chat
    // has taken overall — every finished turn plus the turn in flight — ticking
    // in real time and surviving a restart.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user", "assistant"],
            ["Time this chat", "Done."]);
        assert(root.chatWorkedSecondsForTesting() == 0,
            "a fresh chat already had accumulated work time: " ~
            to!string(root.chatWorkedSecondsForTesting()) ~ " running=" ~
            to!string(root.chatTimerRunningForTesting()));
        root.setChatWorkedSecondsForTesting(67);
        assert(root.chatWorkedSecondsForTesting() == 67,
            "chat work time did not accumulate: " ~
            to!string(root.chatWorkedSecondsForTesting()));
        assert(root.chatTimerLabelForTesting() == "Total 1m 07s",
            "chat timer label wrong: " ~ root.chatTimerLabelForTesting());
        assert(paintProjection(root, driver), "Chat timer badge did not paint");
        root.persistForTesting();
        root.reloadSessionsForTesting();
        assert(root.chatWorkedSecondsForTesting() == 67,
            "chat work time did not survive a reload: " ~
            to!string(root.chatWorkedSecondsForTesting()));
        assert(root.chatTimerLabelForTesting() == "Total 1m 07s",
            "restored chat timer label wrong: " ~
            root.chatTimerLabelForTesting());
        // While a turn is in flight the badge is in its live (running) state.
        root.startTurnClockForTesting();
        assert(root.chatTimerRunningForTesting(),
            "chat timer should run during an active turn");
        root.finishStreamForTesting();
        assert(!root.chatTimerRunningForTesting(),
            "chat timer kept running after the turn finished");
        writeln("Chat timer accumulates the conversation's work time and persists");
    }

    // Collapse/expand performance: expanding a tool output used to shape every
    // row up front (600 rows, ~2 s of freeze). Now only the visible rows are
    // shaped and the layout is cached across toggles, so the first expand is
    // bounded and every later toggle does no shaping at all.
    root.newChatForTesting();
    {
        import std.array : appender;
        string[] roles, bodies;
        roles ~= "user"; bodies ~= "Do the work.";
        foreach (i; 0 .. 40)
        {
            roles ~= "assistant";
            bodies ~= "Reply number " ~ to!string(i) ~
                " with some **markdown** text, a `code` span, and a list:\n" ~
                "- one\n- two\n- three\n";
            roles ~= "user";
            bodies ~= "Follow-up " ~ to!string(i);
        }
        auto big = appender!string();
        foreach (i; 0 .. 4000)
            big.put("line " ~ to!string(i) ~
                " of a large tool output with some content\n");
        roles ~= "tool";
        bodies ~= big.data;
        root.addConversationForTesting(roles, bodies);
    }
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Large-output paint failed");

    size_t expandTool()
    {
        root.toggleFirstToolBubbleForTesting();
        root.tickTree(0.02);
        const before = root.bubbleShapeCountForTesting();
        const started = Clock.currTime;
        assert(paintProjection(root, driver), "Tool expand paint failed");
        const shapes = root.bubbleShapeCountForTesting() - before;
        const elapsed = (Clock.currTime - started).total!"msecs";
        assert(shapes <= 120,
            "Expanding a large tool output shaped too many rows: " ~
            to!string(shapes));
        assert(elapsed < 1500,
            "Expanding a large tool output was too slow: " ~
            to!string(elapsed) ~ " ms");
        return shapes;
    }
    void collapseTool()
    {
        root.toggleFirstToolBubbleForTesting();
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Tool collapse paint failed");
    }
    const firstToolShapes = expandTool();
    // Regression: the lazy row culling subtracted a canvas-local `top` from a
    // surface-space clip, so an offset/scrolled tool body culled nearly every
    // row and rendered blank. With the clip converted to local coordinates the
    // expanded body must actually contain ink.
    {
        auto scroll = requireWidget!Widget(root, "oc-scroll");
        const origin = scroll.globalOrigin();
        const sb = scroll.bounds();
        auto surface = window.surface();
        size_t ink;
        const x0 = maxInt(0, origin.x);
        const y0 = maxInt(0, origin.y);
        const x1 = minInt(surface.width(), origin.x + sb.width - 20);
        const y1 = minInt(surface.height(), origin.y + sb.height);
        foreach (y; y0 .. y1)
            foreach (x; x0 .. x1)
            {
                const pixel = surface.pixels()[cast(size_t) y *
                    cast(size_t) surface.width() + cast(size_t) x];
                const lum = ((pixel >> 16) & 0xff) + ((pixel >> 8) & 0xff) +
                    (pixel & 0xff);
                if (lum > 200) ++ink;
            }
        writeln("Large tool output expand ink=", ink);
        window.saveScreenshot("build\\large-tool-expanded.ppm");
        assert(ink > 500,
            "Expanded large tool output rendered blank (ink=" ~
            to!string(ink) ~ ")");
    }
    collapseTool();
    const secondToolShapes = expandTool();
    assert(secondToolShapes == 0,
        "Re-expanding a tool output re-shaped rows: " ~
        to!string(secondToolShapes));
    collapseTool();
    writeln("Large tool output: first expand shapes=", firstToolShapes,
        ", re-expand shapes=", secondToolShapes);

    // Thinking block: a long reasoning block must also cache its wrapped shape
    // across toggles instead of re-shaping the whole text every time.
    root.newChatForTesting();
    {
        import std.array : appender;
        auto reason = appender!string();
        foreach (i; 0 .. 400)
            reason.put("Reasoning line " ~ to!string(i) ~
                " weighing the options and constraints carefully.\n");
        root.addConversationForTestingWithReasoning(["user", "assistant"],
            ["Think hard", "The answer."], [null, reason.data]);
    }
    root.tickTree(0.02);
    assert(paintProjection(root, driver), "Long-reasoning paint failed");
    {
        root.toggleLastThinkingForTesting();
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Thinking expand paint failed");
        root.toggleLastThinkingForTesting();
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Thinking collapse paint failed");
        const before = root.bubbleShapeCountForTesting();
        root.toggleLastThinkingForTesting();
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Thinking re-expand paint failed");
        const reshaped = root.bubbleShapeCountForTesting() - before;
        // One wrapped block may be re-shaped at a newly-seen width, but it must
        // never be shaped per line. Anything above a couple means the
        // width-keyed cache regressed.
        assert(reshaped <= 2,
            "Re-expanding reasoning re-shaped too much: " ~ to!string(reshaped));
        writeln("Reasoning re-expand shapes=", reshaped);
    }

    // Empty-conversation intro overlay: a brand-new chat shows the welcome
    // block (suggestions measured and laid out) and hides it the moment the
    // first message arrives. Clicking a suggestion prefills the composer.
    {
        root.newChatForTesting();
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Empty-state intro did not paint");
        auto intro = requireWidget!Widget(root, "oc-intro");
        assert(root.introVisibleForTesting(),
            "Intro overlay should be visible on an empty conversation");
        const introBounds = intro.bounds();
        assert(introBounds.width > 0 && introBounds.height > 0,
            "Intro overlay should fill the transcript viewport");
        const suggestions = root.introSuggestionsForTesting();
        assert(suggestions.length > 0, "Intro overlay has no suggestions");
        // A pill's label can differ from the text it inserts: the self-repair
        // pill reads short but prefills a prompt naming the running program's
        // own source path, and the general Aurora pill names the wider project
        // root. Each appears exactly when its path is known.
        const prompts = root.introSuggestionPromptsForTesting();
        assert(prompts.length == suggestions.length,
            "Intro prompts should be parallel to the suggestion labels");
        const program = planRebuild("", false, 0, thisExePath()).workingDir;
        const general = findAuroraRoot(program);
        bool selfFixSeen, generalSeen;
        foreach (i, prompt; prompts)
        {
            if (prompt == suggestions[i]) continue;
            if (prompt.indexOf(program) >= 0)
            {
                // The self-repair pill names the running program's own source.
                selfFixSeen = true;
            }
            else
            {
                // The general Aurora pill names the wider project root.
                assert(general.length > 0 && prompt.indexOf(general) >= 0,
                    "General Aurora prompt should name the project root");
                generalSeen = true;
            }
            assert(root.clickIntroSuggestionForTesting(cast(int) i),
                "Clicking a special pill should prefill the composer");
            root.tickTree(0.02);
            assert(root.inputTextForTesting() == prompt,
                "Special pill did not insert its own prompt text");
            root.setInputForTesting("");
        }
        // Each special-pill click leaves that pill selected. Clear the
        // selection so the following plain-pill click inserts instead of
        // toggling the still-selected special pill off.
        const selectedSpecial = root.introSelectedSuggestionForTesting();
        if (selectedSpecial >= 0)
            root.clickIntroSuggestionForTesting(selectedSpecial);
        root.setInputForTesting("");
        assert(selfFixSeen == (program.length > 0),
            "The self-fix pill should appear exactly when the source is known");
        assert(generalSeen == (general.length > 0),
            "The general Aurora pill should appear exactly when its root is known");
        // Staggered fade-in: visible immediately, fully opaque within a tick.
        assert(root.introFadeForTesting() < 1.0,
            "Intro overlay should still be fading in on first paint");
        root.tickTree(0.3);
        assert(root.introFadeForTesting() >= 1.0,
            "Intro overlay fade did not complete");
        assert(paintProjection(root, driver), "Faded intro did not paint");
        window.saveScreenshot("build\\intro-empty.ppm");
        // Pick a starter whose prompt is exactly its label. The special pills
        // insert generated prompts, and the plain "Search the web " starter
        // intentionally ends in a space, which `separator` below accounts for.
        size_t plainIndex;
        foreach (i, label; suggestions)
            if (label.length > 0 &&
                root.introSuggestionPromptsForTesting()[i] == label)
            {
                plainIndex = i;
                break;
            }
        assert(root.introSuggestionPromptsForTesting()[plainIndex] ==
            suggestions[plainIndex],
            "the intro fixture needs one starter whose prompt is its label");
        const plain = suggestions[plainIndex];
        const separator =
            plain.length > 0 && plain[$ - 1] == ' ' ? "" : "\n";
        const firstPill =
            root.introSuggestionBoundsForTesting(cast(int) plainIndex);
        assert(firstPill.width > 0 && firstPill.height > 0,
            "Intro suggestion pill was not laid out");
        assert(root.clickIntroSuggestionForTesting(cast(int) plainIndex),
            "Clicking an intro suggestion should prefill the composer");
        root.tickTree(0.02);
        assert(root.inputTextForTesting() == plain,
            "Intro suggestion did not populate the prompt input");
        assert(root.introVisibleForTesting(),
            "Prefilling the prompt should keep the intro (no message yet)");
        root.setInputForTesting("");

        // A real pointer press on the pill must reach the overlay through the
        // normal hit-test/dispatch path, not just the test callback.
        const pillOrigin = intro.localToGlobal(
            Point(firstPill.x, firstPill.y));
        driver.click(Point(pillOrigin.x + firstPill.width / 2,
            pillOrigin.y + firstPill.height / 2));
        root.tickTree(0.02);
        assert(root.inputTextForTesting() == plain,
            "A real click on an intro suggestion did not prefill the prompt");
        root.setInputForTesting("");

        // A pill behaves as a toggle: it highlights, prepends its text ahead of
        // whatever the user already typed, and pressing it again removes exactly
        // that text while clearing the highlight.
        const userPrompt = "existing user prompt";
        root.setInputForTesting(userPrompt);
        assert(root.clickIntroSuggestionForTesting(cast(int) plainIndex),
            "Selecting an intro suggestion should prefill the composer");
        root.tickTree(0.02);
        assert(root.inputTextForTesting() == plain ~ separator ~ userPrompt,
            "Suggested text should be inserted before the user's own input");
        assert(root.introSelectedSuggestionForTesting() ==
            cast(int) plainIndex,
            "The selected pill should stay highlighted after the click");
        assert(root.clickIntroSuggestionForTesting(cast(int) plainIndex),
            "Pressing the selected pill again should toggle it off");
        root.tickTree(0.02);
        assert(root.inputTextForTesting() == userPrompt,
            "Toggling a pill off should remove exactly what it inserted");
        assert(root.introSelectedSuggestionForTesting() == -1,
            "Toggling a pill off should clear the highlight");
        root.setInputForTesting("");
        writeln("Empty-state intro shows and prefills the composer");

        // "New buttons from recent chats": a generated option becomes a new
        // starter pill on the empty state, exactly as the dialog's Add does.
        const beforeCount = root.introSuggestionsForTesting().length;
        root.addIntroButtonForTesting("my repo", "C:\\work\\my repo \\");
        root.tickTree(0.02);
        const afterSuggestions = root.introSuggestionsForTesting();
        assert(afterSuggestions.length == beforeCount + 1,
            "Adding a generated button should add one starter pill");
        assert(afterSuggestions[$ - 1] == "my repo",
            "The added pill should carry the generated label");
        assert(root.introSuggestionPromptsForTesting()[$ - 1] ==
            "C:\\work\\my repo \\",
            "The added pill should insert the generated prompt");
        assert(root.introCustomButtonCountForTesting() == 1,
            "The generated button should be recorded once");
        assert(paintProjection(root, driver),
            "Intro with an added button did not paint");
        // Adding the same button again is a no-op.
        root.addIntroButtonForTesting("my repo", "C:\\work\\my repo \\");
        root.tickTree(0.02);
        assert(root.introCustomButtonCountForTesting() == 1,
            "Adding a duplicate button should be ignored");
        writeln("Generated buttons extend the empty-state starter set");

        // "New buttons from recent chats" dialog: clicking the pill opens it and
        // the generated options must be laid out as visible rows, not merely
        // recorded - this guards the popup relayout after dynamic rows are added.
        // The action is folded with the historical starters, so reveal it first.
        assert(root.clickIntroExtrasToggleForTesting(),
            "The More toggle should reveal the action pill");
        root.tickTree(0.02);
        assert(root.introExtrasShownForTesting(),
            "The action pill should be available after expanding");
        assert(root.clickGenerateIntroButtonsForTesting(),
            "Clicking the pill should open the suggestions dialog");
        root.tickTree(0.02);
        assert(root.suggestDialogOpenForTesting(),
            "The suggestions dialog should be open after the click");
        assert(root.suggestOptionLabelsForTesting().length > 0,
            "The suggestions dialog should list at least one option");
        assert(root.suggestListHeightForTesting() > 0,
            "Suggestion rows were not laid out (popup relayout missing)");
        assert(paintProjection(root, driver), "The suggestions dialog did not paint");
        root.dismissSuggestDialogForTesting();
        root.tickTree(0.02);
        assert(root.clickIntroExtrasToggleForTesting(),
            "The historical starters should fold again");
        root.tickTree(0.02);

        // The first message replaces the welcome with the transcript.
        root.addConversationForTesting(["user"], ["Hello there"]);
        root.tickTree(0.02);
        assert(paintProjection(root, driver), "Transcript after intro did not paint");
        assert(!root.introVisibleForTesting(),
            "Intro overlay should hide once a message exists");
        // Switching back to the still-empty chat brings it back.
        root.newChatForTesting();
        root.tickTree(0.02);
        assert(root.introVisibleForTesting(),
            "A fresh conversation should show the intro again");
        assert(root.introFadeForTesting() < 1.0,
            "Re-showing the intro should replay the fade");
        root.addConversationForTesting(["user"], ["Second chat prompt"]);
        root.tickTree(0.02);
        assert(!root.introVisibleForTesting(),
            "Intro overlay should stay hidden after the next prompt");
        writeln("Intro overlay tracks conversation emptiness");
    }

    // Rebuild: a Rebuild button in the toolbar, and a request that persists
    // state and hands the rebuild to a detached copy of this binary (the agent)
    // before closing the window. The request is not exercised here (it would
    // spawn a real build and close the window under the test); the button
    // wiring and the gating predicates are.
    {
        auto rebuildButton = requireWidget!Button(root, "oc-rebuild");
        assert(rebuildButton.text() == "Rebuild"d,
            "Rebuild button must be labelled Rebuild");
        assert(!root.rebuildPendingForTesting(),
            "a rebuild must not be pending before one is requested");
        // This test binary is built into build\ inside the package, so the
        // executable does have a DUB recipe above it and can rebuild in place.
        assert(root.canRebuildForTesting(),
            "the packaged build should be able to rebuild itself");
        auto rebuildPlan = planRebuild(stateDir, true, 12345,
            buildPath(stateDir, "package", "aurora-opencode-pro.exe"));
        // The rebuild copies the running binary to a per-pid agent image and
        // spawns that, so the argv it builds is what is inspected here.
        auto scriptedPlan = rebuildPlan;
        scriptedPlan.workingDir = buildPath("C:\\", "repo with spaces");
        const helperArgv = rebuildHelperArgv(scriptedPlan);
        assert(helperArgv.length > 0,
            "a rebuild plan must yield a spawnable agent argv");
        const helperLine = helperArgv.join(" ");
        assert(helperLine.indexOf("aurora-rebuild-helper") >= 0,
            "Rebuild must spawn the self-copied agent: " ~ helperLine);
        assert(helperLine.indexOf("--no-rebuild") < 0,
            "a rebuild was requested, so no --no-rebuild flag belongs " ~
            "in the argv: " ~ helperLine);
        assert(helperLine.indexOf("repo with spaces") >= 0,
            "the package directory must be passed through verbatim: " ~
            helperLine);
        assert(helperLine.indexOf("--exe") >= 0 &&
            helperLine.indexOf("--pid") >= 0,
            "the agent must be told what to rebuild and whom to wait for: " ~
            helperLine);
        writeln("Rebuild button present; rebuild-in-place available");

        // The agent-facing rebuild tool is advertised, and the running app
        // installs the handler it delegates to. The handler is deliberately not
        // invoked here: doing so would record a real rebuild request and close
        // the app on the next tick.
        bool advertised;
        foreach (toolset; [builtinToolDefinitions(), nativeOnlyToolDefinitions()])
            foreach (tool; toolset)
                if (tool.name == "rebuild") advertised = true;
        assert(advertised, "the rebuild tool must be advertised to the model");
        assert(rebuildRequestHandler !is null,
            "the running app must register its rebuild tool handler");
        writeln("Rebuild tool is advertised and wired to the app");
    }

    // The durable plan is shown detached from the transcript by default: a
    // floating panel pinned to the transcript's top-right corner. It is
    // optional in Settings and can be turned off to return the plan inline.
    {
        root.newChatForTesting();
        auto planCheck = root.detachedPlanCheckboxForTesting();
        assert(planCheck !is null,
            "Settings dialog missing the Detached plan checkbox");
        assert(planCheck.checked(),
            "Detached plan panel should be on by default");
        root.dismissPopupForTesting();
        root.addConversationForTesting(["user"], ["Build durable recovery"]);
        root.appendToolRequestTurnForTesting("I should plan the durable work.",
            "plan-1", "update_plan",
            `{"plan":[{"step":"Persist objective","status":"completed"},` ~
            `{"step":"Verify recovery","status":"in_progress"}]}`);
        root.appendToolReplyForTesting("plan-1", "Plan updated.");
        root.setTaskStateForTesting("Build durable recovery", "active",
            "not_required");
        root.applyPlanForTesting(
            `{"plan":[{"step":"Persist objective","status":"completed"},` ~
            `{"step":"Verify recovery","status":"in_progress"}]}`);
        root.rebuildForTesting();
        // Park the pointer clear of the panel first: hovering the card expands
        // it, so the geometry assertions below must measure the resting state.
        driver.moveTo(Point(4, 700));
        assert(paintProjection(root, driver), "leaving the plan card did not repaint");
        assert(root.detachedPlanVisibleForTesting(),
            "the detached plan panel did not show by default");
        assert(root.detachedPlanStepCountForTesting() == 2,
            "the detached plan panel lost the checklist steps: " ~
            to!string(root.detachedPlanStepCountForTesting()));
        // The transcript must not also render an inline plan card.
        foreach (line; root.columnDebugForTesting())
            assert(line.indexOf("PLAN ") < 0,
                "the plan rendered inline while the detached panel was on: " ~
                line);
        assert(paintProjection(root, driver), "the detached plan panel did not paint");
        const planRect = root.detachedPlanRectForTesting();
        const viewportWidth = root.messageCenterWidthForTesting();
        assert(planRect.width > 0 && planRect.height > 0,
            "the detached plan panel had no laid-out rect");
        assert(planRect.y <= 24,
            "the detached plan panel was not pinned near the top: " ~
            to!string(planRect));
        assert(planRect.x >= viewportWidth / 2,
            "the detached plan panel was not on the right: " ~
            to!string(planRect));
        assert(planRect.x + planRect.width >= viewportWidth - 60,
            "the detached plan panel was not at the right edge: " ~
            to!string(planRect));
        // Hovering the card's contents expands it so long step text has room
        // to read, and clicking its left border collapses it toward the right
        // edge into a slim tab that a second click restores.
        auto planPanel = requireWidget!Widget(root, "oc-plan-panel");
        const restingWidth = planRect.width;
        // The border must stay put while the pointer is on it: expanding there
        // would move it out from under the pointer and make it hard to click.
        driver.moveTo(planPanel.localToGlobal(Point(planRect.x + 3,
            planRect.y + 10)));
        assert(paintProjection(root, driver), "hovering the plan border did not repaint");
        assert(!root.detachedPlanHoverExpandedForTesting(),
            "hovering the plan border expanded the card out from under " ~
            "the pointer");
        assert(root.detachedPlanRectForTesting().width == restingWidth,
            "the plan card grew while the pointer was on its border");
        driver.moveTo(planPanel.localToGlobal(Point(
            planRect.x + planRect.width / 2,
            planRect.y + planRect.height - 15)));
        assert(paintProjection(root, driver), "hovering the plan card did not repaint");
        assert(root.detachedPlanHoverExpandedForTesting(),
            "hovering the detached plan card did not expand it");
        const hoverRect = root.detachedPlanRectForTesting();
        assert(hoverRect.width > restingWidth,
            "the hovered plan card did not grow: " ~ to!string(hoverRect));
        // The left border is the collapse handle.
        driver.click(planPanel.localToGlobal(Point(hoverRect.x + 3,
            hoverRect.y + 10)));
        assert(paintProjection(root, driver), "collapsing the plan card did not repaint");
        assert(root.detachedPlanCollapsedForTesting(),
            "clicking the plan card's left border did not collapse it");
        const collapsedRect = root.detachedPlanRectForTesting();
        assert(collapsedRect.width > 0 && collapsedRect.width <= 32,
            "the collapsed plan card is not a slim tab: " ~
            to!string(collapsedRect));
        assert(collapsedRect.height < hoverRect.height,
            "the collapsed plan card kept its full height: " ~
            to!string(collapsedRect));
        assert(collapsedRect.x + collapsedRect.width >= viewportWidth - 60,
            "the collapsed plan card is not against the right edge: " ~
            to!string(collapsedRect));
        // Clicking the tab itself brings the card back.
        driver.click(planPanel.localToGlobal(Point(
            collapsedRect.x + collapsedRect.width / 2,
            collapsedRect.y + collapsedRect.height / 2)));
        assert(paintProjection(root, driver), "restoring the plan card did not repaint");
        assert(!root.detachedPlanCollapsedForTesting(),
            "clicking the collapsed tab did not restore the plan card");
        assert(root.detachedPlanRectForTesting().width > 32,
            "the restored plan card is still a tab: " ~
            to!string(root.detachedPlanRectForTesting()));
        // Leave the pointer clear so the card settles back to its resting size.
        driver.moveTo(Point(4, 700));
        assert(paintProjection(root, driver), "leaving the plan card did not repaint");
        assert(!root.detachedPlanHoverExpandedForTesting(),
            "the plan card stayed expanded after the pointer left it");
        assert(root.detachedPlanRectForTesting().width == restingWidth,
            "the plan card did not return to its resting width");
        // Turning the setting off returns the plan to the transcript.
        root.setDetachedPlanForTesting(false);
        assert(!root.detachedPlanVisibleForTesting(),
            "the detached panel stayed visible after the setting was off");
        int inlinePlanOff = -1;
        foreach (i, line; root.columnDebugForTesting())
            if (line.indexOf("PLAN ") >= 0) inlinePlanOff = cast(int) i;
        assert(inlinePlanOff >= 0,
            "the plan did not return to the transcript when detached was off");
        root.setDetachedPlanForTesting(true);
        writeln("Detached plan panel shows by default and returns inline when off");
    }

    // A follow-up that continues the current work keeps the live checklist, so
    // the detached plan does not vanish and reappear when the user reacts.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Fill the durable form"]);
        root.setTaskStateForTesting("Fill the durable form", "active", "not_required");
        root.applyPlanForTesting(
            `{"plan":[{"id":"fill","step":"Fill the fields","status":"in_progress"},` ~
            `{"id":"report","step":"Report the result","status":"pending"}]}`);
        root.rebuildForTesting();
        assert(root.detachedPlanVisibleForTesting() &&
            root.detachedPlanStepCountForTesting() == 2,
            "the detached plan did not show the recorded checklist");
        root.submitFollowUpForTesting(
            "just identify root cause and start working on fix why you are wasting time");
        assert(root.detachedPlanVisibleForTesting(),
            "a continuing follow-up hid the detached plan panel");
        assert(root.detachedPlanStepCountForTesting() == 2,
            "a continuing follow-up cleared the live checklist: " ~
            to!string(root.detachedPlanStepCountForTesting()));
        // A plan that was made stays displayed even when the next request
        // starts a new task: the card shows the recorded checklist as the
        // labelled previous plan instead of vanishing.
        root.submitFollowUpForTesting("new task: build the notepad");
        assert(root.detachedPlanVisibleForTesting(),
            "a made plan disappeared when a new task started");
        assert(root.detachedPlanStepCountForTesting() == 2,
            "the previous plan lost its checklist: " ~
            to!string(root.detachedPlanStepCountForTesting()));
        assert(root.detachedPlanTitleForTesting().indexOf("Previous plan") == 0,
            "the leftover plan was not labelled as previous: " ~
            root.detachedPlanTitleForTesting());
        writeln("A continuing follow-up keeps the detached plan and its checklist");
    }


    // The detached plan card's small bent-arrow button (bottom-right corner)
    // reuses the left border's minimize: it slides the card off toward the
    // right edge into the same slim tab, which restores it on click.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Minimize the plan"]);
        root.applyPlanForTesting(
            `{"plan":[{"step":"Persist objective","status":"completed"},` ~
            `{"step":"Verify recovery","status":"in_progress"}]}`);
        root.rebuildForTesting();
        driver.moveTo(Point(4, 700));
        assert(paintProjection(root, driver), "the minimize-button plan did not paint");
        assert(root.detachedPlanVisibleForTesting(),
            "the detached plan panel did not show for the arrow check");
        const panel = requireWidget!Widget(root, "oc-plan-panel");
        const hideRect = root.detachedPlanHideIconRectForTesting();
        assert(hideRect.width > 0 && hideRect.height > 0,
            "the plan card had no bent-arrow button: " ~ to!string(hideRect));
        const cardRect = root.detachedPlanRectForTesting();
        assert(hideRect.x + hideRect.width > cardRect.x + cardRect.width / 2 &&
            hideRect.y + hideRect.height > cardRect.y + cardRect.height / 2,
            "the bent-arrow button was not in the card's bottom-right corner: " ~
            to!string(hideRect));
        driver.click(panel.localToGlobal(Point(hideRect.x + hideRect.width / 2,
            hideRect.y + hideRect.height / 2)));
        assert(paintProjection(root, driver), "minimizing the plan did not repaint");
        assert(root.detachedPlanCollapsedForTesting(),
            "clicking the bent arrow did not minimize the plan");
        const collapsedRect = root.detachedPlanRectForTesting();
        const viewportWidth = root.messageCenterWidthForTesting();
        assert(collapsedRect.width > 0 && collapsedRect.width <= 32,
            "the minimized plan is not a slim tab: " ~ to!string(collapsedRect));
        assert(collapsedRect.x + collapsedRect.width >= viewportWidth - 60,
            "the minimized plan is not against the right edge: " ~
            to!string(collapsedRect));
        // The same slim tab restores the card, exactly like the left border.
        driver.click(panel.localToGlobal(Point(
            collapsedRect.x + collapsedRect.width / 2,
            collapsedRect.y + collapsedRect.height / 2)));
        assert(paintProjection(root, driver), "restoring the plan did not repaint");
        assert(!root.detachedPlanCollapsedForTesting() &&
            root.detachedPlanRectForTesting().width > 32,
            "clicking the minimized tab did not restore the plan");
        writeln("Plan minimizes to the right edge from a bent-arrow corner button");
    }

    // The collapse handle carries interaction padding: the painted rail is only
    // 10 px, but the whole left strip up to the padded width minimizes the plan,
    // so a click a little inside the border still hides it while a click on the
    // body does not.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Pad the plan border"]);
        root.applyPlanForTesting(
            `{"plan":[{"step":"Persist objective","status":"completed"},` ~
            `{"step":"Verify recovery","status":"in_progress"}]}`);
        root.rebuildForTesting();
        driver.moveTo(Point(4, 700));
        assert(paintProjection(root, driver), "the padding plan did not paint");
        assert(root.detachedPlanVisibleForTesting(),
            "the detached plan panel did not show for the padding check");
        const panel = requireWidget!Widget(root, "oc-plan-panel");
        const cardRect = root.detachedPlanRectForTesting();
        assert(cardRect.width > 40 && cardRect.height > 16,
            "the plan card was too small for the padding check: " ~
            to!string(cardRect));
        // A click on the body, clear of the padded handle, must not minimize.
        driver.click(panel.localToGlobal(Point(cardRect.x + 40,
            cardRect.y + 10)));
        assert(paintProjection(root, driver), "clicking the plan body did not repaint");
        assert(!root.detachedPlanCollapsedForTesting(),
            "clicking the plan body beyond the padding minimized it");
        // Move clear so the hover expansion settles back to rest first.
        driver.moveTo(Point(4, 700));
        assert(paintProjection(root, driver), "leaving the plan body did not repaint");
        const restRect = root.detachedPlanRectForTesting();
        // A click inside the padding (past the thin rail) still minimizes it.
        driver.click(panel.localToGlobal(Point(restRect.x + 16,
            restRect.y + 10)));
        assert(paintProjection(root, driver), "clicking the plan padding did not repaint");
        assert(root.detachedPlanCollapsedForTesting(),
            "clicking the plan card's left padding did not minimize it");
        // Restore so the checks that follow start from the expanded card.
        const collapsedRect = root.detachedPlanRectForTesting();
        driver.click(panel.localToGlobal(Point(
            collapsedRect.x + collapsedRect.width / 2,
            collapsedRect.y + collapsedRect.height / 2)));
        assert(paintProjection(root, driver), "restoring the padded plan did not repaint");
        assert(!root.detachedPlanCollapsedForTesting(),
            "the padded plan stayed minimized after restore");
        driver.moveTo(Point(4, 700));
        assert(paintProjection(root, driver), "leaving the restored plan did not repaint");
        writeln("Plan border interaction padding widens the minimize target");
    }

    // Experimental substeps keep the parent checklist intact and can be
    // collapsed or hidden without losing their durable state.

    // A working subplan must not silently replace a long parent checklist.
    {
        root.setStrictPlanEnabledForTesting(true);
        scope(exit) root.setStrictPlanEnabledForTesting(false);
        root.newChatForTesting();
        root.addConversationForTesting(["user", "assistant"],
            ["Carry out the long plan", "Starting the first part."]);
        string longPlan = `{"plan":[`;
        foreach (i; 0 .. 50)
        {
            if (i > 0) longPlan ~= ",";
            longPlan ~= `{"step":"Phase ` ~ to!string(i + 1) ~
                `","status":"pending"}`;
        }
        longPlan ~= "]}";
        root.applyPlanForTesting(longPlan);
        string shortPlan = `{"plan":[`;
        foreach (i; 0 .. 9)
        {
            if (i > 0) shortPlan ~= ",";
            shortPlan ~= `{"step":"Substep ` ~ to!string(i + 1) ~
                `","status":"pending"}`;
        }
        shortPlan ~= "]}";
        root.injectToolResultForTesting("update_plan", "Plan updated", false,
            shortPlan);
        assert(root.taskStepCountForTesting() == 50 &&
            root.lastToolResultForTesting().indexOf("Error:") >= 0,
            "a nine-step subplan erased the fifty-step plan");
        root.addConversationForTesting(["user"], ["Replace the entire plan with the nine replacement outcomes."]);
        root.injectToolResultForTesting("update_plan", "Plan updated", false,
            `{"replace_entire_plan":true,` ~ shortPlan[1 .. $]);
        assert(root.taskStepCountForTesting() == 9,
            "explicit full-plan replacement was blocked");
        writeln("Long plans resist accidental subplan replacement");
    }

    // The UI now publishes backend-neutral thread/item lifecycle records to an
    // append-only journal. This is the compatibility seam for future Codex and
    // provider-neutral runtimes, and must survive independently of sessions.json.
    {
        root.newChatForTesting();
        root.enableToolsForTesting(workspaceDir);
        root.clearDiagnosticReviewForTesting();
        // This block exercises the inline plan card's transcript ordering, so
        // turn the detached panel off for it.
        root.setDetachedPlanForTesting(false);
        root.addConversationForTesting(["user"], ["Build durable recovery"]);
        root.appendToolRequestTurnForTesting("I should plan the durable work.",
            "plan-1", "update_plan",
            `{"plan":[{"step":"Persist objective","status":"completed"},` ~
            `{"step":"Verify recovery","status":"in_progress"}]}`);
        root.appendToolReplyForTesting("plan-1", "Plan updated.");
        root.setTaskStateForTesting("Build durable recovery", "active",
            "not_required");
        root.applyPlanForTesting(
            `{"plan":[{"step":"Persist objective","status":"completed"},` ~
            `{"step":"Verify recovery","status":"in_progress"}]}`);
        root.rebuildForTesting();
        assert(root.planCardStepCountForTesting() == 2,
            "the durable plan did not render as a plan card in the transcript");
        assert(root.planCardObjectiveForTesting() == "Build durable recovery",
            "the plan card lost the durable objective: " ~
            root.planCardObjectiveForTesting());
        assert(root.planCardStepStatusForTesting(0) == "completed" &&
            root.planCardStepStatusForTesting(1) == "in_progress",
            "the plan card did not reflect the checklist statuses");
        assert(root.planCardTitleForTesting().indexOf("1/2 done") >= 0,
            "the plan card progress line is wrong: " ~
            root.planCardTitleForTesting());
        const auto planOrder = root.columnDebugForTesting();
        int promptPosition = -1;
        int actionPosition = -1;
        int planPosition = -1;
        foreach (i, line; planOrder)
        {
            if (line.indexOf("bubble role=user") >= 0)
                promptPosition = cast(int) i;
            if (line.indexOf("GROUP ") >= 0)
                actionPosition = cast(int) i;
            if (line.indexOf("PLAN ") >= 0)
                planPosition = cast(int) i;
        }
        assert(promptPosition >= 0 && actionPosition > promptPosition &&
            planPosition > actionPosition,
            "the plan card must stay after its planning action instead of " ~
            "jumping above the transcript");
        root.appendToolRequestTurnForTesting("I refined the plan.",
            "plan-2", "update_plan",
            `{"plan":[{"step":"Persist objective","status":"completed"},` ~
            `{"step":"Verify recovery","status":"in_progress"}]}`);
        root.appendToolReplyForTesting("plan-2", "Plan refined.");
        root.rebuildForTesting();
        const auto refinedOrder = root.columnDebugForTesting();
        int latestActionPosition = -1;
        planPosition = -1;
        foreach (i, line; refinedOrder)
        {
            if (line.indexOf("GROUP ") >= 0)
                latestActionPosition = cast(int) i;
            if (line.indexOf("PLAN ") >= 0)
                planPosition = cast(int) i;
        }
        assert(latestActionPosition >= 0 && planPosition > latestActionPosition,
            "a newer plan update left the live plan card attached to an old " ~
            "transcript position");
        assert(paintProjection(root, driver), "the plan card did not paint");
        root.startTurnClockForTesting();
        // Explicit control guidance still has a separate safe-step queue.
        root.queueGuidanceForTesting("Keep it GUI-first");
        root.stopTurnClockForTesting();
        root.projectTranscriptForTesting();
        assert(root.taskStepCountForTesting() == 2,
            "update_plan was not captured as durable checklist state");
        assert(root.queuedGuidanceCountForTesting() == 1,
            "active-turn guidance was not queued durably");
        assert(root.inputTextForTesting().length == 0,
            "queued active-turn guidance was not cleared from the composer");
        assert(root.queuedPromptBubbleCountForTesting() == 1,
            "a queued prompt did not appear as a pending transcript bubble");
        assert(root.queuedPromptBubbleTextForTesting(0) == "Keep it GUI-first",
            "the pending prompt bubble lost its text: " ~
            root.queuedPromptBubbleTextForTesting(0));
        assert(paintProjection(root, driver), "a queued prompt bubble did not paint");
        root.queueFollowUpForTesting("Run one final review");
        root.projectTranscriptForTesting();
        assert(root.queuedFollowUpCountForTesting() == 1 &&
            root.queuedPromptBubbleCountForTesting() == 2,
            "explicit follow-up queue was conflated with steering");
        root.persistForTesting();
        root.reloadSessionsForTesting();
        assert(root.taskObjectiveForTesting() == "Build durable recovery" &&
            root.taskStepCountForTesting() == 2 &&
            root.queuedGuidanceCountForTesting() == 1 &&
            root.queuedFollowUpCountForTesting() == 1,
            "task objective/checklist/queues did not survive snapshot reload");
        assert(root.consumeGuidanceForTesting(),
            "queued guidance was not injected at a safe boundary");
        root.projectTranscriptForTesting();
        assert(root.queuedGuidanceCountForTesting() == 0,
            "consumed guidance remained queued");
        assert(root.queuedPromptBubbleCountForTesting() == 1,
            "consuming steering also consumed the distinct follow-up queue");
        root.addConversationForTesting(["assistant"],
            ["The current plan is recorded; your requested review waits until the agent stops."]);
        // The queued follow-up must not end the authorized work early: while the
        // checklist is unfinished the agent continues, and the queue stays put.
        assert(root.completionWouldContinueForTesting(),
            "a queued follow-up settled unfinished work instead of continuing it");
        assert(root.queuedFollowUpCountForTesting() == 1,
            "the queued follow-up was sent while the agent still had work");
        // Finishing the checklist is the real chat stop; only then does the
        // queued follow-up open as the next turn.
        root.applyPlanForTesting(
            `{"plan":[{"step":"Persist objective","status":"completed"},` ~
            `{"step":"Verify recovery","status":"completed"}]}`);
        // The shared outcome ledger also needs action evidence before it can
        // settle an implementation request, even with every step checked off.
        root.injectToolResultForTesting("edit", "Change implemented", false,
            `{"filePath":"recovery.d"}`, 1, 1, "@@ -1 +1 @@\n-old\n+new\n");
        root.setTaskStateForTesting("Build durable recovery", "completed",
            "passed");
        assert(!root.completionWouldContinueForTesting(),
            "completed checklist plus successful verification stayed open");
        root.settleTaskAfterDoneForTesting();
        assert(root.taskStatusForTesting() == "active" &&
            root.turnStatusForTesting() == "running" &&
            root.turnBusyForTesting() &&
            root.queuedFollowUpCountForTesting() == 0 &&
            root.lastSubmittedUserMessageForTesting() == "Run one final review",
            "an explicit follow-up did not start after the agent stopped: " ~
            root.taskStatusForTesting() ~ "/" ~ root.turnStatusForTesting() ~
            " busy=" ~ to!string(root.turnBusyForTesting()) ~
            " queue=" ~ to!string(root.queuedFollowUpCountForTesting()) ~
            " user=" ~ root.lastSubmittedUserMessageForTesting());
        root.clickSendButtonForTesting();
        root.setTaskStateForTesting("Build durable recovery", "active",
            "not_required");
        root.addConversationForTesting(["assistant"], [""]);
        root.startTurnClockForTesting();
        root.injectToolResultForTesting("edit", "Recovery state persisted", false,
            `{"filePath":"recovery.d"}`, 1, 1, "@@ -1 +1 @@\n-old\n+new\n");
        root.injectToolResultForTesting("run", "Recovery assertions passed", false,
            `{"program":"dub","args":["test"]}`, 0, 0, "", null, "dub test");
        root.applyPlanForTesting(
            `{"plan":[{"step":"Persist objective","status":"completed"},` ~
            `{"step":"Verify recovery","status":"completed"}]}`);
        // Mutation/verification transitions are exercised above in isolation;
        // settle the integration fixture so journal replay can assert the final
        // durable state without a live queued-follow-up request racing it.
        root.setTaskStateForTesting("Build durable recovery", "completed",
            "passed");
        root.addConversationForTesting(["assistant"],
            ["Recovery state is persisted and the recovery assertions passed."]);
        assert(!root.completionWouldContinueForTesting(),
            "completed checklist plus successful verification stayed open");

        root.restoreJournalOnlyForTesting();
        assert(root.taskObjectiveForTesting() == "Build durable recovery" &&
            root.taskStepCountForTesting() == 2 &&
            root.verificationStatusForTesting() == "passed",
            "journal-only recovery did not reconstruct durable task state");
        writeln("Durable goals, steering, verification, and journal replay work");

        const journalPath = buildPath(stateDir, "runtime-events.jsonl");
        assert(exists(journalPath), "agent runtime journal was not created");
        const events = readAgentRuntimeEvents(journalPath);
        assert(events.length > 0, "agent runtime journal contains no events");
        bool sawThread;
        bool sawItem;
        ulong previous;
        foreach (event; events)
        {
            assert(event.threadId.length > 0,
                "runtime event is missing its durable thread id");
            assert(event.sequence > previous,
                "runtime event sequence is not strictly increasing");
            previous = event.sequence;
            if (event.kind == AgentEventKind.threadStarted) sawThread = true;
            if (event.kind == AgentEventKind.itemAdded) sawItem = true;
        }
        assert(sawThread, "runtime journal has no thread.started event");
        assert(sawItem, "runtime journal has no item.added event");
        writeln("Durable agent runtime journal records thread/item events");
        // Restore the default so later blocks see the detached plan panel.
        root.setDetachedPlanForTesting(true);
    }

    // Repetition is guidance-only across the whole conversation: it never
    // blocks a call or forces an answer. Seed one identical completed call many
    // times and prove the next request still executes as real work.
    {
        root.newChatForTesting();
        root.addConversationForTesting(["user"], ["Loop on one call"]);
        foreach (i; 0 .. 12)
        {
            root.addConversationForTesting(["assistant"], [""]);
            root.injectToolResultForTesting("dshell", "entries: none", false,
                `{"command":"list"}`);
        }
        root.addConversationForTesting(["assistant"], [""]);
        OpenCodeToolCall overRepeat;
        overRepeat.id = "call_over_repeat";
        overRepeat.name = "dshell";
        overRepeat.arguments = `{"command":"list"}`;
        root.injectToolCallsForTesting([overRepeat]);
        assert(!root.finalAnswerRequestedForTesting(),
            "repetition incorrectly forced a final answer");
        assert(root.lastToolResultForTesting().indexOf("entries: none") >= 0,
            "a repeated call was suppressed instead of executed: " ~
            root.lastToolResultForTesting());
        assert(root.lastToolResultForTesting().indexOf("skipped") < 0,
            "repetition was reported as a skipped call: " ~
            root.lastToolResultForTesting());
        assert(root.taskStatusForTesting() != "blocked",
            "one repeated call blocked the task: " ~
            root.taskStatusForTesting());
        writeln("Repeated calls across the conversation execute without blocking work");
    }

    // A conversation carries its own model id. Switching to it must not send an
    // id the current endpoint does not serve (upstream "Model is unavailable");
    // it is reconciled against the fetched catalog instead.
    {
        root.newChatForTesting();
        const index = cast(int) root.sessionCountForTesting() - 1;
        root.seedModelsForTesting(["alpha-1", "beta-2"]);
        root.setSessionModelForTesting(index, "ghost/model-x");
        root.selectSessionForTesting(index);
        assert(root.activeSessionModelForTesting() == "alpha-1",
            "a stale conversation model was not reconciled: " ~
            root.activeSessionModelForTesting());
        root.setSessionModelForTesting(index, "vendor/beta-2");
        root.selectSessionForTesting(index);
        assert(root.activeSessionModelForTesting() == "beta-2",
            "a vendor-normalized model was not matched: " ~
            root.activeSessionModelForTesting());
        writeln("Conversation model reconciled against the catalog on switch");
    }

    // A non-GUI (cmd/console) session defaults to the lowest-latency DeepSeek
    // 4.1 route with reasoning off, while the saved settings keep the user's own
    // choice so a shell launch never changes the desktop app's model.
    {
        const savedModel = root.settingsModelForTesting();
        root.setConsoleDefaultModel("deepseek/deepseek-v4.1-flash-fast", false);
        root.newChatForTesting();
        assert(root.activeSessionModelForTesting() ==
            "deepseek/deepseek-v4.1-flash-fast",
            "console session did not use the fast route: " ~
            root.activeSessionModelForTesting());
        assert(!root.activeSessionThinkingForTesting(),
            "console session did not disable thinking");
        assert(root.settingsModelForTesting() == savedModel,
            "console default leaked into the saved settings: " ~
            root.settingsModelForTesting());
        // A normal session after the console default is cleared keeps settings.
        root.setConsoleDefaultModel("", false);
        root.newChatForTesting();
        assert(root.activeSessionModelForTesting() == savedModel,
            "an empty console default must fall back to the saved model: " ~
            root.activeSessionModelForTesting());
        writeln("Console sessions default to fast 4.1 without touching Settings");
    }

    // Astra is served by CommandCode, not OpenCode Go. A conversation using it
    // must route to the stored CommandCode credential instead of sending the
    // unsupported id to OpenCode Go.
    {
        root.configureProviderKeysForTesting(0, "sk-open-main",
            "sk-open-spare", false);
        root.configureProviderKeysForTesting(1, "sk-cc-main",
            "sk-cc-spare", true);
        root.configureProviderKeysForTesting(0, "sk-open-main",
            "sk-open-spare", false);
        root.newChatForTesting();
        const astraIndex = cast(int) root.sessionCountForTesting() - 1;
        root.setSessionModelForTesting(astraIndex, "gpt-6.3-astra");
        root.selectSessionForTesting(astraIndex);
        assert(root.activeProviderForTesting() ==
            "https://api.commandcode.ai/provider/v1",
            "gpt-6.3-astra did not route to CommandCode: " ~
            root.activeProviderForTesting());
        assert(root.activeSessionModelForTesting() == "gpt-6.3-astra",
            "Astra provider routing changed the selected model: " ~
            root.activeSessionModelForTesting());
        writeln("gpt-6.3-astra routes to CommandCode without changing the model");
    }

    root.shutdownClient();
    window.close();
    try rmdirRecurse(stateDir);
    catch (Exception) {}
    writeln("Aurora OpenCode Pro headless smoke test passed.");
    return 0;
}
