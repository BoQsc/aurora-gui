module computeruse_input_test;

import auroraopencode.computeruse : ComputerUseContext,
    experimentalComputerUseExecute, installComputerUseContext,
    setComputerUseGhostMode, setComputerUseProvider, setComputerUseSetting,
    setComputerUseThinking, requestComputerUseAbort, clearComputerUseAbort;
import auroraopencode.desktopaccess : DesktopRoute;
import auroraopencode.sentenceloop : setSentenceLoopSetting;
import std.file : readText, write;
import std.base64 : Base64;
import std.path : buildPath;
import std.conv : to;
import std.json : parseJSON, JSONType, JSONValue;
import std.stdio : writeln;
import core.thread : Thread;
import core.time : msecs;
import core.sys.windows.windows : CreateWindowExW, DestroyWindow,
    GetForegroundWindow, WS_VISIBLE, WS_POPUP;

int main(string[] args)
{
    // This process represents Aurora: input into its own window must be refused.
    auto own = CreateWindowExW(0x08000000, "STATIC"w.ptr,
        "Aurora Input Driver Self"w.ptr, WS_VISIBLE | WS_POPUP,
        850, 200, 180, 100, null, null, null, null);
    assert(own !is null);
    scope (exit) DestroyWindow(own);
    // A test process enables the feature it drives instead of depending on the
    // developer's saved Settings.
    setComputerUseSetting(true);
    scope (exit) setComputerUseSetting(false);
    // Native is primary. A case that asks for virtual input turns ghost mode
    // on; a native case turns it back off, exactly as the Settings switch does.
    setComputerUseGhostMode(false);
    scope (exit) setComputerUseGhostMode(false);
    if (args.length > 3)
    {
        setComputerUseSetting(true);
        setSentenceLoopSetting(true);
        setComputerUseProvider(args[3], "local-fixture-key", "deepseek-v4.1-flash");
    }
    // This driver stands in for the conversation owner. The app grants the
    // desktop route per conversation (desktoproute.d); without a context the
    // tool correctly refuses input because the route has no authorization.
    ComputerUseContext context;
    context.present = true;
    context.route = "computeruse-input-test";
    context.baseUrl = args.length > 3 ? args[3] : "";
    context.apiKey = "local-fixture-key";
    context.model = "deepseek-v4.1-flash";
    context.desktop = DesktopRoute(true, true, true, "test fixture");
    auto previousContext = installComputerUseContext(context);
    scope (exit) installComputerUseContext(previousContext);
    // The harness can pin the operator's computer-use Thinking level, so the
    // loop's wire payload is verified end to end (not just the menu).
    if (args.length > 4) setComputerUseThinking(args[4]);
    auto cases = parseJSON(readText(args[1])).array;
    foreach (index, item; cases)
    {
        const requestedMode = "input_mode" in item.object
            ? item["input_mode"].str : "";
        if (requestedMode == "virtual") setComputerUseGhostMode(true);
        else if (requestedMode == "native") setComputerUseGhostMode(false);
        auto before = GetForegroundWindow();
        Thread interrupter;
        if (auto delay = "test_abort_after_ms" in item.object)
        {
            const milliseconds = delay.integer;
            interrupter = new Thread({ Thread.sleep(msecs(milliseconds)); requestComputerUseAbort(); });
            interrupter.start();
        }
        bool loopOn = true;
        if (auto flag = "sentence_loop" in item.object)
            loopOn = flag.type == JSONType.true_;
        setSentenceLoopSetting(loopOn);
        auto result = experimentalComputerUseExecute(item.toString(), "");
        setSentenceLoopSetting(true);
        if (interrupter !is null) { interrupter.join(); clearComputerUseAbort(); }
        JSONValue output;
        output["failed"] = result.failed;
        output["output"] = result.output;
        output["images"] = cast(long) result.images.length;
        JSONValue[] details;
        foreach (imageIndex, attachment; result.images)
        {
            JSONValue detail;
            detail["name"] = attachment.name;
            detail["mime"] = attachment.mimeType;
            if (args.length > 2)
            {
                const path = buildPath(args[2], "frame-" ~ to!string(index) ~ "-" ~ to!string(imageIndex) ~ ".jpg");
                write(path, Base64.decode(attachment.base64Data));
                detail["path"] = path;
            }
            details ~= detail;
        }
        output["image_details"] = details;
        output["foreground_unchanged"] = before is GetForegroundWindow();
        writeln(output.toString());
        Thread.sleep(150.msecs);
    }
    return 0;
}
