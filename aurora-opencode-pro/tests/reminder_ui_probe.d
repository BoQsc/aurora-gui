module reminder_ui_probe;

import aurora;
import auroraopencode.appui : OpenCodeRoot;
import auroraopencode.core : loadSettings, opencodeTheme, saveSettings,
    setOpencodeStateDirectoryForTesting;
import auroraopencode.hostreminder : registerAuroraHostReminderProfile;
import auroraopencode.requestreminder : registerRequestReminderDefinition,
    RequestReminderDefinition;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.conv : to;
import std.file : exists, mkdirRecurse, tempDir;
import std.path : buildPath;
import std.stdio : writeln;
import std.string : indexOf;
import std.utf : toUTF8;

Widget find(Widget widget, string id)
{
    if (widget.id() == id) return widget;
    foreach (child; widget.children())
        if (auto found = find(child, id)) return found;
    return null;
}

private Point globalCenter(Widget widget)
{
    const origin = widget.localToGlobal(Point(0, 0));
    return Point(origin.x + widget.bounds().width / 2,
        origin.y + widget.bounds().height / 2);
}

private bool isDescendantOf(Widget widget, Widget ancestor)
{
    for (auto node = widget; node !is null; node = node.parent())
        if (node is ancestor) return true;
    return false;
}

int main()
{
    const root = buildPath(tempDir(), "aurora-reminder-ui-probe");
    const state = buildPath(root, "state");
    const workspace = buildPath(root, "aurora-host-probe");
    mkdirRecurse(state);
    mkdirRecurse(workspace);
    setOpencodeStateDirectoryForTesting(state);
    auto settings = loadSettings();
    settings.requestReminders = true;
    saveSettings(settings);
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
    assert(driver.paint(), "painting the composer failed");

    // The Reminders trigger is a compact bell stacked above the microphone in
    // the composer, not a text button in the footer controls row.
    auto reminders = find(app, "oc-reminders");
    auto dictation = find(app, "oc-dictation");
    auto composer = find(app, "oc-composer");
    auto controls = find(app, "oc-composer-controls");
    assert(reminders !is null && dictation !is null &&
        composer !is null && controls !is null,
        "composer controls are missing from the UI");
    assert(isDescendantOf(reminders, composer),
        "Reminders trigger should live inside the composer");
    assert(!isDescendantOf(reminders, controls),
        "Reminders trigger should no longer sit in the footer controls row");
    auto remindersButton = cast(Button) reminders;
    assert(remindersButton !is null, "Reminders trigger should be a Button");
    assert(toUTF8(remindersButton.text()) == "",
        "Reminders trigger should be an icon-only button");
    const remindersOrigin = reminders.localToGlobal(Point(0, 0));
    const dictationOrigin = dictation.localToGlobal(Point(0, 0));
    assert(remindersOrigin.y + reminders.bounds().height <= dictationOrigin.y,
        "Reminders trigger should sit above the microphone");
    assert(remindersOrigin.x <= dictationOrigin.x + 1 &&
        dictationOrigin.x <= remindersOrigin.x + 1,
        "Reminders trigger should align in the microphone's right-hand column");
    writeln("PASS Reminders bell stacks above the microphone in the composer");

    // Clicking the bell opens the Request reminders dialog.
    driver.click(globalCenter(reminders));
    assert(driver.paint(), "painting the reminders dialog failed");
    assert(find(app, "oc-reminders-summary") !is null,
        "clicking the Reminders bell did not open the Request reminders dialog");
    auto remindersClose = cast(Button) find(app, "oc-reminders-close");
    assert(remindersClose !is null, "reminders dialog has no Close button");
    remindersClose.activate();
    assert(driver.paint(), "closing the reminders dialog failed");
    writeln("PASS clicking the bell opens the Request reminders dialog");

    assert(app.toggleSettingsSectionForTesting("oc-settings-options"),
        "Settings Options section is missing");
    auto remindersCheck = cast(CheckBox) find(app, "oc-requestreminders");
    assert(remindersCheck !is null,
        "Request reminders checkbox is missing from Settings");
    assert(remindersCheck.checked(),
        "Request reminders checkbox did not reflect the saved opt-in");
    remindersCheck.setChecked(false, true);
    app.flushRepositoryForTesting();
    assert(!loadSettings().requestReminders,
        "toggling Request reminders off did not persist");
    remindersCheck.setChecked(true, true);
    app.flushRepositoryForTesting();
    assert(loadSettings().requestReminders,
        "toggling Request reminders on did not persist");

    const summary = app.remindersDialogSummaryForTesting();
    writeln("tracked summary: ", summary);
    assert(summary.indexOf("aurora-host") >= 0,
        "tracked reminders dialog does not report the active aurora-host reminder");
    assert(driver.paint(), "painting the reminders dialog failed");
    if (!exists("build")) mkdirRecurse("build");
    const summaryShot = buildPath("build", "reminder-ui-summary.ppm");
    window.saveScreenshot(summaryShot);
    writeln("summary screenshot: ", summaryShot);
    assert(app.remindersScrollMaxForTesting() >= 0,
        "reminders dialog is missing its scroll viewport");
    foreach (i; 0 .. 12)
    {
        RequestReminderDefinition extra;
        extra.id = "probe-scroll-" ~ to!string(i);
        extra.label = "Probe reminder " ~ to!string(i);
        extra.order = 100 + i;
        extra.enabled = true;
        extra.text = "Probe reminder body " ~ to!string(i);
        registerRequestReminderDefinition(extra);
    }
    app.remindersDialogSummaryForTesting();
    assert(driver.paint(), "painting the overflowed reminders dialog failed");
    assert(app.remindersScrollMaxForTesting() > 0,
        "reminders dialog did not scroll when the reminder list overflowed");
    const overflowShot = buildPath("build", "reminder-ui-overflow.ppm");
    window.saveScreenshot(overflowShot);
    writeln("overflow screenshot: ", overflowShot);
    assert(app.reminderEditorPresentForTesting(),
        "reminder editor fields are missing from the UI");
    assert(driver.paint(), "painting the reminder editor failed");
    const editorShot = buildPath("build", "reminder-ui-editor.ppm");
    window.saveScreenshot(editorShot);
    writeln("editor screenshot: ", editorShot);
    writeln("PASS reminder UI probe: button, tracked summary, editor fields");
    return 0;
}
