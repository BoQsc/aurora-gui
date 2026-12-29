module auroraopencode.requestreminder;

import auroraopencode.core : ChatSession, ChatRequestMessage, activeMessagePath;
import std.algorithm : min, sort;
import std.array : split;
import std.file : dirEntries, exists, isDir, isFile, mkdirRecurse, readText, SpanMode, write;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName, extension;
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

/// Effective reminder definition plus its source and current activation state,
/// for user-visible tracking and editing in the Aurora OpenCode UI.
struct RequestReminderView
{
    RequestReminderDefinition definition;
    string label;
    string source;
    string filePath;
    bool programmatic;
    bool active;
    string activeText;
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
    string directory, ref string[] errors, string[string]* filePaths = null)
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
        {
            auto definition = parseRequestReminderDefinition(readText(file), file);
            definitions ~= definition;
            if (filePaths !is null)
                (*filePaths)[definition.id] = file;
        }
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

private string safeReminderFileStem(string id)
{
    string result;
    foreach (char ch; id)
    {
        if ((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
            (ch >= '0' && ch <= '9') || ch == '-' || ch == '_')
            result ~= ch;
        else
            result ~= '_';
    }
    return result.length ? result : "reminder";
}

private string writableReminderDefinitionPath(string id, string workspace)
{
    auto userDir = userReminderDefinitionsDirectory();
    if (userDir.length)
        return buildPath(userDir, safeReminderFileStem(id) ~ ".json");
    auto projectDir = projectReminderDefinitionsDirectory(workspace);
    if (projectDir.length)
        return buildPath(projectDir, safeReminderFileStem(id) ~ ".json");
    return "";
}

/// Persist a definition as the JSON file the loader reads on the next request.
void saveRequestReminderDefinition(string path, RequestReminderDefinition definition)
{
    if (path.length == 0)
        throw new Exception("reminder definition has no writable path");
    if (definition.id.length == 0)
        throw new Exception("reminder id must not be empty");
    if (strip(definition.text).length == 0)
        throw new Exception("reminder text must not be empty");
    const parent = dirName(path);
    if (parent.length && !exists(parent))
        mkdirRecurse(parent);
    JSONValue root;
    root["id"] = JSONValue(definition.id);
    root["title"] = JSONValue(definition.label.length
        ? definition.label : definition.id);
    if (definition.description.length)
        root["description"] = JSONValue(definition.description);
    root["order"] = JSONValue(definition.order);
    root["enabled"] = JSONValue(definition.enabled);
    JSONValue match;
    match["workspaceContains"] = JSONValue(definition.workspaceContains);
    match["keywords"] = JSONValue(definition.keywords);
    match["recentUserMessages"] = JSONValue(definition.recentUserMessages);
    root["match"] = match;
    root["text"] = JSONValue(definition.text);
    write(path, root.toPrettyString() ~ "\n");
}

private string normalizedReminderText(string text)
{
    string result;
    bool pendingSpace;
    foreach (char ch; text.toLower)
    {
        const wordChar = (ch >= 'a' && ch <= 'z') ||
            (ch >= '0' && ch <= '9') || (cast(ubyte) ch >= 0x80);
        if (wordChar)
        {
            if (pendingSpace && result.length)
                result ~= ' ';
            pendingSpace = false;
            result ~= ch;
        }
        else if (result.length)
            pendingSpace = true;
    }
    return result;
}

private string compactReminderText(string normalized)
{
    string result;
    foreach (char ch; normalized)
        if (ch != ' ')
            result ~= ch;
    return result;
}

private bool keywordMatchesNormalized(string normalizedText,
    string compactText, string keyword)
{
    const needle = normalizedReminderText(keyword);
    if (needle.length == 0 || normalizedText.length == 0)
        return false;
    if (normalizedText.indexOf(needle) >= 0)
        return true;
    const compactNeedle = compactReminderText(needle);
    if (compactNeedle.length && compactText.indexOf(compactNeedle) >= 0)
        return true;
    const words = needle.split(" ");
    if (words.length != 2)
        return false;
    const tokens = normalizedText.split(" ");
    foreach (i, token; tokens)
    {
        if (token.indexOf(words[0]) < 0)
            continue;
        const end = min(tokens.length, i + 3);
        foreach (j; i .. end)
            if (tokens[j].indexOf(words[1]) >= 0)
                return true;
    }
    foreach (i, token; tokens)
    {
        if (token.indexOf(words[1]) < 0)
            continue;
        const end = min(tokens.length, i + 3);
        foreach (j; i .. end)
            if (tokens[j].indexOf(words[0]) >= 0)
                return true;
    }
    return false;
}

private bool containsAnyKeyword(string text, const string[] keywords)
{
    if (text.length == 0 || keywords.length == 0)
        return false;
    const normalized = normalizedReminderText(text);
    if (normalized.length == 0)
        return false;
    const compact = compactReminderText(normalized);
    foreach (keyword; keywords)
    {
        if (keywordMatchesNormalized(normalized, compact, keyword))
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
    if (containsAnyKeyword(workspace, definition.workspaceContains))
        return true;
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

/// Merge built-in, user, project and registered reminder definitions by id, then
/// evaluate them for this conversation so the UI can show what is tracked and
/// what is actually attached to the current request context.
RequestReminderView[] inspectRequestReminders(const ref ChatSession session,
    string workspace)
{
    requestReminderErrors = null;
    RequestReminderView[] views;
    size_t[string] positions;

    void addView(RequestReminderView view)
    {
        if (view.definition.id.length == 0)
            return;
        if (auto existing = view.definition.id in positions)
            views[*existing] = view;
        else
        {
            positions[view.definition.id] = views.length;
            views ~= view;
        }
    }

    void addDefinition(RequestReminderDefinition definition, string source,
        string filePath)
    {
        RequestReminderView view;
        view.definition = definition;
        view.label = definition.label.length ? definition.label : definition.id;
        view.source = source;
        view.filePath = filePath.length ? filePath
            : writableReminderDefinitionPath(definition.id, workspace);
        addView(view);
    }

    foreach (definition; _definitions.values)
        addDefinition(definition, "built-in", "");
    foreach (profile; _profiles.values)
    {
        RequestReminderDefinition definition;
        definition.id = profile.id;
        definition.label = profile.label.length ? profile.label : profile.id;
        definition.description = profile.description;
        definition.order = profile.order;
        definition.enabled = true;
        RequestReminderView view;
        view.definition = definition;
        view.label = definition.label;
        view.source = "registered profile";
        view.filePath = writableReminderDefinitionPath(profile.id, workspace);
        view.programmatic = true;
        addView(view);
    }
    string[] loadErrors;
    string[string] userPaths, projectPaths;
    foreach (definition; loadRequestReminderDefinitionsFromDirectory(
        userReminderDefinitionsDirectory(), loadErrors, &userPaths))
    {
        auto path = definition.id in userPaths;
        addDefinition(definition, "user", path !is null ? *path : "");
    }
    foreach (definition; loadRequestReminderDefinitionsFromDirectory(
        projectReminderDefinitionsDirectory(workspace), loadErrors,
        &projectPaths))
    {
        auto path = definition.id in projectPaths;
        addDefinition(definition, "project", path !is null ? *path : "");
    }
    requestReminderErrors = loadErrors;
    sort!((a, b) => a.definition.order != b.definition.order
        ? a.definition.order < b.definition.order
        : a.definition.id < b.definition.id)(views);
    foreach (ref view; views)
    {
        if (view.programmatic)
        {
            auto profile = view.definition.id in _profiles;
            if (profile is null || (*profile).active is null)
                continue;
            try
            {
                view.active = (*profile).active(session, workspace);
                if (view.active && (*profile).render !is null)
                    view.activeText = strip((*profile).render(session, workspace));
            }
            catch (Throwable error)
            {
                reportReminderFailure(view.definition.id, error);
                view.active = false;
            }
            continue;
        }
        if (!view.definition.enabled)
            continue;
        try
        {
            view.active = definitionActive(view.definition, session, workspace);
            if (view.active)
                view.activeText = strip(view.definition.text);
        }
        catch (Throwable error)
        {
            reportReminderFailure(view.definition.id, error);
            view.active = false;
        }
    }
    return views;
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
