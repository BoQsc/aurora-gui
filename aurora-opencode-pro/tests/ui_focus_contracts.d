module ui_focus_contracts;

// Composer typing must stay focused and intact while background conversations
// stream/settle and while the visible transcript rebuilds. Focus is part of the
// UI responsiveness budget: a background update that steals focus or discards
// the draft makes the app feel frozen even when frame timings look acceptable.

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core : opencodeTheme, setOpencodeStateDirectoryForTesting;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.conv : to;
import std.file : mkdirRecurse, write;
import std.path : buildPath;
import std.process : environment;
import std.stdio : writeln;
import std.string : endsWith;

private Widget findWidget(Widget root, string id)
{
    if (root.id() == id) return root;
    foreach (child; root.children())
        if (auto found = findWidget(child, id)) return found;
    return null;
}

private void addHistory(OpenCodeRoot root, int messages, string label)
{
    enum chunk = 64;
    for (int start = 0; start < messages; start += chunk)
    {
        const end = start + chunk < messages ? start + chunk : messages;
        string[] roles, bodies;
        roles.length = end - start;
        bodies.length = end - start;
        foreach (i; start .. end)
        {
            const slot = i - start;
            roles[slot] = i % 2 ? "assistant" : "user";
            bodies[slot] = label ~ " message " ~ to!string(i) ~
                "\n\nRepresentative history text with **markdown** and `code`.";
        }
        root.addConversationForTesting(roles, bodies);
        root.flushJournalForTesting();
    }
}

int main()
{
    const state = buildPath(environment.get("TEMP", "."),
        "aurora-ui-focus-" ~ to!string(MonoTime.currTime.ticks));
    mkdirRecurse(state);
    setOpencodeStateDirectoryForTesting(state);
    write(buildPath(state, "settings.json"),
        `{"baseUrl":"http://127.0.0.1:9","apiKey":"fixture","model":"fixture",` ~
        `"toolsEnabled":false,"quickTitle":false,"composerSuggestion":false,` ~
        `"emergencyReport":false,"experimentalFollowUpSuggestions":false}`);
    WindowOptions options;
    options.width = 1000;
    options.height = 700;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window);
    window.setRoot(root);
    scope (exit) root.shutdownClient();
    auto driver = new UiTestDriver(window);
    const ready = MonoTime.currTime + 10.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < ready)
    {
        root.tickTree(0.02);
        Thread.sleep(5.msecs);
    }
    assert(!root.startupPendingForTesting(), "startup restore did not finish");

    // A background chat is actively streaming while the visible chat is open.
    root.newChatForTesting();
    const background = root.currentSessionForTesting();
    root.addConversationForTesting(["user"], ["background work"]);
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.newChatForTesting();
    const visible = root.currentSessionForTesting();
    addHistory(root, 160, "Visible chat");
    root.projectTranscriptForTesting();
    assert(driver.paint(), "visible transcript did not paint");
    root.persistForTesting();
    assert(!root.stateDirtyForTesting(), "setup left state dirty");

    auto input = findWidget(root, "oc-input");
    assert(input !is null, "composer input is missing");
    input.requestFocus();
    assert(input.focused(), "composer input did not take focus");
    const draft = "typing while background chat works";
    driver.text(to!dstring(draft));
    root.tickTree(0.02);
    assert(root.inputTextForTesting() == draft,
        "composer lost the draft before background events");
    assert(input.focused(), "composer lost focus before background events");

    // Deliver real background stream output through the service loop, then
    // settle the background turn and rebuild the visible transcript.
    root.queueContentInSessionForTesting(background, " streamed background piece");
    root.tickTree(0.02);
    assert(root.lastMessageContentInSessionForTesting(background) ==
            " streamed background piece",
        "background output was not applied");
    assert(input.focused() && root.inputTextForTesting() == draft,
        "background stream event stole focus or cleared the composer draft");

    const rebuildsBefore = root.messageColumnRebuildCountForTesting();
    root.completeTurnInSessionForTesting(background);
    root.tickTree(0.02);
    assert(root.messageColumnRebuildCountForTesting() == rebuildsBefore,
        "background completion rebuilt the visible transcript");
    assert(input.focused() && root.inputTextForTesting() == draft,
        "background completion stole focus or cleared the composer draft");

    root.rebuildForTesting();
    root.projectTranscriptForTesting();
    assert(driver.paint());
    assert(input.focused() && root.inputTextForTesting() == draft,
        "visible transcript rebuild stole focus or cleared the composer draft");

    driver.text(" more"d);
    root.tickTree(0.02);
    assert(root.inputTextForTesting() == draft ~ " more" &&
        root.inputTextForTesting().endsWith(" more"),
        "composer stopped accepting typing after background activity");
    assert(input.focused(), "composer lost focus while continuing to type");

    // Visible-turn activity may rebuild the transcript, but must likewise keep
    // the focused composer and its unsent draft intact.
    root.selectSessionForTesting(visible);
    root.startTurnClockForTesting();
    root.beginStreamForTesting();
    root.streamContentForTesting(" visible assistant reply");
    root.tickTree(0.02);
    assert(input.focused() && root.inputTextForTesting() == draft ~ " more",
        "visible turn activity stole focus or cleared the draft");
    root.finishStreamForTesting();
    root.tickTree(0.02);
    assert(input.focused() && root.inputTextForTesting() == draft ~ " more",
        "visible turn completion stole focus or cleared the draft");

    writeln("PASS composer focus and draft survive background activity and transcript rebuilds");
    return 0;
}
