module compact_contracts;

import opencodelite.agenttools : executeTool, toolDefinitions;
import opencodelite.attachments : attachFile, attachedContent, attachScreenshot, saveScreenshot;
import opencodelite.clipboardimage : pngFromDib;
import aurora.image : decodePngImage;
import opencodelite.changes : editChange, patchChange, writeChange;
import opencodelite.checkpoints : Checkpoints;
import opencodelite.command : runWorkspaceCommand;
import opencodelite.context;
import opencodelite.http : Cancellation;
import opencodelite.settings;
import opencodelite.store;
import opencodelite.transfer : exportConversation, importConversation;
import opencodelite.usage : flashSchedule, grouped, usageReport;
import opencodelite.passage : displayedText, findPassages;
import opencodelite.selection : selectAllKey, copyKey;
import opencodelite.snapshot : activeRows, snapshotRows, textField;
import aurora.event : Key;
import opencodelite.rowmenu : deleteKey, renameKey;
static assert(cast(int) Key.deleteKey == deleteKey && cast(int) Key.f2 == renameKey);
static assert(cast(int) Key.a == selectAllKey && cast(int) Key.c == copyKey);
import opencodelite.workspace;
import opencodelite.web : webRequest, webResult;
import std.array : replicate;
import std.exception : assertThrown;
import std.file : exists, mkdirRecurse, readText, write;
import std.json : JSONType, parseJSON;
import std.path : buildPath;
import std.process : environment;
import std.stdio : writeln;
import std.string : indexOf;

private void checkEmbeddedEditors()
{
    import aurora;
    import aurorahost.host_editor : HostTextEditor;
    WindowOptions options;
    options.width = 300;
    options.height = 140;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options);
    auto editor = new HostTextEditor("pending draft");
    window.setRoot(editor);
    auto driver = new UiTestDriver(window);
    driver.resize(Size(300, 140));
    const here = Point(24, 24);
    string[] dropped;
    editor.onPathsDropped = (string[] files) { dropped ~= files; };
    DragPayload payload;
    payload.paths = [r"C:\Test\résumé.md", r"C:\Test\表.png"];
    const allowed = dragActions(DragAction.copy, DragAction.move);
    assert(driver.dragEnter(here, payload, allowed) == DragAction.copy);
    assert(driver.dragMove(here, payload, allowed) == DragAction.copy);
    assert(dropped.length == 0);
    assert(driver.drop(here, payload, allowed) == DragAction.copy);
    assert(dropped == payload.paths && editor.textUtf8 == "pending draft");
    assert(driver.drop(here, payload, dragActions(DragAction.move)) == DragAction.none);
    editor.setReadOnly(true);
    editor.startAtTop = true;
    editor.setText("Review the patch\n" ~ "context\n".replicate(30));
    assert(editor.cursorIndex == 0);
    assert(driver.drop(here, payload, allowed) == DragAction.none);
    assert(dropped == payload.paths);
}

private void checkFileCheckpoints(string root)
{
    const target = buildPath(root, "checkpoint.txt");
    const added = buildPath(root, "second.txt");
    write(target, "before\r\n");
    auto book = Checkpoints.open(root);
    assert(!book.marks.length);
    book.mark("First");
    auto edit = writeChange(root, "checkpoint.txt", "a\n");
    edit.commit();
    book.record(edit);
    book.mark("Second");
    edit = writeChange(root, "checkpoint.txt", "b\n");
    edit.commit();
    book.record(edit);
    auto create = writeChange(root, "second.txt", "test\n");
    create.commit();
    book.record(create);
    book = Checkpoints.open(root);
    assert(book.marks.length == 2 && book.review(1).files.length == 2);
    auto review = book.review(0);
    assert(review.preview.indexOf("Remove new file second.txt") >= 0);
    // A late conflict prevents every write, including the first file.
    write(added, "other program");
    assertThrown(book.restore(0, review));
    assert(readText(target) == "b\n" && readText(added) == "other program");
    write(added, "test\n");
    create.commit(true);
    book.record(create, true);
    assertThrown(book.restore(0, review)); // stale preview
    assert(book.review(1).files.length == 1);
    book.restore(1, book.review(1));
    assert(readText(target) == "a\n" && !exists(added));
    book.restore(0, book.review(0));
    assert(readText(target) == "before\r\n" && !exists(added));
    assertThrown(book.review(0));
    foreach (i; 0 .. 7)
    {
        import std.conv : to;
        book.mark("Test " ~ to!string(i));
        edit = writeChange(root, "checkpoint.txt", to!string(i));
        edit.commit();
        book.record(edit);
    }
    book = Checkpoints.open(root);
    assert(book.marks.length == 5 && book.review(0).files[0].before == "1");
    book.clear();
    assert(!Checkpoints.open(root).marks.length && readText(target) == "6");
}

int main(string[] args)
{
    checkEmbeddedEditors();
    assert(args.length == 2);
    const dir = args[1];
    const root = buildPath(dir, "project");
    environment["AURORA_LITE_STATE_DIR"] = dir;
    mkdirRecurse(buildPath(root, "docs"));
    checkFileCheckpoints(root);
    const target = buildPath(root, "example.txt");
    write(target, "one\r\ntwo\r\nthree\r\n");
    write(buildPath(root, "docs", "one.txt"), "one\n");
    foreach (path; ["../outside", "..\\outside", "A:drive", "\\root", "file:stream",
        "folder/../abc", "C:\\system", ".. /secret", "nul.txt", "aux", "com1", "x."])
        assertThrown(workspacePath(root, path), path);
    if (exists(buildPath(root, "junction")))
        assertThrown(workspacePath(root, "junction/file.txt"));
    assertThrown(workspacePath("", "file.txt"));
    assert(readWorkspaceFile(target, 2, 1) == "two\n[more from line 3]");
    auto hits = scanWorkspace(root, buildPath(root, "docs"), "one", true, () => false);
    assert(hits.indexOf("one.txt") >= 0 && hits.indexOf("example.txt") < 0);
    auto wide = buildPath(root, "docs", "visible.D");
    write(wide, replicate("Long line ⚙", 80_000) ~ " MATCH AT END");
    auto specific = scanWorkspace(root, root, "match at end", true, () => false, "*.d");
    assert(specific.indexOf("visible.D:1:") >= 0 && specific.indexOf("MATCH AT END") >= 0);
    assert(scanWorkspace(root, root, "match at end", true, () => false, "*.txt") == "No matches.");
    assert(scanWorkspace(root, root, "", false, () => false, "vis*.d") == "docs\\visible.D");
    assertThrown(scanWorkspace(root, root, "", false, () => false, "../*"));
    auto change = patchChange(root, "*** Begin Patch\n*** Update File: example.txt\n@@\n one\n-two\n+second\n" ~
        "@@\n-three\n+third\n*** Add File: folder/note.txt\n+added\n*** End Patch");
    assert(change.files.length == 2);
    change.commit();
    assert(readText(target) == "one\r\nsecond\r\nthird\r\n");
    assert(readText(buildPath(root, "folder", "note.txt")) == "added\n");
    change.commit(true);
    assert(!exists(buildPath(root, "folder", "note.txt")));
    assert(readText(target) == "one\r\ntwo\r\nthree\r\n");
    auto edit = editChange(root, "example.txt", "two\nthree", "new", false);
    write(target, "outside change");
    assertThrown(edit.commit());
    assert(readText(target) == "outside change");
    write(target, "dup\ndup\n");
    assertThrown(patchChange(root, "*** Begin Patch\n*** Update File: example.txt\n@@\n-dup\n+y\n*** End Patch"));
    assertThrown(patchChange(root, "*** Begin Patch\n*** Delete File: example.txt\n*** End Patch"));
    auto overwrite = writeChange(root, "example.txt", "replacement");
    overwrite.commit();
    write(target, "edited elsewhere");
    assertThrown(overwrite.commit(true));
    assert(readText(target) == "edited elsewhere");

    LiteSettings settings;
    ProviderUrl endpoint;
    foreach (base; ["http://localhost:0", "http://localhost:server", "http://:4900",
        "http://localhost:88@outside.test/v1", "localhost/v1", "https://127.0.0.1:65536/v1",
        "http://localhost/v1?key=value", "http://localhost/v1#other"])
        assert(!isLoopback(base) && !parseProviderUrl(base, endpoint), base);
    assert(isLoopback("HTTP://LOCALHOST:8080/v1"));
    assert(parseProviderUrl(localBaseUrl, endpoint) && endpoint.host == "127.0.0.1" &&
        endpoint.port == 8080 && endpoint.path == "/v1" && !endpoint.secure);
    assert(parseProviderUrl(commandCodeBaseUrl, endpoint) && endpoint.port == 443 && endpoint.secure);
    assert(!isLoopback("https://localhost.example.com/v1"));
    assert(!validApiKey("a b") && !validApiKey("a\rb") && validApiKey("abc"));
    settings.apiKey = "only-opencode";
    rememberProvider(settings);
    assert(providerKey(settings, commandCodeBaseUrl) == "");
    assert(providerKey(settings, openCodeBaseUrl ~ "/") == "only-opencode");
    assert(providerKey(settings, openCodeBaseUrl ~ ".other") == "");
    settings.baseUrl = commandCodeBaseUrl;
    settings.model = commandCodeModel;
    settings.apiKey = "only-command";
    rememberProvider(settings);
    saveSettings(settings);
    assert(loadSettings().commandCodeKey == "only-command");
    assert(legacyProviderKey(commandCodeBaseUrl) == "");
    {
        // Even when Pro has a different provider active, key import must
        // only use the selected endpoint's saved credential.
        environment["APPDATA"] = buildPath(dir, "mock-roaming");
        auto pro = buildPath(environment["APPDATA"], "Aurora OpenCode");
        mkdirRecurse(pro);
        write(buildPath(pro, "settings.json"), `{"baseUrl":"https://unrelated.test/v1",
            "apiKey":"unrelated","providerKeys":[
            {"providerId":"commandcode","baseUrl":"https://other.example.com","apiKey":"other"},
            {"providerId":"opencode","apiKey":"first","additionalApiKey":"second","activeKeyIndex":1},
            {"baseUrl":"https://api.commandcode.ai/provider/v1/","apiKey":"matching"}]}`);
        assert(!legacyProviderKey(openCodeBaseUrl).length);
        environment.remove("AURORA_LITE_STATE_DIR");
        scope (exit) environment["AURORA_LITE_STATE_DIR"] = dir;
        assert(legacyProviderKey(openCodeBaseUrl) == "second");
        assert(legacyProviderKey(commandCodeBaseUrl) == "matching");
        assert(!legacyProviderKey(openAiBaseUrl).length);
    }
    assert(sessionHeader(commandCodeBaseUrl ~ "/", "a") == "CommandCode-Session-Id: a\r\n");
    assert(sessionHeader(openCodeBaseUrl, "b") == "x-opencode-session: b\r\n");
    assert(!sessionHeader("https://example.com/opencode.ai", "a").length);
    assert(!sessionHeader(commandCodeBaseUrl, "x\nbad").length);
    assert(effectiveEffort(settings) == "high");
    settings.model = commandCodeModel ~ "-fast";
    assert(effectiveEffort(settings) == "low");
    settings.model = commandCodeModel;
    settings.thinkingOn = false;
    assert(effectiveEffort(settings) == "off");
    settings.baseUrl = openCodeBaseUrl;
    assert(effectiveEffort(settings) == "none");

    settings.workspace = root;
    TurnContext context;
    auto noProgress = delegate void(string _) {};
    auto reject = delegate bool(string _) { assert(false, "Unexpected approval"); };
    auto cancel = new Cancellation();
    string[] output;
    const large = runWorkspaceCommand(root,
        "echo first-output\r\nfor /L %%n in (1,1,8000) do @echo row %%n\r\necho last-output",
        10, cancel, (line) { output ~= line; });
    assert(large.indexOf("Exit code: 0") == 0 && large.indexOf("first-output") >= 0);
    assert(large.indexOf("last-output") >= 0 && large.indexOf("[middle truncated]") >= 0);
    assert(large.length < 8200 && output.length);
    auto blocked = executeTool("read_file", "{\"path\":\"example.txt\"}", settings,
        context, null, cancel, noProgress, reject);
    assert(blocked.activity.failed && blocked.output.indexOf("disabled") >= 0);
    assert(!toolDefinitions(settings).length);
    environment["AURORA_WEBSEARCH"] = "off";
    settings.toolsOn = true;
    auto notes = [ChatMessage("system", "not in search"), ChatMessage("user", "An earlier match"),
        ChatMessage("user", replicate("京都 ", 450) ~ "Latest match"), ChatMessage("assistant", "Other match"),
        ChatMessage("tool", "private match"), ChatMessage("user", "Now")];
    auto hit = recall(notes, "Match", "user", 1);
    assert(hit.indexOf("Latest match") >= 0 && hit.indexOf("earlier") < 0 && hit.indexOf("Other") < 0);
    assert(recall(notes, "match", "assistant") == "assistant · Other match");
    assert(recall(notes, "match").indexOf("private") < 0);
    assertThrown(recall(notes, "", "system"));
    settings.commandsOn = true;
    settings.planOn = false;
    bool reviewed;
    auto nested = executeTool("verify", "{\"command\":\"type one.txt\",\"workdir\":\"docs\"}",
        settings, context, null, cancel, noProgress, (preview)
        {
            reviewed = preview.indexOf("Verify in " ~ buildPath(root, "docs") ~ "\n") == 0;
            return reviewed;
        });
    assert(reviewed && !nested.activity.failed && nested.output.indexOf("one") >= 0, nested.output);
    foreach (where; ["..", "junction", "example.txt"])
    {
        auto bad = executeTool("run_command", "{\"command\":\"echo denied\",\"workdir\":\"" ~ where ~ "\"}",
            settings, context, null, cancel, noProgress, reject);
        assert(bad.activity.failed);
    }
    assert(executeTool("websearch", "{}", settings, context, null, cancel, noProgress,
        reject).output.indexOf("disabled") >= 0);
    environment["AURORA_WEBSEARCH"] = "on";
    const lookup = webRequest(false, "Public \"reference\"");
    const params = parseJSON(lookup.body)["params"];
    assert(params["name"].str == "web_search_exa");
    assert(params["arguments"]["query"].str == "Public \"reference\"");
    assert(params["arguments"]["objective"].str.length && params["arguments"].object.length == 3);
    assert(lookup.preview.indexOf("mcp.exa.ai") >= 0 && lookup.body.indexOf(settings.apiKey) < 0);
    const fetch = webRequest(true, "https://example.com/doc");
    assert(parseJSON(fetch.body)["params"]["arguments"]["urls"].array[0].str == "https://example.com/doc");
    foreach (url; ["", "https://", "https://localhost/", "https://user@example.com/",
        "https://127.0.0.1/", "file:///example", "https://example.org/\nmore"])
        assertThrown(webRequest(true, url));
    assertThrown(webRequest(false, "a\nb"));
    assert(webResult("{\"result\":{\"content\":[{\"text\":\"Found it\"}]}}").indexOf("Found it") >= 0);
    assertThrown(webResult("{\"result\":{\"isError\":true,\"content\":[{\"text\":\"Quota\"}]}}"));
    assertThrown(webResult("{\"error\":{\"message\":\"Unavailable\"}}"));
    settings.toolsOn = settings.commandsOn = settings.allowWrites = settings.planOn = true;
    foreach (tool; toolDefinitions(settings))
    {
        const name = tool["function"]["name"].str;
        assert(name != "run_command" && name != "verify" && name != "apply_patch" &&
            name != "write_file" && name != "edit_file");
        assert(tool["function"]["parameters"]["properties"].type == JSONType.object);
        assert(tool["function"]["parameters"]["required"].type == JSONType.array);
    }
    foreach (name; ["run_command", "verify", "write_file", "edit_file", "apply_patch"])
    {
        auto refused = executeTool(name, "{}", settings, context, null, cancel, noProgress, reject);
        assert(refused.output.indexOf("read-only") >= 0);
    }

    auto file = attachFile(target);
    write(target, "changed after attachment");
    assert(attachedContent("Review", [file], true).str.indexOf("edited elsewhere") >= 0);
    assertThrown(attachFile(target, null, true));
    auto png = buildPath(root, "sample.png");
    write(png, "\x89PNG\r\n\x1a\nbytes");
    auto image = attachFile(png);
    assert(attachedContent("Inspect", [image], true).array[1]["image_url"]["url"].str.indexOf("data:image/png;base64,") == 0);
    assert(attachedContent("Earlier", [image], false).str.indexOf("base64") < 0);
    assertThrown(attachFile(png, [image]));
    // Two padded BGR rows, bottom-up then top-down. No system clipboard I/O.
    ubyte[48] dib;
    dib[0] = 40;
    dib[4] = dib[12] = 1;
    dib[8] = 2;
    dib[14] = 24;
    dib[40] = dib[46] = 255;
    auto encoded = pngFromDib(dib);
    auto decoded = decodePngImage(encoded);
    assert(decoded.width == 1 && decoded.height == 2);
    assert(decoded.pixels == [255, 0, 0, 255, 0, 0, 255, 255]);
    auto shot = attachScreenshot(saveScreenshot(encoded), null);
    assert(shot.name == "Clipboard.png" && shot.mime == "image/png");
    assertThrown(attachScreenshot(shot.id, [shot]));
    assertThrown(attachScreenshot("../example", null));
    assertThrown(saveScreenshot(cast(ubyte[]) "text"));
    dib[14] = 32;
    dib[8 .. 12] = [254, 255, 255, 255];
    assert(decodePngImage(pngFromDib(dib)).pixels == [0, 0, 255, 255, 255, 0, 0, 255]);
    assertThrown(pngFromDib(dib[0 .. 44]));
    dib[7] = 64;
    assertThrown(pngFromDib(dib));
    auto session = makeSession();
    session.queue = [QueuedPrompt("q1", "Later", [file])];
    session.attachments = [image];
    session.plan = parsePlan(parseJSON("{\"plan\":[{\"step\":\"Test\",\"status\":\"in_progress\"}]}"));
    session.messages ~= makeMessage("assistant", "Checked");
    session.messages[0].activity = [ToolActivity("verify", "Run", "test", "ok", 19)];
    auto store = SessionStore(session.id, [session]);
    auto sample = makeMessage("assistant",
        "Check **this file** with `rg`.\n\n- 検索 Ω\n\n```d\nwrite(42);\n```");
    sample.reasoning = "hidden tokens";
    const body = displayedText(sample.content);
    assert(body == "Check this file with rg.\n検索 Ω\nwrite(42);", body);
    auto ranges = findPassages([sample], "FILE with");
    assert(ranges.length == 1 && body[ranges[0].start .. ranges[0].end] == "file with");
    assert(!findPassages([sample], "hidden").length);
    ranges = findPassages([sample], "検索 ω");
    assert(ranges.length == 1 && body[ranges[0].start .. ranges[0].end] == "検索 Ω");
    store.highlight = findPassages(session.messages, "check")[0];
    saveStore(store);
    assert(loadStore(true, StoreView.transcript).highlight == store.highlight);
    TranscriptCache view;
    auto snap = loadStore(true, StoreView.transcript).sessions[0];
    view.read(snap);
    auto unchanged = loadStore(true, StoreView.transcript).sessions[0];
    view.read(unchanged);
    assert(snap.messages is unchanged.messages && snap.messages == session.messages);
    auto restored = loadStore(true).sessions[0];
    assert(restored.queue == session.queue && restored.plan == session.plan);
    assert(restored.messages == session.messages && restored.attachments == session.attachments);
    assert(searchSnippet(restored, "EXAMPLE.txt").indexOf("example.txt") >= 0);
    assert(!searchSnippet(restored, "unrelated query").length);
    restored.messages[0].content = replicate("界", 90) ~ "Looking for İstanbul 🎯";
    assert(searchSnippet(restored, "looking").indexOf("Looking") >= 0);

    // Both indexed and fully decoded records must survive edits to another
    // chat. A cached reply must be invalidated by changes inside its arrays.
    auto other = makeSession();
    other.messages ~= makeMessage("user", "A second chat\n,\"messages\":[\"quoted\"]");
    other.messages[$ - 1].attachments = [Attachment("id", "東京 🧪.png", "image/png", 100)];
    other.messages[$ - 1].activity = [ToolActivity("do_not_match", "Inspect A\\B",
        "hidden detail", "not searchable {\"content\":\"hidden output\"}")];
    other.messages[$ - 1].reasoning = "hidden reasoning";
    other.messages ~= makeMessage("user", "Another quoted line ending in a slash: \\");
    other.messages ~= makeMessage("assistant", "Before\n,\"providerHistory\":\"data\"", "streaming");
    other.providerHistory = encodeHistory([ChatMessage("user", "Unopened 🌍")]);
    other.workspace = root;
    assert(!other.provider.length);
    store.sessions ~= other;
    store.sessions[0].messages[0].activity[0].result = "changed";
    store.sessions[0].messages[0].attachments = [image];
    store.sessions[0].providerHistory = "[{\"role\":\"user\",\"content\":\"first\"}]";
    saveStore(store);
    auto indexed = loadStore(true);
    auto changed = indexed.sessions[sessionIndex(indexed, session.id)];
    view.read(changed);
    assert(changed.messages[0].activity[0].result == "changed");
    assert(snap.messages[0].activity[0].result == "ok");
    auto escaped = indexed.sessions[sessionIndex(indexed, other.id)];
    view.read(escaped);
    assert(escaped.messages == other.messages);
    const second = sessionIndex(indexed, other.id);
    assert(indexed.sessions[second].workspace == root);
    assert(indexed.sessions[second].interrupted && indexed.sessions[second].hasMessages);
    assert(sessionTitle(indexed.sessions[second]) == "A second chat");
    assert(sessionPreview(indexed.sessions[second]).indexOf("Before") >= 0);
    assert(searchSnippet(indexed.sessions[second], "quoted").indexOf("quoted") >= 0);
    foreach (query; ["quoted", "東京", "🧪.png", "A\\B", "inspect", "providerhistory",
        "Before", "slash", "hidden detail", "hidden output", "hidden reasoning", "do_not_match"])
        assert(searchSnippet(indexed.sessions[second], query) == searchSnippet(other, query), query);
    assert(searchSnippet(indexed.sessions[second], "🧪.png") == "File · 東京 🧪.png");
    assert(searchSnippet(indexed.sessions[second], "inspect") == "Tool · Inspect A\\B");
    assert(!searchSnippet(indexed.sessions[second], "hidden output").length);
    auto firstChat = activeSession(indexed);
    assert(firstChat.messages[0].activity[0].result == "changed");
    assert(firstChat.providerHistory == store.sessions[0].providerHistory);
    firstChat.messages[0].attachments[0].name = "renamed.png";
    firstChat.providerHistory = null;
    saveStore(indexed);
    auto fresh = loadStore(true);
    assert(!activeSession(fresh).providerHistory.length);
    assert(activeSession(fresh).messages[0].attachments[0].name == "renamed.png");
    assert(fresh.sessions[second].messages == other.messages);
    assert(fresh.sessions[second].providerHistory == other.providerHistory);
    // Generic JSON tools are free to rewrite whitespace or key order.
    write(sessionsPath(), parseJSON(readText(sessionsPath())).toPrettyString());
    auto formatted = loadStore(true);
    assert(formatted.sessions[second].messages == other.messages);
    assert(formatted.sessions[second].providerHistory == other.providerHistory);
    auto project = makeSession();
    project.workspace = root;
    project.provider = openCodeBaseUrl;
    auto different = makeSession();
    different.workspace = dir;
    different.provider = commandCodeBaseUrl;
    auto scoped = SessionStore(project.id, [different, project], "", true);
    assert(sameWorkspace(root, root ~ "\\."));
    assert(includesChat(scoped, project) && !includesChat(scoped, different));
    saveStore(scoped);
    scoped = loadStore(true);
    assert(scoped.projectOnly);
    removeChat(scoped, sessionIndex(scoped, project.id));
    assert(activeSession(scoped).workspace == root && activeSession(scoped).id != project.id);
    assert(sessionIndex(scoped, different.id) >= 0 && !includesChat(scoped, different));
    scoped.projectOnly = false;
    assert(includesChat(scoped, different));
    auto turn = makeMessage("assistant", "Recorded");
    turn.timestamp = "2026-Dec-27 19:20:00";
    turn.totalTokens = 1455;
    turn.contextTokens = 1010;
    turn.usageProvider = "CommandCode";
    project.messages ~= turn;
    auto copied = duplicateChat(project);
    auto newReply = makeMessage("assistant", "From another month");
    newReply.timestamp = "2026-11-27 12:00:00";
    newReply.totalTokens = 340;
    newReply.usageProvider = "OpenCode";
    different.messages ~= newReply;
    auto forUsage = SessionStore(project.id, [project, copied, different], "", true);
    saveStore(forUsage);
    const report = usageReport(root, project.id, "2026-12");
    assert(grouped(1134567) == "1,134,567");
    assert(report.indexOf("This chat    1,455") >= 0);
    assert(report.indexOf("This project    1,455") >= 0);
    assert(report.indexOf("All chats    1,795") >= 0);
    assert(report.indexOf("CommandCode    1,455") >= 0 && report.indexOf("OpenCode") < 0);
    assert(loadStore(true).sessions[0].messages[0].contextTokens == 1010);
    auto transfer = buildPath(dir, "example.JSON");
    const records = q"JSON
{"extra":{"messages":[{"id":"other"}]},"messages":[
 {"nested":{"id":"a"},"id":"root","content":"quotes \" , } ] \u2603"},
 {"id":"unused","parentId":"root"},
 {"id":"end","parentId":"mid"},
 {"id":"mid","parentId":"root","content":"nested [] {} \\\\"}]}
JSON";
    auto rows = snapshotRows(records, "messages");
    const chain = activeRows(rows, "end");
    assert(rows.length == 4 && activeRows(rows, "").length == 4 && chain.length == 3);
    assert(textField(chain[1], "id") == "mid" && textField(chain[2], "id") == "end");
    assert(textField(chain[0], "content").indexOf("☃") >= 0);
    assertThrown(activeRows(rows, "missing"));
    assertThrown(activeRows(rows ~ rows[0], "end"));
    assertThrown(activeRows(["{\"id\":\"a\",\"parentId\":\"a\"}"], "a"));
    assertThrown(snapshotRows("{\"messages\":[{\"id\":\"truncated", "messages"));
    write(transfer, q"JSON
{"title":"Imported example","apiKey":"unused","workspace":"C:/ignored",
 "providerHistory":"ignored","toolsOn":true,"queue":[{"text":"do not dispatch"}],
 "messages":[{"role":"system","content":"discard"},
  {"role":"user","content":"Review changes"},
  {"role":"user","internal":true,"content":"discard"},
  {"role":"assistant","content":"","toolCalls":[{"name":"verify"}]},
  {"role":"tool","toolName":"verify","content":"local output","toolElapsedMs":420},
  {"role":"assistant","content":"Done","totalTokens":1234,"reasoning":"discard"}]}
JSON");
    auto imported = importConversation(transfer);
    assert(imported.name == "Imported example" && imported.messages.length == 2);
    assert(!imported.workspace.length && !imported.providerHistory.length && !imported.queue.length);
    assert(imported.messages[1].content == "Done" && !imported.messages[1].reasoning.length);
    assert(imported.messages[1].totalTokens == 1234);
    assert(imported.messages[1].activity[0].result == "local output");
    auto exported = exportConversation(imported);
    assert(readText(exported).indexOf("Review changes") >= 0);
    assert(readText(exported).indexOf("local output") < 0);
    assert(importConversation(exported).messages.length == 2);
    write(transfer, "{\"apiKey\":\"secret\"}");
    assert(!importConversation(transfer).messages.length);
    write(transfer, "{\"messages\":");
    assertThrown(importConversation(transfer));

    ChatMessage[] history = [
        ChatMessage("user", "Earlier request"),
        ChatMessage("assistant", replicate("x", 14000)),
        ChatMessage("user", "Current request", "", "", "", [image]),
        ChatMessage("assistant", "", "provider reasoning", "[{\"id\":\"call\"}]"),
        ChatMessage("tool", "result", "", "", "call")];
    const saved = encodeHistory(history);
    assert(decodeHistory(saved) == history);
    context.limit = 4096;
    auto result = projectHistory(history, settings, context, "Work");
    assert(result.compacted && result.first == 2 && result.messages[$ - 1]["tool_call_id"].str == "call");
    assert(result.messages[$ - 2]["reasoning_content"].str == "provider reasoning");
    assert(result.messages[$ - 3]["content"].array[0]["text"].str.indexOf("Current request") >= 0);
    assert(saved == encodeHistory(history));
    context.goal = replicate("z", 5000);
    assertThrown(projectHistory(history, settings, context, "Work"));
    context.goal = "";
    context.plan = session.plan;
    history[2].attachments = null;
    history[4].content = replicate("🎯", 8000);
    auto shortTool = projectHistory(history, settings, context, "Work");
    assert(shortTool.compacted && shortTool.messages[$ - 1]["tool_call_id"].str == "call");
    assert(shortTool.messages[$ - 1]["content"].str.length < 4096);
    assert(shortTool.messages[$ - 1]["content"].str.indexOf("[...]") >= 0);
    assert(shortTool.messages[$ - 2]["tool_calls"].array[0]["id"].str == "call");
    assert(shortTool.messages[0]["content"].str == "Work");
    history[4].content = "Image attached";
    history[4].attachments = [image];
    auto vision = projectHistory(history, settings, context, "Work");
    assert(vision.messages[$ - 1]["content"].type == JSONType.array);
    history ~= ChatMessage("assistant", "", "", "[{\"id\":\"next\"}]");
    history ~= ChatMessage("tool", "next result", "", "", "next");
    auto later = projectHistory(history, settings, context, "Work");
    assert(later.messages[$ - 1]["role"].str == "tool");
    foreach (m; later.messages) assert(m.toString().indexOf("base64") < 0);
    auto duplicate = executeTool("view_image", "{\"path\":\"sample.png\"}",
        settings, context, null, cancel, noProgress, reject, [image]);
    assert(duplicate.activity.failed && !duplicate.image.id.length);
    writeln("PASS paths, scope, patch/undo, stale review, providers, plan, attachment snapshots, context and store");
    return 0;
}
