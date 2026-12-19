module reminder_ui_probe;

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core : opencodeTheme, setOpencodeStateDirectoryForTesting;
import auroraopencode.hostreminder : registerAuroraHostReminderProfile;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.file : exists, mkdirRecurse, tempDir;
import std.path : buildPath;
import std.stdio : writeln;
import std.string : indexOf;

int main()
{
    const root = buildPath(tempDir(), "aurora-reminder-ui-probe");
    const state = buildPath(root, "state");
    const workspace = buildPath(root, "aurora-host-probe");
    mkdirRecurse(state);
    mkdirRecurse(workspace);
    setOpencodeStateDirectoryForTesting(state);
    registerAuroraHostReminderProfile();

    WindowOptions options;
    options.title = "Aurora reminder UI probe";
    options.width = 1100;
    options.height = 900;
    options.renderer = RendererPreference.software;
    auto window = new GuiWindow(options, opencodeTheme());
    auto app = new OpenCodeRoot(window);
    window.setRoot(app);
    scope (exit) app.shutdownClient();

    app.enableToolsForTesting(workspace);
    const ready = MonoTime.currTime + 20.seconds;
    while (app.startupPendingForTesting() && MonoTime.currTime < ready)
    {
        window.onNativeTick(0.02);
        Thread.sleep(5.msecs);
    }

    assert(app.remindersButtonPresentForTesting(),
        "Reminders button is missing from the composer controls");
    auto driver = new UiTestDriver(window);
    const summary = app.remindersDialogSummaryForTesting();
    writeln("tracked summary: ", summary);
    assert(summary.indexOf("aurora-host") >= 0,
        "tracked reminders dialog does not report the active aurora-host reminder");
    assert(driver.paint(), "painting the reminders dialog failed");
    if (!exists("build")) mkdirRecurse("build");
    const summaryShot = buildPath("build", "reminder-ui-summary.ppm");
    window.saveScreenshot(summaryShot);
    writeln("summary screenshot: ", summaryShot);
    assert(app.reminderEditorPresentForTesting(),
        "reminder editor fields are missing from the UI");
    assert(driver.paint(), "painting the reminder editor failed");
    const editorShot = buildPath("build", "reminder-ui-editor.ppm");
    window.saveScreenshot(editorShot);
    writeln("editor screenshot: ", editorShot);
    writeln("PASS reminder UI probe: button, tracked summary, editor fields");
    return 0;
}
