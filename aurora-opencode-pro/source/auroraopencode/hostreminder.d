module auroraopencode.hostreminder;

import auroraopencode.requestreminder : parseRequestReminderDefinition,
    registerRequestReminderDefinition;

private enum string auroraHostDefinition =
    import("reminders/aurora-host.json");

void registerAuroraHostReminderProfile()
{
    auto definition = parseRequestReminderDefinition(auroraHostDefinition,
        "built-in reminders/aurora-host.json");
    registerRequestReminderDefinition(definition);
}
