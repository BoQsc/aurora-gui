module computer_thinking_menu_probe;

// Verifies the composer Thinking dropdown's "Computer use" cascade: the model
// row, the level selection, persistence into Settings, the request-level
// override for computer rounds, and the left-opening submenu. The widgets and
// menu here are the ones the desktop window draws.

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core : ChatMessage, ChatSession, Settings, loadSettings,
    saveSettings, setOpencodeStateDirectoryForTesting, opencodeTheme;
import auroraopencode.computeruse : computerUseReasoningField,
    computerUseThinkingMode;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.conv : to;
import std.file : mkdirRecurse, rmdirRecurse, tempDir;
import std.path : buildPath;
import std.stdio : writeln;
import std.string : indexOf;
import std.uuid : randomUUID;

int main()
{
    const directory = buildPath(tempDir(),
        "aurora-cu-thinking-" ~ randomUUID().toString());
    mkdirRecurse(directory);
    void cleanup()
    {
        try { rmdirRecurse(directory); }
        catch (Exception) {}
    }
    scope (exit) cleanup();
    setOpencodeStateDirectoryForTesting(directory);
    Settings settings;
    settings.baseUrl = "http://127.0.0.1:1/v1";
    settings.apiKey = "";
    settings.quickTitle = false;
    settings.workspace = directory;
    settings.experimentalComputerUse = true;
    settings.experimentalReactiveParagraph = false;
    saveSettings(settings);

    WindowOptions options;
    options.title = "Aurora computer-use Thinking probe";
    options.width = 1200;
    options.height = 900;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window);
    window.setRoot(root);
    scope (exit) root.shutdownClient();
    const ready = MonoTime.currTime + 15.seconds;
    while (root.startupPendingForTesting() && MonoTime.currTime < ready)
    {
        window.onNativeTick(0.02);
        Thread.sleep(5.msecs);
    }
    assert(!root.startupPendingForTesting(),
        "the offscreen UI never finished starting");

    // Desktop work defaults to Low, so the cascade names the model computer use
    // will call and checks Low on a settings file that never chose a level.
    auto labels = root.computerUseMenuLabelsForTesting();
    writeln("computer use rows: ", labels);
    assert(labels.length == 6,
        "expected model + 5 levels, got " ~ labels.to!string);
    assert(labels[0] == "[ ] Model: " ~ settings.model,
        "the cascade does not name the computer-use model: " ~ labels[0]);
    assert(labels[1] == "[ ] Same as chat",
        "a fresh level must not read as Same as chat: " ~ labels[1]);
    assert(labels[2] == "[ ] Off" && labels[3] == "[x] Low" &&
        labels[4] == "[ ] Medium" && labels[5] == "[ ] High",
        "the level rows are wrong: " ~ labels.to!string);
    assert(root.computerThinkingForTesting() == "low");
    assert(computerUseThinkingMode == "low",
        "the Low default did not reach the computer-use module");
    assert(loadSettings().computerThinking == "low");

    // Choosing High persists it and pushes it into the computer tool's rounds.
    root.setComputerThinkingForTesting("high");
    assert(root.computerThinkingForTesting() == "high");
    assert(computerUseThinkingMode == "high",
        "the selected level did not reach the computer-use module");
    root.flushSettingsForTesting();
    assert(loadSettings().computerThinking == "high",
        "the selected level did not persist");
    labels = root.computerUseMenuLabelsForTesting();
    assert(labels[5] == "[x] High" && labels[1] == "[ ] Same as chat",
        "the checkmark did not move to High: " ~ labels.to!string);
    // The loop forwards the selected standard effort and omits Off/Same as chat.
    assert(computerUseReasoningField("high")
        .indexOf(`"reasoning_effort":"high"`) >= 0,
        "a selected High level was not forwarded to the loop");
    assert(computerUseReasoningField("off").length == 0 &&
        computerUseReasoningField("").length == 0,
        "Off/Same as chat must omit reasoning_effort");

    // A request that continues a computer tool result uses the computer level;
    // an ordinary text turn keeps the conversation's own mode.
    ChatSession computerSession;
    computerSession.model = settings.model;
    computerSession.thinkingMode = "medium";
    ChatMessage user;
    user.role = "user";
    user.content = "drive it";
    ChatMessage call;
    call.role = "assistant";
    ChatMessage result;
    result.role = "tool";
    result.toolName = "computer";
    result.content = "Clicked.";
    computerSession.messages = [user, call, result];
    assert(root.continuesComputerBatchForTesting(computerSession),
        "a trailing computer result was not recognized");
    assert(root.requestThinkingModeForTesting(computerSession) == "high",
        "the computer round ignored the computer-use level");
    // The live reply placeholder may already be appended when the label asks.
    ChatMessage placeholder;
    placeholder.role = "assistant";
    computerSession.messages ~= placeholder;
    assert(root.requestThinkingModeForTesting(computerSession) == "high",
        "an empty reply placeholder hid the computer batch");

    ChatSession chatSession;
    chatSession.model = settings.model;
    chatSession.thinkingMode = "medium";
    chatSession.messages = [user];
    assert(!root.continuesComputerBatchForTesting(chatSession),
        "a plain user turn was mistaken for a computer batch");
    assert(root.requestThinkingModeForTesting(chatSession) == "medium",
        "a plain turn did not keep the conversation's mode");

    // Same as chat returns the computer round to the conversation's mode and
    // leaves the loop on its provider default.
    root.setComputerThinkingForTesting("chat");
    assert(root.computerThinkingForTesting() == "chat");
    assert(computerUseThinkingMode.length == 0,
        "following the chat must not pin a loop level");
    labels = root.computerUseMenuLabelsForTesting();
    assert(labels[1] == "[x] Same as chat",
        "Same as chat was not checked: " ~ labels[1]);
    assert(root.requestThinkingModeForTesting(computerSession) == "medium",
        "Same as chat did not restore the conversation's mode");

    // The cascade slides out to the right of its row.
    root.setComputerThinkingForTesting("low");
    assert(root.computerUseSubmenuOpensRightForTesting(),
        "the Computer use cascade did not open to the right");
    window.onNativeTick(0.02);
    const shot = buildPath(tempDir(), "aurora-cu-thinking-shot", "menu.png");
    mkdirRecurse(buildPath(tempDir(), "aurora-cu-thinking-shot"));
    window.saveScreenshot(shot);
    writeln("screenshot: ", shot);
    root.dismissPopupForTesting();

    writeln("PASS computer-use Thinking cascade: model, levels, persistence, " ~
        "Low default, request override and right expansion");
    return 0;
}
