module plan_agent_ui_contracts;

// The plan leads the agent contract, and the experimental automatic-follow-up
// divider is gone from both the transcript and Settings.

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core;
import auroraopencode.tools : builtinToolDefinitions;
import core.thread : Thread;
import core.time : MonoTime, msecs;
import std.conv : to;
import std.file : mkdirRecurse, tempDir;
import std.path : buildPath, absolutePath;
import std.string : indexOf;
import std.stdio : writeln;

private Widget find(Widget root, string id)
{
    if (root.id() == id) return root;
    foreach (child; root.children()) if (auto found = find(child, id)) return found;
    return null;
}

int main()
{
    foreach (tool; builtinToolDefinitions())
        if (tool.name == "update_plan")
        {
            assert(tool.description.indexOf("one advisory plan") >= 0 &&
                tool.description.indexOf("stable") >= 0,
                "update_plan does not describe the plan as a live state");
            assert(tool.description.indexOf("Follow the steps in order") < 0,
                "update_plan still requires rigid step order");
        }
    foreach (tool; builtinToolDefinitions())
        if (tool.name == "read_plan")
            assert(tool.description.indexOf("view=history") >= 0,
                "read_plan does not expose retained plan history");

    const state = absolutePath(buildPath(tempDir(), "aurora-plan-ui-" ~ to!string(MonoTime.currTime.ticks)));
    mkdirRecurse(state); setOpencodeStateDirectoryForTesting(state);
    Settings settings; settings.baseUrl = "http://127.0.0.1:1/v1"; settings.apiKey = "fixture";
    settings.workspace = state; settings.toolsEnabled = false; settings.quickTitle = false;
    saveSettings(settings);
    WindowOptions options; options.width = 1100; options.height = 820;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto root = new OpenCodeRoot(window); window.setRoot(root);
    scope(exit) { root.shutdownClient(); window.close(); }
    auto driver = new UiTestDriver(window);
    foreach (_; 0 .. 20) { root.tickTree(0.02); driver.paint(); Thread.sleep(10.msecs); }

    // Plan mode lives beside Tools, to its right, and offers approval once a
    // proposal records an open plan.
    root.addConversationForTesting(["user", "assistant"],
        ["Implement the requested change", "I will inspect the current source first."]);
    root.pauseToolContinuationForTesting();
    assert(driver.paint(), "composer did not paint");
    auto tools = find(root, "oc-tools");
    auto plan = find(root, "oc-planmode");
    assert(tools !is null && plan !is null, "Tools/Plan composer controls are missing");
    assert(tools.visible() && plan.visible(), "Tools/Plan controls are hidden");
    assert(plan.bounds().x >= tools.bounds().x + tools.bounds().width,
        "Plan control is not to the right of Tools");
    root.setPlanModeForTesting(true);
    assert(root.planModeForTesting(), "Plan control did not arm Plan mode");
    root.injectToolResultForTesting("update_plan", "", false,
        `{"plan":[{"id":"inspect","step":"Inspect the current source","status":"pending"}]}`);
    root.rebuildForTesting();
    assert(driver.paint(), "plan proposal did not paint");
    assert(root.planApprovalControlsForTesting() == "AdR",
        "Approval controls are not offered for the recorded plan");

    const prompt = root.systemPromptViewerTextForTesting();
    root.dismissPopupForTesting();
    assert(prompt.indexOf("Planning is advisory") >= 0 && prompt.indexOf("Small requests need no plan") >= 0,
        "Live prompt lost advisory planning");
    assert(prompt.indexOf("original scope") >= 0 && prompt.indexOf("delivery assessment") >= 0,
        "Live prompt lost original user scope or outcome assessment");
    assert(prompt.indexOf("execution checks establish the behavior they exercise") >= 0,
        "Live prompt lost the boundary between narrow checks and delivered behavior");
    assert(prompt.indexOf("Recover provider and tool failures automatically") >= 0 &&
        prompt.indexOf("Do not make unrelated edits to appear active") >= 0,
        "Live prompt lost useful recovery without arbitrary action pressure");
    assert(prompt.indexOf("Never keep working a stale step") < 0,
        "A legacy planning gate survived the rewrite");

    assert(root.providerSelectorPresentForTesting(), "Settings did not open");
    assert(find(root, "oc-provider") !is null, "Settings probe control is not visible");
    assert(find(root, "oc-planmode-setting") !is null,
        "The Plan mode setting is missing from Settings");
    auto youtubeSetting = cast(CheckBox) find(root, "oc-youtubetranscript");
    assert(youtubeSetting !is null && youtubeSetting.checked(),
        "The YouTube transcript tool setting must be present and on by default");
    youtubeSetting.setChecked(false, true);
    root.flushRepositoryForTesting();
    assert(!loadSettings().youtubeTranscript,
        "unchecking YouTube transcript tool must persist to settings.json");
    youtubeSetting.setChecked(true, true);
    root.flushRepositoryForTesting();
    assert(loadSettings().youtubeTranscript,
        "re-checking YouTube transcript tool must persist to settings.json");
    assert(find(root, "oc-followupdivider") is null,
        "The removed follow-up option is still in Settings");
    root.dismissPopupForTesting();
    writeln("PASS live prompt preserves scope, delivery, optional plans and useful recovery; Settings no longer offers the follow-up divider");
    return 0;
}
