module thread_history_safety_contracts;

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core : opencodeTheme, setOpencodeStateDirectoryForTesting;
import auroraopencode.restorestore : readThreadHistory, readThreadHistoryPreview;
import auroraopencode.utf8text : sanitizeUtf8, utf8SafeCut;
import core.thread : Thread;
import core.time : MonoTime, seconds, msecs;
import std.array : replicate;
import std.conv : to;
import std.datetime : Clock;
import std.file : mkdirRecurse, readText, write;
import std.json : JSONValue, parseJSON;
import std.path : buildPath;
import std.process : environment;
import std.stdio : writeln;
import std.utf : validate;

private JSONValue threadJson(string prefix, int count)
{
    JSONValue[] messages;
    foreach (i; 0 .. count)
    {
        JSONValue message;
        message["id"] = prefix ~ to!string(i);
        if (i > 0) message["parentId"] = prefix ~ to!string(i - 1);
        message["role"] = i % 2 == 0 ? "user" : "assistant";
        message["content"] = "message " ~ prefix ~ to!string(i);
        messages ~= message;
    }
    JSONValue root;
    root["messages"] = JSONValue(messages);
    return root;
}

/// A thread larger than the lazy-history threshold: every third message is
/// hidden internal context carrying the padding, so the file is giant while
/// the visible transcript stays short to render.
private JSONValue giantThreadJson(string prefix, int count, size_t padding)
{
    JSONValue[] messages;
    foreach (i; 0 .. count)
    {
        JSONValue message;
        message["id"] = prefix ~ to!string(i);
        if (i > 0) message["parentId"] = prefix ~ to!string(i - 1);
        const kind = i % 3;
        if (kind == 2)
        {
            message["role"] = "assistant";
            message["internal"] = true;
            message["content"] = "hidden context " ~ "x".replicate(padding);
        }
        else
        {
            message["role"] = kind == 0 ? "user" : "assistant";
            message["content"] = "message " ~ prefix ~ to!string(i);
        }
        messages ~= message;
    }
    JSONValue root;
    root["messages"] = JSONValue(messages);
    return root;
}

private void verifyBackupRecovery(string state)
{
    const dir = buildPath(state, "restore-unit");
    mkdirRecurse(buildPath(dir, "threads"));
    // A preview save overwrote the live thread with only its last 120 messages.
    auto full = threadJson("m", 140);
    write(buildPath(dir, "threads", "truncated.json.bak"), full.toString());
    auto fullMessages = full["messages"].array;
    JSONValue tail;
    tail["messages"] = JSONValue(fullMessages[20 .. $]);
    write(buildPath(dir, "threads", "truncated.json"), tail.toString());
    auto recovered = readThreadHistory(dir, "truncated");
    assert(!recovered.error.length && recovered.messages.length == 140 &&
        recovered.messages[0].id == "m0",
        "truncated preview file was not recovered from its complete backup");
    assert(recovered.recoveredFromBackup,
        "truncated thread recovery was not reported");
    auto repaired = parseJSON(readText(buildPath(dir, "threads", "truncated.json")));
    assert(repaired["messages"].array.length == 140,
        "recovered history did not repair the live thread file");

    auto fullPreview = threadJson("p", 200);
    write(buildPath(dir, "threads", "preview.json.bak"), fullPreview.toString());
    auto previewMessages = fullPreview["messages"].array;
    JSONValue previewTail;
    previewTail["messages"] = JSONValue(previewMessages[80 .. $]);
    write(buildPath(dir, "threads", "preview.json"), previewTail.toString());
    auto preview = readThreadHistoryPreview(dir, "preview", "p199", 60);
    assert(preview.messages.length == 60 && preview.messages[0].id == "p140" &&
        preview.messages[$ - 1].id == "p199",
        "preview of a truncated thread did not read the complete backup tail");
    assert(preview.hasOlder && preview.recoveredFromBackup,
        "preview did not report older backup pages");
    auto repairedPreview = parseJSON(readText(buildPath(dir, "threads", "preview.json")));
    assert(repairedPreview["messages"].array.length == 200,
        "preview recovery did not repair the live thread file");

    auto healthy = threadJson("h", 10);
    write(buildPath(dir, "threads", "healthy.json"), healthy.toString());
    write(buildPath(dir, "threads", "healthy.json.bak"), healthy.toString());
    auto healthyRead = readThreadHistory(dir, "healthy");
    assert(healthyRead.messages.length == 10 && !healthyRead.recoveredFromBackup,
        "an intact thread was misclassified as preview-truncated");
    writeln("Preview-truncated threads recover and repair from their complete backup");
}

private void verifyInvalidUtf8Recovery(string state)
{
    const dir = buildPath(state, "utf8-unit");
    mkdirRecurse(buildPath(dir, "threads"));
    // A byte-capped search truncation once cut a multi-byte character in half,
    // leaving invalid UTF-8 bytes inside an otherwise complete JSON string.
    const malformed = "{\"messages\":[" ~
        "{\"id\":\"m0\",\"role\":\"user\",\"content\":\"40\xe2\x80\\n\xe2\x80\xa6(search results truncated)\"}," ~
        "{\"id\":\"m1\",\"parentId\":\"m0\",\"role\":\"assistant\",\"content\":\"answer\"}]}";
    write(buildPath(dir, "threads", "utf8.json"), malformed);
    auto loaded = readThreadHistory(dir, "utf8");
    assert(!loaded.error.length && loaded.messages.length == 2,
        "invalid UTF-8 in a saved message blocked conversation loading");
    validate(loaded.messages[0].content);
    assert(loaded.messages[1].content == "answer",
        "message after the malformed text was not loaded");
    auto preview = readThreadHistoryPreview(dir, "utf8", "m1", 2);
    assert(!preview.error.length && preview.messages.length == 2,
        "preview reader rejected a thread containing invalid UTF-8");
    validate(preview.messages[0].content);
    const cut = utf8SafeCut("a\xf0\x9f\x98\x80b", 2);
    assert(cut == 1, "truncation split a multi-byte UTF-8 code point");
    validate(sanitizeUtf8("\xe2\x80tail"));
    writeln("Invalid UTF-8 in saved histories loads leniently and truncation stays on code point boundaries");
}

int main()
{
    const state = buildPath(environment.get("TEMP", "."),
        "aurora-thread-safety-" ~ to!string(Clock.currTime.stdTime));
    mkdirRecurse(buildPath(state, "threads"));
    verifyBackupRecovery(state);
    verifyInvalidUtf8Recovery(state);

    write(buildPath(state, "settings.json"),
        `{"baseUrl":"http://127.0.0.1:9/v1","apiKey":"fixture","model":"fixture",` ~
        `"toolsEnabled":false,"quickTitle":false,"emergencyReport":false,` ~
        `"composerSuggestion":false,"experimentalFollowUpSuggestions":false}`);
    JSONValue index;
    index["version"] = 2;
    index["current"] = 0;
    index["currentId"] = "giant-chat";
    JSONValue current;
    current["id"] = "giant-chat";
    current["title"] = "Giant chat";
    current["model"] = "fixture";
    current["activeLeaf"] = "g269";
    current["turnStatus"] = "completed";
    JSONValue closing;
    closing["id"] = "giant-close";
    closing["title"] = "Giant close";
    closing["model"] = "fixture";
    closing["activeLeaf"] = "c272";
    closing["turnStatus"] = "completed";
    JSONValue editing, sending;
    editing["id"] = "edit"; editing["activeLeaf"] = "e149"; editing["model"] = "fixture";
    sending["id"] = "send"; sending["activeLeaf"] = "s149"; sending["model"] = "fixture";
    index["sessions"] = JSONValue([current, closing, editing, sending]);
    write(buildPath(state, "threads.index.json"), index.toString());
    const chatPath = buildPath(state, "threads", "giant-chat.json");
    const closePath = buildPath(state, "threads", "giant-close.json");
    write(chatPath, giantThreadJson("g", 270, 100_000).toString());
    write(closePath, giantThreadJson("c", 273, 100_000).toString());
    // Keep the actual request tiny while exercising the same paging threshold.
    const pad = `{"padding":"` ~ "x".replicate(8 * 1024 * 1024) ~ `",`;
    write(buildPath(state, "threads", "edit.json"), pad ~ threadJson("e", 150).toString()[1 .. $]);
    write(buildPath(state, "threads", "send.json"), pad ~ threadJson("s", 150).toString()[1 .. $]);

    setOpencodeStateDirectoryForTesting(state);
    WindowOptions options;
    options.width = 1000;
    options.height = 700;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window);
    window.setRoot(root);
    scope (exit) root.shutdownClient();
    auto driver = new UiTestDriver(window);
    void pump()
    {
        root.tickTree(0.02);
        root.projectTranscriptForTesting();
        assert(driver.paint());
        Thread.sleep(2.msecs);
    }
    const startupDeadline = MonoTime.currTime + 15.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < startupDeadline) pump();
    assert(!root.startupPendingForTesting(), "startup restore did not finish");
    const previewDeadline = MonoTime.currTime + 15.seconds;
    while (root.sessionMessageCountForTesting(0) == 0 && MonoTime.currTime < previewDeadline) pump();
    assert(root.sessionMessageCountForTesting(0) == 120,
        "giant thread did not open as its bounded 120-message preview");
    assert(root.hiddenHistoryCountForTesting() > 0,
        "giant preview did not report older messages available");
    assert(root.messageColumnVisualCountForTesting() >= 80,
        "giant preview did not render its preview messages");

    // Saving while only the preview is in memory must never replace the
    // complete saved history with that bounded preview tail.
    root.persistForTesting();
    assert(parseJSON(readText(chatPath))["messages"].array.length == 270,
        "persistState overwrote the complete giant thread with its preview");
    root.persistAsyncForTesting();
    const snapshotDeadline = MonoTime.currTime + 10.seconds;
    while (root.snapshotCopyPendingForTesting() && MonoTime.currTime < snapshotDeadline) pump();
    root.flushRepositoryForTesting();
    pump();
    assert(parseJSON(readText(chatPath))["messages"].array.length == 270,
        "async snapshot overwrote the complete giant thread with its preview");

    // Scrolling to the top pulls the older pages from disk and reveals the
    // first prompt without any loader button.
    root.scrollToForTesting(int.max);
    pump();
    assert(root.scrollYForTesting() > 0, "giant preview should be scrollable");
    root.scrollToForTesting(0);
    pump();
    const loadDeadline = MonoTime.currTime + 20.seconds;
    while (root.hiddenHistoryCountForTesting() > 0 && MonoTime.currTime < loadDeadline)
    {
        if (root.sessionMessageCountForTesting(0) == 120 || root.hiddenHistoryCountForTesting() > 0)
            root.loadOlderHistoryForTesting();
        pump();
    }
    assert(root.sessionMessageCountForTesting(0) == 270,
        "scrolling to the top of the giant preview did not load older messages");
    assert(root.hiddenHistoryCountForTesting() == 0,
        "older messages remained hidden after loading the older pages");
    assert(root.messageColumnVisualCountForTesting() >= 180,
        "the loaded giant history did not render every visible message");
    root.scrollToForTesting(0);
    pump();
    assert(root.bubbleVisibleForTesting(0) && root.bubbleHeightForTesting(0) > 0,
        "the first message of the giant history is not visible at the top");
    assert(root.materializedTranscriptRowsForTesting() < 100,
        "the giant history materialized every row");

    void waitForRead()
    {
        const until = MonoTime.currTime + 10.seconds;
        while (root.historyPendingForTesting() && MonoTime.currTime < until) pump();
        assert(!root.historyPendingForTesting());
    }
    root.selectSessionForTesting(2);
    waitForRead();
    assert(root.messageContentForTesting(0) == "message e30");
    root.editAndResendForTesting(0);
    waitForRead();
    assert(root.pendingEditIndexForTesting() == 30 && root.inputTextForTesting() == "message e30",
        "the preview index edited a different prompt after loading older messages");
    root.cancelPendingEditForTesting();
    root.selectSessionForTesting(3);
    waitForRead();
    assert(root.totalMessageCountForTesting() == 120);
    root.setInputForTesting("Append after loading");
    root.sendForTesting();
    assert(root.historyPendingForTesting() && root.totalMessageCountForTesting() == 120 &&
        root.inputTextForTesting() == "Append after loading",
        "Send mutated a preview that was about to be replaced");
    waitForRead();
    assert(root.messageContentForTesting(0) == "message s0" &&
        root.messageContentForTesting(150) == "Append after loading" &&
        root.inputTextForTesting() == "", "the submitted prompt did not survive the full history read");
    root.stopActiveTurnForTesting();

    // Closing the app while another giant chat holds only its preview must not
    // overwrite that chat's complete file either.
    root.selectSessionForTesting(1);
    const closePreviewDeadline = MonoTime.currTime + 15.seconds;
    while (root.sessionMessageCountForTesting(1) == 0 && MonoTime.currTime < closePreviewDeadline) pump();
    assert(root.sessionMessageCountForTesting(1) == 120 && root.hiddenHistoryCountForTesting() > 0,
        "second giant chat did not open as a bounded preview");
    const beforeClose = readText(closePath);
    assert(parseJSON(beforeClose)["messages"].array.length == 273,
        "second giant chat's file changed before close");
    assert(root.beginExitCheckpointForTesting(), "could not begin the close checkpoint");
    const closeDeadline = MonoTime.currTime + 15.seconds;
    while (root.exitCheckpointPendingForTesting() && MonoTime.currTime < closeDeadline)
    {
        window.onNativeTick(0.01);
        Thread.sleep(2.msecs);
    }
    assert(!root.exitCheckpointPendingForTesting(), "close checkpoint did not finish");
    assert(root.exitCheckpointCommittedForTesting(), "close checkpoint did not commit");
    assert(readText(closePath) == beforeClose,
        "close checkpoint rewrote a chat loaded only as a preview");
    writeln("PASS giant previews never overwrite saved histories and scrolling reaches the first prompt");
    return 0;
}
