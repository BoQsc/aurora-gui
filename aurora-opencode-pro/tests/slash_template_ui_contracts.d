module slash_template_ui_contracts;

// The composer's "/" selector end to end: typing a leading slash shows the
// same starter templates the empty state offers, typing filters them, Up/Down
// move the highlight, Enter inserts the template, Escape hides the list, and a
// real pointer click picks a row. Choosing a template never sends a message.

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.conv : to;
import std.file : mkdirRecurse, tempDir;
import std.path : buildPath;
import std.stdio : writeln;
import std.utf : toUTF32;

int main()
{
    const directory = buildPath(tempDir(),
        "aurora-slash-template-" ~ to!string(MonoTime.currTime.ticks));
    const workspace = buildPath(directory, "workspace");
    mkdirRecurse(workspace);
    setOpencodeStateDirectoryForTesting(directory);
    Settings settings;
    settings.baseUrl = "http://127.0.0.1:9/v1";
    settings.apiKey = "fixture";
    settings.model = "slash-template-fixture";
    settings.workspace = workspace;
    settings.quickTitle = false;
    saveSettings(settings);

    WindowOptions options;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window);
    window.setRoot(root);
    scope (exit) root.shutdownClient();
    auto driver = new UiTestDriver(window);

    const startup = MonoTime.currTime + 5.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < startup)
    {
        window.onNativeTick(0.02);
        root.projectTranscriptForTesting();
        assert(driver.paint(), "startup paint failed");
        Thread.sleep(1.msecs);
    }

    root.newChatForTesting();
    root.tickTree(0.02);
    assert(driver.paint(), "the empty conversation did not paint");

    // The selector's template set is exactly the empty state's starters: the
    // visible pills plus the historical ones folded behind "More".
    const introLabels = root.introSuggestionsForTesting();
    const introPrompts = root.introSuggestionPromptsForTesting();
    const extras = root.introExtraSuggestionsForTesting();
    const allLabels = root.slashTemplateLabelsForTesting();
    const allPrompts = root.slashTemplatePromptsForTesting();
    assert(allLabels.length == allPrompts.length,
        "template labels and prompts must stay parallel");
    assert(allLabels.length == introLabels.length + extras.length,
        "the slash selector should offer every empty-state starter");
    foreach (i, label; introLabels)
    {
        assert(allLabels[i] == label, "visible starter missing from slash list: " ~ label);
        assert(allPrompts[i] == introPrompts[i],
            "slash list changed the starter's inserted prompt");
    }
    foreach (i, label; extras)
        assert(allLabels[introLabels.length + i] == label,
            "historical starter missing from slash list: " ~ label);

    int explainIndex = -1;
    foreach (i, label; allLabels)
        if (label == "Explain this codebase") explainIndex = cast(int) i;
    assert(explainIndex >= 0,
        "the fixture needs the historical Explain starter");
    const explainPrompt = allPrompts[explainIndex];

    // A leading slash opens the full list; it is anchored above the composer.
    root.focusComposerForTesting();
    driver.text("/");
    root.tickTree(0.02);
    assert(root.slashMenuVisibleForTesting(),
        "a leading slash did not open the template selector");
    assert(root.slashMenuLabelsForTesting() == allLabels,
        "the unfiltered selector did not offer every template");
    assert(root.slashMenuSelectedForTesting() == 0,
        "the first template should be highlighted initially");
    assert(root.inputTextForTesting() == "/",
        "opening the selector must not rewrite the typed slash");
    assert(driver.paint(), "the slash template selector did not paint");
    const panel = root.slashMenuPanelForTesting();
    assert(panel.width > 0 && panel.height > 0,
        "the slash template panel was not laid out");
    const composer = root.slashMenuRowForTesting(0);
    assert(composer.width > 0 && composer.height > 0,
        "the slash template rows were not laid out");
    window.saveScreenshot("build/slash-template-menu.ppm");

    // Typing after the slash filters by label or inserted prompt.
    driver.text("explain");
    root.tickTree(0.02);
    const filtered = root.slashMenuLabelsForTesting();
    assert(filtered.length == 1 && filtered[0] == "Explain this codebase",
        "the typed query did not filter the template list");
    assert(root.slashMenuSelectedForTesting() == 0,
        "a changed query should reset the highlight to the first match");
    driver.pressKey(Key.enter);
    root.tickTree(0.02);
    assert(root.inputTextForTesting() == explainPrompt,
        "Enter did not insert the highlighted template: " ~
        root.inputTextForTesting());
    assert(!root.slashMenuVisibleForTesting(),
        "the selector stayed open after a template was inserted");
    assert(root.messageCountForTesting() == 0,
        "choosing a template sent a message instead of only filling the prompt");

    // Up/Down move the highlight and Enter inserts that template.
    root.setInputForTesting("");
    root.focusComposerForTesting();
    driver.text("/");
    root.tickTree(0.02);
    assert(root.slashMenuSelectedForTesting() == 0);
    driver.pressKey(Key.down);
    assert(root.slashMenuSelectedForTesting() == 1,
        "Down did not move the template highlight");
    driver.pressKey(Key.down);
    assert(root.slashMenuSelectedForTesting() == 2,
        "Down did not continue through the template list");
    driver.pressKey(Key.up);
    assert(root.slashMenuSelectedForTesting() == 1,
        "Up did not move the template highlight back");
    driver.pressKey(Key.enter);
    root.tickTree(0.02);
    assert(root.inputTextForTesting() == allPrompts[1],
        "Enter inserted the wrong template after keyboard navigation");

    // Every template is reachable, including the last one beyond the visible
    // rows; the list scrolls with the highlight.
    root.setInputForTesting("");
    root.focusComposerForTesting();
    driver.text("/");
    root.tickTree(0.02);
    assert(driver.paint(), "the selector did not paint before scrolling");
    const last = cast(int) allLabels.length - 1;
    foreach (_; 0 .. last) driver.pressKey(Key.down);
    root.tickTree(0.02);
    assert(root.slashMenuSelectedForTesting() == last,
        "keyboard navigation could not reach the last template");
    assert(driver.paint(), "the scrolled selector did not paint");
    assert(root.slashMenuRowEntryForTesting(6) == last,
        "the last template was not scrolled into the visible rows");
    driver.pressKey(Key.enter);
    root.tickTree(0.02);
    assert(root.inputTextForTesting() == allPrompts[last],
        "the last template could not be inserted");

    // Escape hides the list without removing the typed slash, and the next
    // typed character reopens it with a fresh query.
    root.setInputForTesting("");
    root.focusComposerForTesting();
    driver.text("/");
    root.tickTree(0.02);
    assert(root.slashMenuVisibleForTesting());
    driver.pressKey(Key.escape);
    root.tickTree(0.02);
    assert(!root.slashMenuVisibleForTesting(),
        "Escape did not dismiss the template selector");
    assert(root.inputTextForTesting() == "/",
        "Escape removed the typed slash from the composer");
    driver.text("e");
    root.tickTree(0.02);
    assert(root.slashMenuVisibleForTesting(),
        "typing after Escape did not reopen the filtered selector");

    // A real click on a row inserts that template through the normal hit-test
    // and dispatch path.
    root.setInputForTesting("");
    root.focusComposerForTesting();
    driver.text("/");
    root.tickTree(0.02);
    assert(driver.paint(), "the selector could not paint before a click");
    const clickedRow = root.slashMenuRowForTesting(2);
    const clickedEntry = root.slashMenuRowEntryForTesting(2);
    assert(clickedEntry == 2, "visible row 2 should show template 2");
    assert(clickedRow.width > 0 && clickedRow.height > 0,
        "the clicked row has no bounds");
    driver.click(Point(clickedRow.x + clickedRow.width / 2,
        clickedRow.y + clickedRow.height / 2));
    root.tickTree(0.02);
    assert(root.inputTextForTesting() == allPrompts[2],
        "a click on a template row inserted the wrong prompt: " ~
        root.inputTextForTesting());
    assert(!root.slashMenuVisibleForTesting(),
        "the selector stayed open after a row click");

    // Clicking away removes the slash token and hides the selector. Clicking
    // the composer itself is the most common "away" target.
    root.setInputForTesting("");
    root.focusComposerForTesting();
    driver.text("/");
    root.tickTree(0.02);
    assert(root.slashMenuVisibleForTesting());
    const composerRect = root.composerInputGlobalForTesting();
    assert(composerRect.width > 0 && composerRect.height > 0,
        "the composer input has no bounds");
    driver.click(Point(composerRect.x + 20, composerRect.y + 10));
    root.tickTree(0.02);
    assert(!root.slashMenuVisibleForTesting(),
        "clicking the composer did not hide the selector");
    assert(root.inputTextForTesting().length == 0,
        "clicking the composer did not clear the slash: " ~
        root.inputTextForTesting());

    // Only the slash token is removed; surrounding prompt text stays.
    root.setInputForTesting("keep me\n");
    root.focusComposerForTesting();
    driver.text("/");
    root.tickTree(0.02);
    assert(root.slashMenuVisibleForTesting());
    const transcriptPoint = Point(820, 420);
    const panelRect = root.slashMenuPanelForTesting();
    assert(!panelRect.contains(transcriptPoint),
        "the click-away fixture point must be outside the selector");
    driver.click(transcriptPoint);
    root.tickTree(0.02);
    assert(!root.slashMenuVisibleForTesting(),
        "clicking the transcript did not hide the selector");
    assert(root.inputTextForTesting() == "keep me\n",
        "clicking away removed more than the slash token: " ~
        root.inputTextForTesting());

    // The whole token is cleared even when the caret sits inside it.
    root.setInputForTesting("");
    root.focusComposerForTesting();
    driver.text("/explain");
    root.tickTree(0.02);
    assert(root.slashMenuVisibleForTesting());
    foreach (_; 0 .. 4) driver.pressKey(Key.left);
    root.tickTree(0.02);
    assert(root.slashMenuVisibleForTesting(),
        "moving the caret inside the token closed the selector");
    driver.click(Point(composerRect.x + 20, composerRect.y + 10));
    root.tickTree(0.02);
    assert(root.inputTextForTesting().length == 0,
        "clicking away left part of the slash token: " ~
        root.inputTextForTesting());

    // A slash in the middle of a sentence is ordinary text, not a request.
    root.setInputForTesting("");
    root.focusComposerForTesting();
    driver.text("look at /");
    root.tickTree(0.02);
    assert(!root.slashMenuVisibleForTesting(),
        "a mid-line slash opened the template selector");
    assert(root.inputTextForTesting() == "look at /",
        "ordinary prose around a slash was rewritten");

    // Existing slash directives have no matching starter, so the selector
    // stays out of their way and Enter keeps sending them normally.
    foreach (command; ["/review", "/goal", "/btw"])
    {
        root.setInputForTesting("");
        root.focusComposerForTesting();
        driver.text(toUTF32(command));
        root.tickTree(0.02);
        assert(!root.slashMenuVisibleForTesting(),
            command ~ " opened the template selector");
        assert(root.inputTextForTesting() == command,
            command ~ " was rewritten by the template selector");
    }

    // No match hides the list without touching what the user typed.
    root.setInputForTesting("");
    root.focusComposerForTesting();
    driver.text("/");
    root.tickTree(0.02);
    driver.text("zzzz");
    root.tickTree(0.02);
    assert(!root.slashMenuVisibleForTesting(),
        "the selector stayed open with no matching template");
    assert(root.inputTextForTesting() == "/zzzz",
        "filtering with no match changed the typed text");

    writeln("The composer's slash template selector opens, filters, inserts " ~
        "and dismisses correctly");
    return 0;
}
