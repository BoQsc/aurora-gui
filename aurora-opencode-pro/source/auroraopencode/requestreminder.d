module auroraopencode.requestreminder;

import auroraopencode.core : ChatSession, ChatRequestMessage;
import std.algorithm : sort;
import std.string : strip;

/// A reminder profile decides whether it applies to the current request and,
/// when active, renders a compact hidden system reminder for that request.
alias RequestReminderActive = bool delegate(const ref ChatSession session,
    string workspace);
alias RequestReminderRender = string delegate(const ref ChatSession session,
    string workspace);

struct RequestReminderProfile
{
    string id;
    string label;
    string description;
    int order;
    RequestReminderActive active;
    RequestReminderRender render;
}

struct RequestReminder
{
    string id;
    string label;
    string text;
}

/// Optional diagnostic hook. A failing profile is skipped so it cannot break
/// an outgoing request.
__gshared void delegate(string profileId, Throwable error) onRequestReminderFailure;

private __gshared RequestReminderProfile[string] _profiles;

void registerRequestReminderProfile(RequestReminderProfile profile)
{
    if (profile.id.length == 0)
        throw new Exception("request reminder profile id must not be empty");
    _profiles[profile.id] = profile;
}

void unregisterRequestReminderProfile(string id)
{
    _profiles.remove(id);
}

void clearRequestReminderProfiles()
{
    _profiles = null;
}

void setRequestReminderProfiles(RequestReminderProfile[] profiles)
{
    _profiles = null;
    foreach (profile; profiles)
        registerRequestReminderProfile(profile);
}

RequestReminderProfile[] requestReminderProfiles()
{
    auto values = _profiles.values;
    sort!((a, b) => a.order != b.order ? a.order < b.order :
        a.id < b.id)(values);
    return values;
}

private void reportReminderFailure(string profileId, Throwable error)
{
    if (onRequestReminderFailure is null)
        return;
    try
        onRequestReminderFailure(profileId, error);
    catch (Throwable)
    {
    }
}

RequestReminder[] activeRequestReminders(const ref ChatSession session,
    string workspace)
{
    RequestReminder[] result;
    foreach (profile; requestReminderProfiles())
    {
        if (profile.active is null)
            continue;
        bool active;
        try
            active = profile.active(session, workspace);
        catch (Throwable error)
        {
            reportReminderFailure(profile.id, error);
            continue;
        }
        if (!active || profile.render is null)
            continue;
        string text;
        try
            text = profile.render(session, workspace);
        catch (Throwable error)
        {
            reportReminderFailure(profile.id, error);
            continue;
        }
        text = strip(text);
        if (text.length == 0)
            continue;
        result ~= RequestReminder(profile.id,
            profile.label.length ? profile.label : profile.id, text);
    }
    return result;
}

string formatRequestReminderText(const RequestReminder reminder)
{
    return "[Request reminder: " ~ reminder.id ~ "]\n" ~ reminder.text;
}

ChatRequestMessage[] requestReminderMessages(const ref ChatSession session,
    string workspace = "")
{
    ChatRequestMessage[] result;
    foreach (reminder; activeRequestReminders(session, workspace))
    {
        ChatRequestMessage message;
        message.role = "system";
        message.content = formatRequestReminderText(reminder);
        result ~= message;
    }
    return result;
}

size_t appendRequestReminders(ref ChatRequestMessage[] messages,
    const ref ChatSession session, string workspace = "")
{
    auto reminders = requestReminderMessages(session, workspace);
    messages ~= reminders;
    return reminders.length;
}