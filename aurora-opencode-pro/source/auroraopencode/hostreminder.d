module auroraopencode.hostreminder;

import auroraopencode.requestreminder : parseRequestReminderDefinition,
    registerRequestReminderDefinition;

private enum string auroraHostDefinition =
    import("reminders/aurora-host.json");
private enum string auroraHostQuickGuiDefinition =
    import("reminders/aurora-host-quick-gui.json");
private enum string auroraHostGuiProgramsDefinition =
    import("reminders/aurora-host-gui-programs.json");
private enum string requestReminderHowtoDefinition =
    import("reminders/request-reminder-howto.json");

void registerAuroraHostReminderProfile()
{
    registerRequestReminderDefinition(parseRequestReminderDefinition(
        auroraHostDefinition, "built-in reminders/aurora-host.json"));
    registerRequestReminderDefinition(parseRequestReminderDefinition(
        auroraHostQuickGuiDefinition,
        "built-in reminders/aurora-host-quick-gui.json"));
    registerRequestReminderDefinition(parseRequestReminderDefinition(
        auroraHostGuiProgramsDefinition,
        "built-in reminders/aurora-host-gui-programs.json"));
    registerRequestReminderDefinition(parseRequestReminderDefinition(
        requestReminderHowtoDefinition,
        "built-in reminders/request-reminder-howto.json"));
}
