module startup_responsiveness_contracts;

import aurora;
import auroraopencode.appui : OpenCodeRoot, startStartupRestorePreload;
import auroraopencode.core : opencodeTheme, setOpencodeStateDirectoryForTesting;
import auroraopencode.emergency : startEmergencyWatchdog, stopEmergencyWatchdog;
import core.sync.semaphore : Semaphore;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.file : mkdirRecurse, write;
import std.path : absolutePath, buildPath;
import std.stdio : writeln;

private void closeWindow(GuiWindow window, OpenCodeRoot root)
{
    // Keep servicing the asynchronous close just as run() does. Closing
    // repositories first would race the final checkpoint.
    assert(root.beginExitCheckpointForTesting(), "Startup test could not begin closing");
    const deadline = MonoTime.currTime + 15.seconds;
    while (root.exitCheckpointPendingForTesting() && MonoTime.currTime < deadline)
    { window.onNativeTick(0.01); Thread.sleep(2.msecs); }
    assert(root.exitCheckpointCommittedForTesting(), "Startup test failed to close cleanly");
    window.onNativeShutdown();
    root.shutdownClient();
    // Each root starts the process watchdog. Repeated start/stop calls must
    // be safe, with no one-second polling delay on either window's exit.
    startEmergencyWatchdog();
    Thread.sleep(10.msecs);
    const stopStart = MonoTime.currTime;
    stopEmergencyWatchdog();
    stopEmergencyWatchdog();
    assert(MonoTime.currTime - stopStart < 500.msecs, "Watchdog blocked window exit");
}

int main()
{
    {
        const preloadState = absolutePath("startup-preload-state");
        mkdirRecurse(buildPath(preloadState, "threads"));
        write(buildPath(preloadState, "settings.json"),
            `{"baseUrl":"http://127.0.0.1:9","apiKey":"fixture","model":"fixture","toolsEnabled":false}`);
        write(buildPath(preloadState, "threads.index.json"),
            `{"version":2,"current":0,"currentId":"preload-chat","sessions":[{"id":"preload-chat","title":"Preload chat","activeLeafId":"m1"}]}`);
        write(buildPath(preloadState, "threads", "preload-chat.json"),
            `{"messages":[{"id":"m1","role":"assistant","content":"Preloaded answer"}]}`);
        setOpencodeStateDirectoryForTesting(preloadState);
        auto preload = startStartupRestorePreload();
        WindowOptions options; options.width = 900; options.height = 600;
        options.renderer = RendererPreference.automatic;
        options.startNoActivate = true;
        options.parallelRendererStartup = true;
        const windowStart = MonoTime.currTime;
        auto window = new GuiWindow(options, opencodeTheme());
        const windowMs = (MonoTime.currTime - windowStart).total!"msecs";
        const deferred = window.rendererPending();
        int readyCount;
        window.onRendererReady = { ++readyCount; };
        if (deferred) assert(!window.hardwareAccelerated());
        auto root = new OpenCodeRoot(window, preload);
        window.setRoot(root);
        auto driver = new UiTestDriver(window);
        const started = MonoTime.currTime;
        const ready = started + 5.seconds;
        while (root.startupPendingForTesting() && MonoTime.currTime < ready)
        { window.onNativeTick(0.01); Thread.sleep(2.msecs); }
        const elapsed = (MonoTime.currTime - started).total!"msecs";
        assert(!root.startupPendingForTesting(), "Prestarted restore never completed");
        assert(elapsed < 1000, "Prestarted restore stalled the startup path");
        assert(root.lastAssistantContentForTesting() == "Preloaded answer");
        assert(driver.paint());
        writeln("startup renderer=", window.rendererName(), " window_ms=", windowMs,
            " through_paint_ms=", (MonoTime.currTime - windowStart).total!"msecs");
        if (deferred)
        {
            const until = MonoTime.currTime + 10.seconds;
            while (window.rendererPending() && MonoTime.currTime < until)
            { window.onNativeTick(0.01); Thread.sleep(2.msecs); }
            assert(!window.rendererPending() && readyCount == 1);
            assert(window.hardwareAccelerated() || window.rendererFallbackReason().length);
            assert(driver.paint() && root.lastAssistantContentForTesting() == "Preloaded answer");
            writeln("startup settled renderer=", window.rendererName(),
                " after_ms=", (MonoTime.currTime - windowStart).total!"msecs");
        }
        writeln("PASS prestarted restore adopted saved history in ", elapsed, " ms");
        closeWindow(window, root);
        if (deferred)
        {
            auto early = new GuiWindow(options, opencodeTheme());
            early.close();
            early.onNativeShutdown();
            assert(!early.rendererPending(), "early exit left a driver worker behind");
        }
    }
    const state = absolutePath("startup-responsive-state");
    mkdirRecurse(state);
    write(buildPath(state, "settings.json"),
        `{"baseUrl":"http://127.0.0.1:9","apiKey":"fixture","model":"fixture","toolsEnabled":false}`);
    setOpencodeStateDirectoryForTesting(state);
    WindowOptions options; options.width = 900; options.height = 600;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window); window.setRoot(root);
    auto driver = new UiTestDriver(window);
    const ready = MonoTime.currTime + 5.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < ready)
    { window.onNativeTick(0.01); Thread.sleep(2.msecs); }
    assert(!root.startupPendingForTesting());
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"], ["Preserve this", "Accepted answer"]);
    root.persistForTesting();
    auto entered = new Semaphore(), release = new Semaphore();
    assert(root.queueRepositoryWorkForTesting({ entered.notify(); release.wait(); }));
    entered.wait();
    auto rescue = new Thread({ Thread.sleep(2000.msecs); release.notify(); });
    rescue.start();
    scope(exit) rescue.join();
    const started = MonoTime.currTime;
    root.reloadStartupAsyncForTesting();
    foreach (i; 0 .. 650)
    {
        root.tickTree(0.001);
        if (i % 100 == 0) assert(driver.paint());
    }
    const elapsed = (MonoTime.currTime - started).total!"msecs";
    assert(elapsed < 1000, "Startup timeout fell back to blocking journal I/O");
    assert(root.startupPendingForTesting() && !root.sendEnabledForTesting(),
        "Pending recovery allowed a request with incomplete history");
    release.notify();
    const restored = MonoTime.currTime + 5.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < restored)
    { window.onNativeTick(0.01); Thread.sleep(2.msecs); }
    assert(!root.startupPendingForTesting());
    assert(root.lastAssistantContentForTesting() == "Accepted answer");
    assert(driver.paint());
    writeln("PASS 650 recovery ticks remain responsive behind stalled storage; elapsed_ms=", elapsed,
        "; accepted history restored before Send");
    closeWindow(window, root);
    return 0;
}
