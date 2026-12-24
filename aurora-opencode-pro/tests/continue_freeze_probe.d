module continue_freeze_probe;

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core : opencodeTheme, setOpencodeStateDirectoryForTesting;
import core.atomic : atomicLoad, atomicStore;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.array : appender;
import std.conv : to;
import std.datetime : Clock;
import std.file : getSize, mkdirRecurse, write;
import std.path : buildPath;
import std.process : environment;
import std.string : startsWith;
import std.stdio : stdout, writeln;

private long micros(MonoTime began)
{
    return (MonoTime.currTime - began).total!"usecs";
}

private void say(string text)
{
    writeln(text);
    stdout.flush();
}

int main()
{
    const messageCount = environment.get("CONTINUE_MESSAGES", "20000").to!int;
    const state = buildPath(environment.get("TEMP", "."),
        "aurora-continue-probe-" ~ to!string(Clock.currTime.stdTime));
    mkdirRecurse(buildPath(state, "threads"));
    write(buildPath(state, "settings.json"),
        `{"baseUrl":"http://127.0.0.1:9/v1","apiKey":"fixture","model":"fixture",` ~
        `"toolsEnabled":false,"quickTitle":false,"emergencyReport":false,` ~
        `"composerSuggestion":false,"experimentalFollowUpSuggestions":false,` ~
        `"experimentalChatRedesign":false}`);
    const sessionId = "fixture-session";
    const now = Clock.currTime.toUnixTime();
    string filler;
    foreach (_; 0 .. 70) filler ~= "representative prose with details and outcomes ";
    auto thread = appender!string();
    thread.put("{\"id\":\"fixture-session\",\"title\":\"Continue freeze probe\"," ~
        "\"model\":\"fixture\",\"thinking\":false,\"updatedAt\":" ~
        to!string(now) ~ ",\"messages\":[");
    foreach (i; 0 .. messageCount)
    {
        if (i) thread.put(',');
        const role = i % 2 == 0 ? "user" : "assistant";
        thread.put("{\"id\":\"m");
        thread.put(to!string(i));
        thread.put("\"");
        if (i > 0)
        {
            thread.put(",\"parentId\":\"m");
            thread.put(to!string(i - 1));
            thread.put("\"");
        }
        thread.put(",\"role\":\"");
        thread.put(role);
        thread.put("\",\"content\":\"Probe turn ");
        thread.put(to!string(i));
        thread.put(": ");
        thread.put(filler);
        thread.put("\",\"createdAt\":");
        thread.put(to!string(now + i));
        thread.put("}");
    }
    thread.put("]}");
    const threadPath = buildPath(state, "threads", sessionId ~ ".json");
    write(threadPath, thread.data);
    const lastId = "m" ~ to!string(messageCount - 1);
    const metadata = "{\"id\":\"" ~ sessionId ~
        "\",\"title\":\"Continue freeze probe\",\"model\":\"fixture\"," ~
        "\"thinking\":false,\"turnStatus\":\"completed\"," ~
        "\"taskStatus\":\"active\",\"verificationStatus\":\"not_required\"," ~
        "\"activeLeaf\":\"" ~ lastId ~ "\",\"updatedAt\":" ~ to!string(now) ~ "}";
    write(buildPath(state, "threads.index.json"),
        "{\"current\":0,\"currentId\":\"" ~ sessionId ~
        "\",\"sessions\":[" ~ metadata ~ "]}");
    say("thread_file=" ~ threadPath ~ " size=" ~ to!string(getSize(threadPath)) ~
        " messages=" ~ to!string(messageCount));

    setOpencodeStateDirectoryForTesting(state);
    WindowOptions options;
    options.width = 1200;
    options.height = 800;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window);
    window.setRoot(root);
    scope (exit) { root.shutdownClient(); window.close(); }
    auto driver = new UiTestDriver(window);
    const startup = MonoTime.currTime + 20.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < startup)
    {
        root.tickTree(0.02);
        root.projectTranscriptForTesting();
        driver.paint();
        Thread.sleep(2.msecs);
    }
    if (root.startupPendingForTesting())
    {
        say("FAIL startup did not finish");
        return 1;
    }
    root.pauseToolContinuationForTesting();
    root.isolateClipboardForTesting(true);
    const current = root.currentSessionForTesting();
    const previewDeadline = MonoTime.currTime + 10.seconds;
    while (root.sessionMessageCountForTesting(current) == 0 &&
        MonoTime.currTime < previewDeadline)
    {
        root.tickTree(0.02);
        root.projectTranscriptForTesting();
        driver.paint();
        Thread.sleep(2.msecs);
    }
    root.tickTree(0.02);
    root.projectTranscriptForTesting();
    driver.paint();
    if (root.sendButtonTextForTesting() != "Continue")
    {
        root.setTaskStateForTesting("Large Continue freeze probe", "active",
            "not_required");
        root.setSessionTurnStatusForTesting(current, "completed");
        root.tickTree(0.02);
    }
    const previewCount = root.sessionMessageCountForTesting(current);
    say("before_click messages=" ~ to!string(previewCount) ~
        " send_button=" ~ root.sendButtonTextForTesting() ~
        " send_enabled=" ~ to!string(root.sendEnabledForTesting()));
    if (previewCount <= 0 || previewCount >= messageCount ||
        root.sendButtonTextForTesting() != "Continue")
    {
        say("FAIL expected lazy preview and Continue button");
        return 1;
    }

    shared long providerTick;
    atomicStore(providerTick, 0L);
    root.beforeProviderStartForTesting(delegate() {
        atomicStore(providerTick, MonoTime.currTime.ticks);
    });

    const clickStart = MonoTime.currTime;
    root.clickSendButtonForTesting();
    const deadline = clickStart + 15.seconds;
    long maxTickUs;
    int steps;
    while (MonoTime.currTime < deadline)
    {
        const tickStart = MonoTime.currTime;
        root.tickTree(0.02);
        const tickUs = micros(tickStart);
        if (tickUs > maxTickUs) maxTickUs = tickUs;
        root.projectTranscriptForTesting();
        driver.paint();
        ++steps;
        if (atomicLoad(providerTick) != 0) break;
        Thread.sleep(2.msecs);
    }
    const elapsedUs = micros(clickStart);
    const finalCount = root.sessionMessageCountForTesting(current);
    const lastRole = root.messageRoleForTesting(finalCount - 1);
    const lastContent = root.messageContentForTesting(finalCount - 1);
    say("after_continue steps=" ~ to!string(steps) ~
        " final_messages=" ~ to!string(finalCount) ~
        " max_tick_us=" ~ to!string(maxTickUs) ~
        " total_elapsed_us=" ~ to!string(elapsedUs) ~
        " provider_started=" ~
        (atomicLoad(providerTick) != 0 ? "true" : "false") ~
        " last_role=" ~ lastRole ~
        " last_content_prefix=" ~
        to!string(lastContent.length > 24 ? lastContent[0 .. 24] : lastContent));
    if (atomicLoad(providerTick) == 0)
    {
        say("FAIL provider request never started after Continue");
        return 1;
    }
    if (finalCount != messageCount + 1)
    {
        say("FAIL full history or continuation missing: expected " ~
            to!string(messageCount + 1) ~ " messages, got " ~ to!string(finalCount));
        return 1;
    }
    if (lastRole != "user" || !lastContent.startsWith("Continuation request:"))
    {
        say("FAIL continuation control message was not appended after full history load");
        return 1;
    }
    if (maxTickUs > 3_000_000 || elapsedUs > 10_000_000)
    {
        say("FAIL Continue stalled: max_tick_us=" ~ to!string(maxTickUs) ~
            " total_elapsed_us=" ~ to!string(elapsedUs));
        return 1;
    }
    say("PASS continue_freeze_probe");
    return 0;
}
