module request_reminder_contracts;

import auroraopencode.core : ChatSession, ChatMessage, ChatRequestMessage;
import auroraopencode.hostreminder : registerAuroraHostReminderProfile;
import auroraopencode.requestpolicy : RequestPolicy, prepareAgentRequest;
import auroraopencode.requestreminder : RequestReminderProfile,
    activeRequestReminders, appendRequestReminders, clearRequestReminderProfiles,
    formatRequestReminderText, registerRequestReminderProfile,
    requestReminderMessages, requestReminderProfiles, unregisterRequestReminderProfile;
import std.functional : toDelegate;
import std.string : indexOf;
import std.stdio : writeln;

private void require(bool condition, string message)
{
    if (!condition)
        throw new Exception(message);
}

private bool alwaysActive(const ref ChatSession session, string workspace)
{
    return true;
}

private bool demoWorkspaceActive(const ref ChatSession session, string workspace)
{
    return workspace == "C:/demo";
}

private string firstText(const ref ChatSession session, string workspace)
{
    return "Inspect the complete workflow before stopping.";
}

private string secondText(const ref ChatSession session, string workspace)
{
    return "Second profile reminder.";
}

private string emptyText(const ref ChatSession session, string workspace)
{
    return "   ";
}

private bool containsReminder(const(ChatRequestMessage)[] messages, string id)
{
    const needle = "[Request reminder: " ~ id ~ "]";
    foreach (message; messages)
        if (message.role == "system" && message.content.indexOf(needle) >= 0)
            return true;
    return false;
}

int main()
{
    clearRequestReminderProfiles();

    RequestReminderProfile profile;
    profile.id = "alpha";
    profile.label = "Alpha";
    profile.order = 20;
    profile.active = toDelegate(&alwaysActive);
    profile.render = toDelegate(&firstText);
    registerRequestReminderProfile(profile);
    profile.id = "beta";
    profile.label = "Beta";
    profile.order = 10;
    profile.active = toDelegate(&alwaysActive);
    profile.render = toDelegate(&secondText);
    registerRequestReminderProfile(profile);
    profile.id = "inactive";
    profile.order = 15;
    profile.active = toDelegate(&demoWorkspaceActive);
    profile.render = toDelegate(&firstText);
    registerRequestReminderProfile(profile);
    profile.id = "empty";
    profile.order = 30;
    profile.active = toDelegate(&alwaysActive);
    profile.render = toDelegate(&emptyText);
    registerRequestReminderProfile(profile);

    auto profiles = requestReminderProfiles();
    require(profiles.length == 4 && profiles[0].id == "beta" &&
        profiles[1].id == "inactive" && profiles[2].id == "alpha",
        "request reminder profiles must be ordered deterministically");

    ChatSession session;
    session.contract.workspace = "C:/demo";
    auto reminders = activeRequestReminders(session, "C:/demo");
    require(reminders.length == 3 &&
        reminders[0].id == "beta" && reminders[1].id == "inactive" &&
        reminders[2].id == "alpha",
        "active request reminders must respect profile order and active predicates");
    require(formatRequestReminderText(reminders[0]).indexOf(
        "[Request reminder: beta]") == 0,
        "reminder messages must carry a stable profile header");

    auto messages = requestReminderMessages(session, "C:/other");
    require(messages.length == 2 && messages[0].role == "system" &&
        messages[0].content.indexOf("Second profile reminder.") >= 0,
        "request reminder messages must be role system and exclude inactive/empty profiles");
    ChatRequestMessage[] appended;
    require(appendRequestReminders(appended, session, "C:/demo") == 3 &&
        appended.length == 3,
        "appendRequestReminders did not append the active reminders");

    // Re-registering same id replaces it without duplicating the profile.
    profile.id = "alpha";
    profile.order = 20;
    profile.active = toDelegate(&alwaysActive);
    profile.render = toDelegate(&secondText);
    registerRequestReminderProfile(profile);
    require(requestReminderProfiles().length == 4,
        "registering an existing profile id duplicated it");
    require(activeRequestReminders(session, "C:/other")[1].text == "Second profile reminder.",
        "replacement profile text did not take effect");
    unregisterRequestReminderProfile("empty");
    require(requestReminderProfiles().length == 3,
        "unregisterRequestReminderProfile did not remove the profile");

    // Integration: the generic hook must appear in the actual assembled
    // request, follow the workspace predicate, and never mutate saved history.
    clearRequestReminderProfiles();
    profile.id = "scoped";
    profile.label = "Scoped";
    profile.order = 1;
    profile.active = toDelegate(&demoWorkspaceActive);
    profile.render = toDelegate(&firstText);
    registerRequestReminderProfile(profile);
    ChatSession requestSession;
    requestSession.contract.workspace = "C:/demo";
    RequestPolicy policy;
    policy.baseSystemPrompt = "base prompt";
    policy.toolsEnabled = false;
    policy.contextLimit = 0;
    auto prepared = prepareAgentRequest(requestSession, policy);
    require(containsReminder(prepared.messages, "scoped"),
        "prepareAgentRequest did not append the active generic reminder");
    require(requestSession.messages.length == 0,
        "request reminders leaked into saved conversation history");
    auto preparedAgain = prepareAgentRequest(requestSession, policy);
    require(containsReminder(preparedAgain.messages, "scoped"),
        "request reminder was not attached to a later request");
    require(requestSession.messages.length == 0,
        "repeated request assembly mutated saved conversation history");

    requestSession.contract.workspace = "C:/other";
    auto preparedInactive = prepareAgentRequest(requestSession, policy);
    require(!containsReminder(preparedInactive.messages, "scoped"),
        "inactive profile was appended to an unrelated request");

    // Aurora Host is a profile on the same generic mechanism.
    clearRequestReminderProfiles();
    registerAuroraHostReminderProfile();
    ChatSession hostSession;
    hostSession.contract.workspace = "C:/repo/aurora/aurora-host-core";
    auto hostReminders = activeRequestReminders(hostSession,
        hostSession.contract.workspace);
    require(hostReminders.length == 1 && hostReminders[0].id == "aurora-host" &&
        hostReminders[0].text.indexOf("Aurora Host itself") >= 0,
        "Aurora Host profile did not activate for an Aurora Host workspace");

    ChatSession promptSession;
    ChatMessage userMessage;
    userMessage.id = "request-aurora-host";
    userMessage.role = "user";
    userMessage.content = "Fix the live reload behavior in Aurora Host itself.";
    promptSession.messages ~= userMessage;
    promptSession.activeLeafId = userMessage.id;
    require(activeRequestReminders(promptSession, "").length == 1,
        "Aurora Host profile did not activate from the user's request subject");

    ChatSession unrelated;
    userMessage.id = "request-other";
    userMessage.content = "Rename a variable in the local parser.";
    unrelated.messages ~= userMessage;
    unrelated.activeLeafId = userMessage.id;
    require(activeRequestReminders(unrelated, "C:/repo/other").length == 0,
        "Aurora Host profile leaked into an unrelated request");

    clearRequestReminderProfiles();
    writeln("PASS request reminders: generic registry, per-request injection, history isolation, Aurora Host profile");
    return 0;
}