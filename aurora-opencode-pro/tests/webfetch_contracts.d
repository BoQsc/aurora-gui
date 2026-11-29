module webfetch_contracts;

import aurora;
import auroraopencode.core;
import auroraopencode.tools : executeTool, ToolExecution, ToolCancellation;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.webfetchsummary : webFetchOutcomeLabel;
import auroraopencode.logging : setLogDirectory, flushLogs;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.array : replicate;
import std.conv : to;
import std.exception : collectException;
import std.file : getcwd, mkdirRecurse;
import std.json : JSONValue;
import std.path : buildPath;
import std.socket : AddressFamily, InternetAddress, TcpSocket;
import std.stdio : writeln;
import std.string : indexOf;

// A real curl request against a private HTTP fixture, including redirect and
// partial-transfer cases. No provider or public website is contacted.
ToolExecution fetch(string body, string contentType = "text/html", int status = 200,
    bool raw = false, bool partial = false, bool redirect = false)
{
    auto listener = new TcpSocket(AddressFamily.INET);
    listener.bind(new InternetAddress("127.0.0.1", 0));
    listener.listen(2);
    const port = (cast(InternetAddress) listener.localAddress).port;
    const url = "http://127.0.0.1:" ~ to!string(port) ~ "/original?sort=updated";
    string serverError;
    auto server = new Thread({
        try
        {
            foreach (request; 0 .. (redirect ? 2 : 1))
            {
                auto client = listener.accept();
                scope (exit) collectException(client.close());
                auto requestBytes = new ubyte[8192];
                client.receive(requestBytes);
                const firstRedirect = redirect && request == 0;
                const payload = firstRedirect ? "" : body;
                auto response = "HTTP/1.1 " ~ to!string(firstRedirect ? 302 : status) ~ " Fixture\r\n" ~
                    "Content-Type: " ~ contentType ~ "\r\nContent-Length: " ~
                    to!string(payload.length + (partial ? 25 : 0)) ~ "\r\nConnection: close\r\n";
                if (firstRedirect) response ~= "Location: /final\r\n";
                response ~= "\r\n" ~ payload;
                size_t sent;
                while (sent < response.length)
                {
                    const count = client.send(response[sent .. $]);
                    if (count <= 0) throw new Exception("Fixture socket closed early");
                    sent += count;
                }
            }
        }
        catch (Throwable error) serverError = error.msg;
    });
    server.isDaemon = true;
    server.start();
    JSONValue args;
    args["url"] = url; args["raw"] = raw; args["timeout"] = 4000;
    OpenCodeToolCall call; call.id = "fetch-fixture"; call.name = "webfetch"; call.arguments = args.toString();
    auto result = executeTool(call, getcwd());
    collectException(listener.close());
    server.join();
    assert(!serverError.length, serverError);
    assert(result.output.indexOf("URL: " ~ url) >= 0, "The result lost the requested resource");
    assert(result.output.indexOf("HTTP: " ~ to!string(status)) >= 0, result.output);
    assert(result.output.indexOf("Body: " ~ to!string(body.length) ~ " bytes") >= 0, result.output);
    if (redirect) assert(result.output.indexOf("Final URL: http://127.0.0.1:" ~
        to!string(port) ~ "/final") >= 0, "Redirect destination was not reported");
    return result;
}

int main()
{
    const state = buildPath(getcwd(), "webfetch-state");
    mkdirRecurse(state);
    setOpencodeStateDirectoryForTesting(state);
    setLogDirectory(buildPath(state, "logs"));
    scope (exit) flushLogs();

    // Both the head and tail of this page contain large non-content blocks.
    // Reducing a process preview instead of the full body loses the real text.
    const html = "<!doctype html><html><head><script>" ~ "var padding = 1;\n".replicate(8000) ~
        "</script></head><body><p>VISIBLE_MIDDLE_SOURCE</p><style>" ~
        ".padding{color:red}\n".replicate(8000) ~ "</style></body></html>";
    auto page = fetch(html);
    assert(!page.failed && page.output.indexOf("VISIBLE_MIDDLE_SOURCE") >= 0, page.output);
    assert(page.output.indexOf("var padding") < 0 && page.output.indexOf(".padding{") < 0);
    assert(webFetchOutcomeLabel(page.output, page.failed) == "Text retrieved");
    writeln("PASS full-body HTML extraction retains content between large script/style blocks");

    auto unreadable = fetch("<html><script>onlyJavascript()</script></html>");
    assert(unreadable.failed && webFetchOutcomeLabel(unreadable.output, true) == "No readable text");
    assert(unreadable.output.indexOf("Readable text: 0 bytes") >= 0);
    auto empty = fetch("", "text/plain", 204);
    assert(empty.failed && webFetchOutcomeLabel(empty.output, true) == "Empty response");
    auto missing = fetch("Missing resource", "text/plain", 404);
    assert(missing.failed && webFetchOutcomeLabel(missing.output, true) == "HTTP 404");
    auto partial = fetch("incomplete body", "text/plain", 200, false, true);
    assert(partial.failed && webFetchOutcomeLabel(partial.output, true) == "Request failed",
        "A partial transfer became successful source evidence");
    auto redirected = fetch(`{"source":"observed"}`, "application/json", 200, false, false, true);
    assert(!redirected.failed && redirected.output.indexOf(`{"source":"observed"}`) >= 0);
    auto raw = fetch("<html><p>RAW_SOURCE</p></html>", "text/html", 200, true);
    assert(!raw.failed && raw.output.indexOf("<html><p>RAW_SOURCE</p></html>") >= 0);
    assert(webFetchOutcomeLabel(raw.output, false) == "Response received");
    OpenCodeToolCall stopped; stopped.name = "webfetch"; stopped.arguments = `{"url":"http://127.0.0.1:9"}`;
    auto cancellation = new ToolCancellation(); cancellation.cancel();
    auto cancelled = executeTool(stopped, getcwd(), cancellation);
    assert(cancelled.failed, "Cancellation was promoted to a successful response");
    writeln("PASS HTTP status, actual body size, redirects, raw content, empty/extraction failures, partial transfers and cancellation");

    Settings settings; settings.baseUrl = "http://127.0.0.1:9"; settings.quickTitle = false;
    saveSettings(settings);
    WindowOptions options; options.width = 1200; options.height = 800;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window); window.setRoot(root);
    scope (exit) root.shutdownClient();
    auto driver = new UiTestDriver(window);
    void pump() { window.onNativeTick(0.02); root.projectTranscriptForTesting(); assert(driver.paint()); }
    const ready = MonoTime.currTime + 5.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < ready) { pump(); Thread.sleep(5.msecs); }
    assert(!root.startupPendingForTesting()); root.pauseToolContinuationForTesting();
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"], ["Look up the public sources", ""]);
    // Replay the historical records as saved, without changing their status.
    root.injectToolResultForTesting("webfetch", "(empty response body)", false,
        `{"url":"https://github.com/BoQsc?tab=repositories&sort=updated"}`);
    root.injectToolResultForTesting("webfetch", "(empty response body)", false,
        `{"url":"https://boqsc.eu/"}`);
    root.injectToolResultForTesting("webfetch", missing.output, missing.failed,
        `{"url":"https://example.test/missing"}`);
    root.expandToolGroupsForTesting(); pump();
    auto headers = root.toolResultHeaderTextsForTesting();
    assert(headers.length == 3, to!string(headers));
    assert(headers[0] == "Web fetch · No readable text  github.com/BoQsc?tab=repositories&sort=updated", headers[0]);
    assert(headers[1] == "Web fetch · No readable text  boqsc.eu/", headers[1]);
    assert(headers[2] == "Web fetch · HTTP 404  example.test/missing", headers[2]);
    root.persistForTesting(); root.reloadSessionsForTesting(); pump();
    assert(root.toolResultHeaderTextsForTesting() == headers, "Reload lost fetch targets or outcomes");
    root.newChatForTesting(); root.addConversationForTesting(["user", "assistant"], ["Fetch source", ""]);
    OpenCodeToolCall live; live.id = "live-fetch"; live.name = "webfetch";
    live.arguments = `{"url":"https://github.com/BoQsc?tab=repositories&sort=updated"}`;
    root.injectToolProgressForTesting([live]); pump();
    const rows = root.liveToolRowTextsForTesting();
    assert(rows.length == 1 && rows[0].indexOf("github.com/BoQsc?tab=repositories&sort=updated") >= 0,
        "The live fetch hid its target: " ~ to!string(rows));
    writeln("PASS compact live and restored fetch rows show their exact target and truthful outcome; historical records preserved");
    return 0;
}
