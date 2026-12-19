module auroraopencode.hostreminder;

import auroraopencode.core : ChatSession, activeMessagePath;
import auroraopencode.requestreminder : RequestReminderProfile,
    registerRequestReminderProfile;
import std.functional : toDelegate;
import std.string : indexOf, toLower;

private bool mentionsAuroraHost(string text)
{
    if (text.length == 0)
        return false;
    const lower = toLower(text);
    return lower.indexOf("aurora host") >= 0 ||
        lower.indexOf("aurora-host") >= 0 ||
        lower.indexOf("aurora_host") >= 0 ||
        lower.indexOf("aurorahost") >= 0;
}

bool auroraHostReminderActive(const ref ChatSession session, string workspace)
{
    const ws = toLower(workspace);
    if (ws.indexOf("aurora-host") >= 0 ||
        ws.indexOf("aurora_host") >= 0 ||
        ws.indexOf("aurora\\apps\\") >= 0 ||
        ws.indexOf("aurora/apps/") >= 0)
        return true;
    if (mentionsAuroraHost(session.objective) ||
        mentionsAuroraHost(session.goal) ||
        mentionsAuroraHost(session.contract.requestedOutcome))
        return true;
    foreach (constraint; session.contract.constraints)
        if (mentionsAuroraHost(constraint))
            return true;
    size_t seen;
    foreach_reverse (index; activeMessagePath(session))
    {
        const ref message = session.messages[index];
        if (message.role != "user" || message.internal)
            continue;
        if (mentionsAuroraHost(message.content))
            return true;
        ++seen;
        if (seen >= 24)
            break;
    }
    return false;
}

private string renderAuroraHostReminder(const ref ChatSession session,
    string workspace)
{
    return "Subject: Aurora Host itself (host runtime, host-core, live scenes, " ~
        "and host apps), unless the user explicitly narrows the subject to " ~
        "something else — not a demo or an adjacent artifact.\n" ~
        "Depth floor: treat every named feature/example and \"or similar\" as a " ~
        "minimum scope. Cover the relevant capability class: nested composition, " ~
        "overlays/hover/tooltips, state and persistence, keyboard/focus, resize, " ~
        "empty/error paths, and complete end-to-end workflows.\n" ~
        "Before finishing: run a shallow-result audit and verify behavior with " ~
        "real interaction, state or pixel evidence. A happy-path smoke check or " ~
        "a built control is not depth.";
}

void registerAuroraHostReminderProfile()
{
    RequestReminderProfile profile;
    profile.id = "aurora-host";
    profile.label = "Aurora Host";
    profile.description = "Depth reminder active for work on Aurora Host itself";
    profile.order = 100;
    profile.active = toDelegate(&auroraHostReminderActive);
    profile.render = toDelegate(&renderAuroraHostReminder);
    registerRequestReminderProfile(profile);
}