module auroraopencode.requestreminder;

import auroraopencode.core : ChatSession, ChatRequestMessage, activeMessagePath;
import std.algorithm : sort;
import std.file : dirEntries, exists, isDir, isFile, readText, SpanMode;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath, extension;
import std.process : environment;
import std.string : indexOf, strip, toLower;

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

/// A data-driven reminder definition loaded from JSON. Definitions from more
/// specific layers replace earlier definitions with the same id.
struct RequestReminderDefinition
{
    string id;
    string label;
    string description;
    int order;
    bool enabled = true;
    string[] workspaceContains;
    string[] keywords;
    int recentUserMessages;
    string text;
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
/// Load errors collected during the latest request-reminder resolution.
__gshared string[] requestReminderErrors;

private __gshared RequestReminderProfile[string] _profiles;
private __gshared RequestReminderDefinition[string] _definitions;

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

void registerRequestReminderDefinition(RequestReminderDefinition definition)
{
    if (definition.id.length == 0)
        throw new Exception("request reminder definition id must not be empty");
    _definitions[definition.id] = definition;
}

void unregisterRequestReminderDefinition(string id)
{
    _definitions.remove(id);
}

void clearRequestReminderProfiles()
{
    _profiles = null;
    _definitions = null;
}

void setRequestReminderProfiles(RequestReminderProfile[] profiles)
{
    _profiles = null;
    _definitions = null;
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

RequestReminderDefinition[] requestReminderDefinitions()
{
    auto values = _definitions.values;
    sort!((a, b) => a.order != b.order ? a.order < b.order :
        a.id < b.id)(values);
    return values;
}

private string readJsonString(const ref JSONValue[string] object, string key,
    string source, string fallback = "", bool required = false)
{
    auto found = key in object;
    if (found is null)
    {
        if (required)
            throw new Exception(source ~ ": missing string field '" ~ key ~ "'");
        return fallback;
    }
    if ((*found).type != JSONType.string)
        throw new Exception(source ~ ": field '" ~ key ~ "' must be a string");
    return (*found).str;
}

private int readJsonInt(const ref JSONValue[string] object, string key,
    string source, int fallback = 0)
{
    auto found = key in object;
    if (found is null)
        return fallback;
    if ((*found).type != JSONType.integer)
        throw new Exception(source ~ ": field '" ~ key ~ "' must be an integer");
    return cast(int) (*found).integer;
}

private bool readJsonBool(const ref JSONValue[string] object, string key,
    string source, bool fallback = true)
{
    auto found = key in object;
    if (found is null)
        return fallback;
    if ((*found).type == JSONType.true_)
        return true;
    if ((*found).type == JSONType.false_)
        return false;
    throw new Exception(source ~ ": field '" ~ key ~ "' must be a boolean");
}

private string[] readJsonStringArray(const ref JSONValue[string] object,
    string key, string source)
{
    auto found = key in object;
    if (found is null)
        return null;
    if ((*found).type != JSONType.array)
        throw new Exception(source ~ ": field '" ~ key ~ "' must be an array");
    string[] values;
    foreach (item; (*found).array)
    {
        if (item.type != JSONType.string)
            throw new Exception(source ~ ": field '" ~ key ~ "' must contain only strings");
        values ~= item.str;
    }
    return values;
}

RequestReminderDefinition parseRequestReminderDefinition(string json,
    string source = "reminder")
{
    JSONValue root;
    try
        root = parseJSON(json);
    catch (Exception error)
        throw new Exception(source ~ ": invalid reminder JSON: " ~ error.msg);
    if (root.type != JSONType.object)
        throw new Exception(source ~ ": reminder definition must be a JSON object");
    auto object = root.object;
    RequestReminderDefinition definition;
    definition.id = strip(readJsonString(object, "id", source, "", true));
    if (definition.id.length == 0)
        throw new Exception(source ~ ": reminder id must not be empty");
    definition.label = strip(readJsonString(object, "title", source,
        readJsonString(object, "label", source, "")));
    if (definition.label.length == 0)
        definition.label = definition.id;
    definition.description = readJsonString(object, "description", source, "");
    definition.order = readJsonInt(object, "order", source, 0);
    definition.enabled = readJsonBool(object, "enabled", source, true);
    if (auto matchValue = "match" in object)
    {
        if ((*matchValue).type != JSONType.object)
            throw new Exception(source ~ ": field 'match' must be an object");
        auto match = (*matchValue).object;
        definition.workspaceContains = readJsonStringArray(match,
            "workspaceContains", source);
        definition.keywords = readJsonStringArray(match, "keywords", source);
        definition.recentUserMessages = readJsonInt(match,
            "recentUserMessages", source, 24);
        if (definition.recentUserMessages < 0)
            throw new Exception(source ~ ": recentUserMessages must not be negative");
    }
    definition.text = readJsonString(object, "text", source, "", true);
    if (strip(definition.text).length == 0)
        throw new Exception(source ~ ": reminder text must not be empty");
    return definition;
}

RequestReminderDefinition[] loadRequestReminderDefinitionsFromDirectory(
    string directory, ref string[] errors)
{
    RequestReminderDefinition[] definitions;
    if (directory.length == 0)
        return definitions;
    bool present;
    try
        present = exists(directory) && isDir(directory);
    catch (Exception error)
    {
        errors ~= directory ~ ": could not inspect reminder directory: " ~ error.msg;
        return definitions;
    }
    if (!present)
        return definitions;
    string[] files;
    try
    {
        foreach (entry; dirEntries(directory, SpanMode.shallow))
            if (isFile(entry.name) && extension(entry.name) == ".json")
                files ~= entry.name;
    }
    catch (Exception error)
    {
        errors ~= directory ~ ": could not list reminder definitions: " ~ error.msg;
        return definitions;
    }
    sort(files);
    foreach (file; files)
    {
        try
            definitions ~= parseRequestReminderDefinition(readText(file), file);
        catch (Exception error)
            errors ~= file ~ ": " ~ error.msg;
    }
    return definitions;
}

private string userReminderDefinitionsDirectory()
{
    auto appData = environment.get("APPDATA", "");
    if (appData.length == 0)
        return "";
    return buildPath(appData, "Aurora OpenCode", "reminders");
}

private string projectReminderDefinitionsDirectory(string workspace)
{
    if (workspace.length == 0)
        return "";
    return buildPath(workspace, ".aurora", "reminders");
}

private bool containsAnyKeyword(string text, const string[] keywords)
{
    if (text.length == 0 || keywords.length == 0)
        return false;
    const lower = toLower(text);
    foreach (keyword; keywords)
    {
        const needle = toLower(keyword);
        if (needle.length && lower.indexOf(needle) >= 0)
            return true;
    }
    return false;
}

private bool definitionActive(const ref RequestReminderDefinition definition,
    const ref ChatSession session, string workspace)
{
    if (!definition.enabled)
        return false;
    const hasRules = definition.workspaceContains.length > 0 ||
        definition.keywords.length > 0;
    if (!hasRules)
        return true;
    const ws = toLower(workspace);
    foreach (pattern; definition.workspaceContains)
    {
        const needle = toLower(pattern);
        if (needle.length && ws.indexOf(needle) >= 0)
            return true;
    }
    if (definition.keywords.length == 0)
        return false;
    if (containsAnyKeyword(session.objective, definition.keywords) ||
        containsAnyKeyword(session.goal, definition.keywords) ||
        containsAnyKeyword(session.contract.requestedOutcome,
            definition.keywords))
        return true;
    foreach (constraint; session.contract.constraints)
        if (containsAnyKeyword(constraint, definition.keywords))
            return true;
    if (definition.recentUserMessages > 0)
    {
        size_t seen;
        foreach_reverse (index; activeMessagePath(session))
        {
            const ref message = session.messages[index];
            if (message.role != "user" || message.internal)
                continue;
            if (containsAnyKeyword(message.content, definition.keywords))
                return true;
            ++seen;
            if (seen >= cast(size_t) definition.recentUserMessages)
                break;
        }
    }
    return false;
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

private struct ResolvedReminderEntry
{
    string id;
    string label;
    string description;
    int order;
    bool dataDriven;
    RequestReminderProfile profile;
    RequestReminderDefinition definition;
}

RequestReminder[] activeRequestReminders(const ref ChatSession session,
    string workspace)
{
    requestReminderErrors = null;
    ResolvedReminderEntry[] entries;
    size_t[string] positions;

    void addEntry(ResolvedReminderEntry entry)
    {
        if (entry.id.length == 0)
            return;
        if (auto existing = entry.id in positions)
            entries[*existing] = entry;
        else
        {
            positions[entry.id] = entries.length;
            entries ~= entry;
        }
    }

    void addDefinition(RequestReminderDefinition definition)
    {
        ResolvedReminderEntry entry;
        entry.id = definition.id;
        entry.label = definition.label.length ? definition.label : definition.id;
        entry.description = definition.description;
        entry.order = definition.order;
        entry.dataDriven = true;
        entry.definition = definition;
        addEntry(entry);
    }

    // Precedence: built-in/registered definitions, registered programmatic
    // profiles, user definitions, then project-local definitions.
    foreach (definition; _definitions.values)
        addDefinition(definition);
    foreach (profile; _profiles.values)
    {
        ResolvedReminderEntry entry;
        entry.id = profile.id;
        entry.label = profile.label.length ? profile.label : profile.id;
        entry.description = profile.description;
        entry.order = profile.order;
        entry.dataDriven = false;
        entry.profile = profile;
        addEntry(entry);
    }
    string[] loadErrors;
    foreach (definition; loadRequestReminderDefinitionsFromDirectory(
        userReminderDefinitionsDirectory(), loadErrors))
        addDefinition(definition);
    foreach (definition; loadRequestReminderDefinitionsFromDirectory(
        projectReminderDefinitionsDirectory(workspace), loadErrors))
        addDefinition(definition);
    requestReminderErrors = loadErrors;

    sort!((a, b) => a.order != b.order ? a.order < b.order :
        a.id < b.id)(entries);

    RequestReminder[] result;
    foreach (entry; entries)
    {
        if (entry.dataDriven)
        {
            if (!entry.definition.enabled)
                continue;
            bool active;
            try
                active = definitionActive(entry.definition, session, workspace);
            catch (Throwable error)
            {
                reportReminderFailure(entry.id, error);
                continue;
            }
            if (!active)
                continue;
            const text = strip(entry.definition.text);
            if (text.length == 0)
                continue;
            result ~= RequestReminder(entry.id, entry.label, text);
            continue;
        }
        const profile = entry.profile;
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
