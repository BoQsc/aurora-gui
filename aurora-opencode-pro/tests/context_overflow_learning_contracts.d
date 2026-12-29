module context_overflow_learning_contracts;

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core : Settings, saveSettings,
    setOpencodeStateDirectoryForTesting, opencodeTheme,
    setContextBudgetForModel, setContextCompactionForModel;
import auroraopencode.agentloop : nonContextClientFailure;
import core.time : MonoTime, seconds, msecs;
import core.thread : Thread;
import std.array : replicate;
import std.conv : to;
import std.file : mkdirRecurse;
import std.path : absolutePath;
import std.stdio : writeln;

int main()
{
    assert(nonContextClientFailure(
        "Upstream returned HTTP 400: Model \"deepseek-v4.1-flash\" is not " ~
        "supported on this endpoint. [https://api.commandcode.ai/provider/v1]"),
        "An unsupported-model 400 was not recognized as a client error");
    assert(nonContextClientFailure(
        "Upstream returned HTTP 400: Model deepseek/deepseek-v4.1-flash isn't " ~
        "included in OpenCode Go. See the models it includes at " ~
        "https://opencode.ai/console/go. [https://opencode.ai/zen/go/v1]"),
        "A model-not-included 400 was treated as a context overflow");
    assert(nonContextClientFailure("HTTP 401: invalid API key"));
    assert(nonContextClientFailure(
        "Upstream returned HTTP 400: The provider rejected this request " ~
        "(type: invalid_request_error). [https://api.commandcode.ai/provider/v1]"),
        "A generic provider invalid_request_error 400 was treated as overflow");
    assert(!nonContextClientFailure(
        "Upstream returned HTTP 400: request (100000 tokens) exceeds the " ~
        "available context size (80000 tokens), try increasing it"),
        "A real context overflow was misread as a client error");

    const state = absolutePath("context-overflow-learning-" ~
        to!string(MonoTime.currTime.ticks));
    mkdirRecurse(state); setOpencodeStateDirectoryForTesting(state);
    Settings settings; settings.baseUrl = "http://127.0.0.1:9/v1";
    settings.apiKey = ""; settings.quickTitle = false;
    settings.model = "deepseek-v4.1-flash";
    settings.toolsEnabled = true;
    setContextBudgetForModel(settings, settings.baseUrl, settings.model, 500_000);
    setContextCompactionForModel(settings, settings.baseUrl, settings.model, true);
    saveSettings(settings);
    WindowOptions options; options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window); window.setRoot(root);
    scope(exit) root.shutdownClient();
    const ready = MonoTime.currTime + 5.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < ready)
    {
        window.onNativeTick(0.02);
        Thread.sleep(5.msecs);
    }
    assert(!root.startupPendingForTesting());

    // A large transcript makes the opaque-size fallback eligible (above the
    // 40,000-token estimate floor). A generic HTTP 400 naming an unsupported
    // model is still a client error, not a context overflow.
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["x".replicate(200_000), "Reply."]);
    assert(root.requestContextBudgetForTesting(settings.model) == 500_000);
    foreach (_; 0 .. 12)
    {
        root.failRequestThroughServiceForTesting(
            "Upstream returned HTTP 400: Model \"deepseek-v4.1-flash\" is not " ~
            "supported on this endpoint. [https://api.commandcode.ai/provider/v1]");
        assert(root.requestContextBudgetForTesting(settings.model) == 500_000,
            "A non-overflow HTTP 400 shrank the learned compaction budget");
    }
    // CommandCode's generic invalid_request_error is likewise not evidence of
    // context pressure, even when the transcript is large enough for the
    // opaque-overflow size fallback.
    foreach (_; 0 .. 12)
    {
        root.failRequestThroughServiceForTesting(
            "Upstream returned HTTP 400: The provider rejected this request " ~
            "(type: invalid_request_error). [https://api.commandcode.ai/provider/v1]");
        assert(root.requestContextBudgetForTesting(settings.model) == 500_000,
            "A generic invalid_request_error shrank the learned compaction budget");
    }

    // An opaque oversized request may tighten the budget toward the attempted
    // size once, but repeated evidence must never compound it to the 1024-token
    // floor or leak that estimate into a fresh conversation.
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["x".replicate(200_000), "Reply."]);
    root.failRequestThroughServiceForTesting(
        "Upstream returned HTTP 400: The request could not be processed " ~
        "[https://api.opencode.ai/zen/go/v1]");
    const int opaqueBudget = root.requestContextBudgetForTesting(settings.model);
    assert(opaqueBudget >= 32_768 && opaqueBudget < 500_000,
        "An opaque 400 did not tighten the chat budget toward the attempted size");
    foreach (_; 0 .. 12)
    {
        root.failRequestThroughServiceForTesting(
            "Upstream returned HTTP 400: The request could not be processed " ~
            "[https://api.opencode.ai/zen/go/v1]");
        assert(root.requestContextBudgetForTesting(settings.model) == opaqueBudget,
            "Repeated opaque overflow evidence compounded the budget");
    }
    root.newChatForTesting();
    assert(root.requestContextBudgetForTesting(settings.model) == 500_000,
        "An opaque estimate from an old chat leaked into a fresh conversation");

    // A genuine refusal that reports the provider window still learns a
    // tighter target, and repeated identical evidence does not compound it.
    root.newChatForTesting();
    root.addConversationForTesting(["user", "assistant"],
        ["Long task.", "Reply."]);
    root.failRequestThroughServiceForTesting(
        "Upstream returned HTTP 400: request (100000 tokens) exceeds the " ~
        "available context size (80000 tokens), try increasing it");
    assert(root.requestContextBudgetForTesting(settings.model) == 60_000,
        "A genuine context overflow did not learn a tighter budget");
    foreach (_; 0 .. 5)
    {
        root.failRequestThroughServiceForTesting(
            "request (90000 tokens) exceeds the available context size " ~
            "(80000 tokens), try increasing it");
        assert(root.requestContextBudgetForTesting(settings.model) == 60_000,
            "Repeated identical overflow evidence compounded the budget");
    }
    writeln("PASS non-overflow HTTP 400 leaves the compaction budget intact; genuine overflows learn once");
    return 0;
}
