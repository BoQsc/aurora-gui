module opencodelite.settings;

import aurorahost.atomic_file : publishFile, readPublishedText;
import std.file : exists, mkdirRecurse, readText, tempDir;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.process : environment;
import std.string : indexOf, join, splitLines, strip, stripRight, toLower;

immutable string openCodeBaseUrl = "https://opencode.ai/zen/go/v1";
immutable string openCodeModel = "deepseek-v4.1-flash";
immutable string openAiBaseUrl = "https://api.openai.com/v1";
immutable string openAiModel = "gpt-4o-mini";
immutable string commandCodeBaseUrl = "https://api.commandcode.ai/provider/v1";
immutable string commandCodeModel = "deepseek/deepseek-v4.1-flash";
immutable string localBaseUrl = "http://127.0.0.1:8080/v1";

struct LiteSettings
{
    string baseUrl = openCodeBaseUrl;
    string model = openCodeModel;
    string apiKey;
    string openCodeKey;
    string openAiKey;
    string commandCodeKey;
    string openCodeModelName = openCodeModel;
    string openAiModelName = openAiModel;
    string commandCodeModelName = commandCodeModel;
    string effort;
    bool keylessLocal;
    bool railHidden;
    string workspace;
    string recentWorkspaces;
    string providerProfiles;
    bool allowWrites;
    bool commandsOn;
    bool thinkingOn = true;
    bool toolsOn;
    bool planOn;
}

bool isCommandCodeBaseUrl(string value)
{
    return normalizeBaseUrl(value) == commandCodeBaseUrl;
}

struct ProviderUrl
{
    bool secure;
    string host;
    ushort port;
    string path;
}

/// One parser for the settings form, loopback exception and HTTP transport.
bool parseProviderUrl(string url, out ProviderUrl parsed)
{
    foreach (ch; url)
        if (ch <= ' ' || ch == 127 || ch == '\\' || ch == '?' || ch == '#' ||
            ch == '@' || ch == '|') return false;
    const schemeEnd = url.indexOf("://");
    if (schemeEnd < 0) return false;
    const scheme = url[0 .. schemeEnd].toLower;
    if (scheme != "http" && scheme != "https") return false;
    const rest = url[schemeEnd + 3 .. $];
    const slash = rest.indexOf('/');
    const authority = slash < 0 ? rest : rest[0 .. slash];
    if (!authority.length) return false;
    parsed.secure = scheme == "https";
    parsed.port = parsed.secure ? 443 : 80;
    const colon = authority.indexOf(':');
    if (colon >= 0)
    {
        parsed.host = authority[0 .. colon];
        uint port;
        foreach (digit; authority[colon + 1 .. $])
        {
            if (digit < '0' || digit > '9') return false;
            port = port * 10 + digit - '0';
            if (port > ushort.max) return false;
        }
        if (!port) return false;
        parsed.port = cast(ushort) port;
    }
    else parsed.host = authority;
    parsed.path = slash < 0 ? "/" : rest[slash .. $];
    return parsed.host.length != 0;
}

bool isLoopback(string value)
{
    ProviderUrl url;
    return parseProviderUrl(value.strip, url) &&
        (url.host == "127.0.0.1" || url.host.toLower == "localhost");
}

bool validApiKey(string value)
{
    foreach (ch; value)
        if (ch <= ' ' || ch == 127) return false;
    return true;
}

bool providerReady(in LiteSettings settings)
{
    return settings.apiKey.length || (settings.keylessLocal && isLoopback(settings.baseUrl));
}

string providerLabel(string base)
{
    return isOpenCodeBaseUrl(base) ? "OpenCode" :
        isOpenAiBaseUrl(base) ? "OpenAI" :
        isCommandCodeBaseUrl(base) ? "CommandCode" :
        isLoopback(base) ? "Local" : "Custom provider";
}

string providerKey(in LiteSettings settings, string base)
{
    if (isOpenCodeBaseUrl(base)) return settings.openCodeKey;
    if (isOpenAiBaseUrl(base)) return settings.openAiKey;
    if (isCommandCodeBaseUrl(base)) return settings.commandCodeKey;
    return normalizeBaseUrl(base) == normalizeBaseUrl(settings.baseUrl) ? settings.apiKey : "";
}

void rememberProvider(ref LiteSettings settings)
{
    if (isOpenCodeBaseUrl(settings.baseUrl))
    {
        settings.openCodeKey = settings.apiKey;
        settings.openCodeModelName = settings.model;
    }
    else if (isOpenAiBaseUrl(settings.baseUrl))
    {
        settings.openAiKey = settings.apiKey;
        settings.openAiModelName = settings.model;
    }
    else if (isCommandCodeBaseUrl(settings.baseUrl))
    {
        settings.commandCodeKey = settings.apiKey;
        settings.commandCodeModelName = settings.model;
    }
}

string presetModel(in LiteSettings settings, string base)
{
    if (isOpenCodeBaseUrl(base)) return settings.openCodeModelName;
    if (isOpenAiBaseUrl(base)) return settings.openAiModelName;
    if (isCommandCodeBaseUrl(base)) return settings.commandCodeModelName;
    return "local-model";
}

bool sameWorkspace(string first, string second)
{
    import std.path : buildNormalizedPath;
    if (first == second) return true;
    if (!first.length || !second.length) return false;
    return buildNormalizedPath(first).toLower == buildNormalizedPath(second).toLower;
}

void rememberWorkspace(ref LiteSettings settings, string path)
{
    string[] entries;
    if (path.length) entries ~= path;
    foreach (entry; settings.recentWorkspaces.splitLines)
        if (entry.length && !sameWorkspace(entry, path) && entries.length < 8)
            entries ~= entry;
    settings.recentWorkspaces = entries.join("\n");
    settings.workspace = path;
}

string sessionHeader(string base, string id)
{
    if (!id.length || id.indexOf('\r') >= 0 || id.indexOf('\n') >= 0) return "";
    if (isCommandCodeBaseUrl(base)) return "CommandCode-Session-Id: " ~ id ~ "\r\n";
    if (isOpenCodeBaseUrl(base)) return "x-opencode-session: " ~ id ~ "\r\n";
    return "";
}

string effectiveEffort(in LiteSettings settings)
{
    if (!settings.thinkingOn) return isCommandCodeBaseUrl(settings.baseUrl) ? "off" : "none";
    foreach (effort; ["low", "medium", "high"])
        if (settings.effort == effort) return effort;
    import std.string : lastIndexOf;
    const model = settings.model.strip;
    return model[model.lastIndexOf('/') + 1 .. $].toLower == "deepseek-v4.1-flash" ? "high" : "low";
}

bool isOpenCodeBaseUrl(string value)
{
    return normalizeBaseUrl(value) == normalizeBaseUrl(openCodeBaseUrl);
}

bool isOpenAiBaseUrl(string value)
{
    return normalizeBaseUrl(value) == normalizeBaseUrl(openAiBaseUrl);
}

private string normalizeBaseUrl(string value)
{
    value = value.strip.stripRight("/");
    // URL paths on custom servers can be case-sensitive.
    const scheme = value.indexOf("://");
    if (scheme < 0) return value;
    const path = value.indexOf('/', scheme + 3);
    return path < 0 ? value.toLower : value[0 .. path].toLower ~ value[path .. $];
}

string defaultSettingsPath()
{
    auto overrideDir = environment.get("AURORA_LITE_STATE_DIR", "");
    if (overrideDir.length > 0)
        return buildPath(overrideDir, "settings.json");
    auto root = environment.get("APPDATA", "");
    if (root.length == 0)
        root = environment.get("LOCALAPPDATA", "");
    if (root.length == 0)
        root = tempDir();
    return buildPath(root, "AuroraOpenCodeLiteV2", "settings.json");
}

LiteSettings loadSettings(string path = null)
{
    LiteSettings settings;
    const firstRun = !path.length && !environment.get("AURORA_LITE_STATE_DIR", "").length;
    if (path.length == 0)
        path = defaultSettingsPath();
    if (exists(path))
    {
        try
        {
            const document = parseJSON(readPublishedText(path));
            if ("baseUrl" in document.object)
                settings.baseUrl = document["baseUrl"].str;
            if ("model" in document.object)
                settings.model = document["model"].str;
            if ("apiKey" in document.object)
                settings.apiKey = document["apiKey"].str;
            if ("openCodeKey" in document.object)
                settings.openCodeKey = document["openCodeKey"].str;
            if ("openAiKey" in document.object)
                settings.openAiKey = document["openAiKey"].str;
            if ("commandCodeKey" in document.object)
                settings.commandCodeKey = document["commandCodeKey"].str;
            if ("commandCodeModelName" in document.object)
                settings.commandCodeModelName = document["commandCodeModelName"].str;
            if ("effort" in document.object) settings.effort = document["effort"].str;
            if ("keylessLocal" in document.object)
                settings.keylessLocal = document["keylessLocal"].boolean;
            if ("railHidden" in document.object)
                settings.railHidden = document["railHidden"].boolean;
            if ("openCodeModelName" in document.object)
                settings.openCodeModelName = document["openCodeModelName"].str;
            if ("openAiModelName" in document.object)
                settings.openAiModelName = document["openAiModelName"].str;
            if ("workspace" in document.object)
                settings.workspace = document["workspace"].str;
            if ("recentWorkspaces" in document.object)
                settings.recentWorkspaces = document["recentWorkspaces"].str;
            if ("providerProfiles" in document.object)
                settings.providerProfiles = document["providerProfiles"].str;
            if ("allowWrites" in document.object)
                settings.allowWrites = document["allowWrites"].boolean;
            if ("commandsOn" in document.object)
                settings.commandsOn = document["commandsOn"].boolean;
            if ("thinkingOn" in document.object)
                settings.thinkingOn = document["thinkingOn"].boolean;
            if ("toolsOn" in document.object)
                settings.toolsOn = document["toolsOn"].boolean;
            if ("planOn" in document.object)
                settings.planOn = document["planOn"].boolean;
        }
        catch (Exception)
        {
            // A malformed settings file falls back to defaults; the UI can repair it.
        }
    }
    if (settings.baseUrl.length == 0)
        settings.baseUrl = openCodeBaseUrl;
    if (settings.model.length == 0)
        settings.model = openCodeModel;
    if (settings.openCodeModelName.length == 0)
        settings.openCodeModelName = openCodeModel;
    if (settings.openAiModelName.length == 0)
        settings.openAiModelName = openAiModel;
    if (isOpenCodeBaseUrl(settings.baseUrl))
    {
        if (settings.openCodeKey.length == 0 && settings.apiKey.length > 0)
            settings.openCodeKey = settings.apiKey;
        if (firstRun && !exists(path) && settings.openCodeKey.length == 0)
            settings.openCodeKey = legacyProviderKey(openCodeBaseUrl);
        if (settings.apiKey.length == 0)
            settings.apiKey = settings.openCodeKey;
    }
    else if (isOpenAiBaseUrl(settings.baseUrl))
    {
        if (settings.openAiKey.length == 0 && settings.apiKey.length > 0)
            settings.openAiKey = settings.apiKey;
        if (settings.apiKey.length == 0)
            settings.apiKey = settings.openAiKey;
    }
    else if (isCommandCodeBaseUrl(settings.baseUrl))
    {
        if (!settings.apiKey.length) settings.apiKey = settings.commandCodeKey;
        settings.commandCodeKey = settings.apiKey;
    }
    if (!settings.commandCodeModelName.length) settings.commandCodeModelName = commandCodeModel;
    return settings;
}

// Never borrow Pro's active credential for a different endpoint. Disposable
// state directories must remain independent of this machine's configuration.
string legacyProviderKey(string base)
{
    if (environment.get("AURORA_LITE_STATE_DIR", "").length) return "";
    const commandCode = isCommandCodeBaseUrl(base);
    if (!commandCode && !isOpenCodeBaseUrl(base)) return "";
    const expected = commandCode ? "commandcode" : "opencode";
    const appData = environment.get("APPDATA", "");
    foreach (path; [
        buildPath(appData, "Aurora OpenCode", "Aurora OpenCode", "settings.json"),
        buildPath(appData, "Aurora OpenCode", "settings.json"),
    ])
    {
        if (appData.length == 0 || !exists(path))
            continue;
        try
        {
            const document = parseJSON(readPublishedText(path));
            if (document.type != JSONType.object)
                continue;
            if (auto savedBase = "baseUrl" in document.object)
                if (savedBase.type == JSONType.string &&
                    normalizeBaseUrl(savedBase.str) == normalizeBaseUrl(base))
                    if (auto key = "apiKey" in document.object)
                        if (key.type == JSONType.string && key.str.length > 0)
                            return key.str;
            if (auto keyEntries = "providerKeys" in document.object)
            {
                if (keyEntries.type != JSONType.array)
                    continue;
                foreach (entry; keyEntries.array)
                {
                    if (entry.type != JSONType.object)
                        continue;
                    string providerId;
                    string providerBase;
                    if (auto value = "providerId" in entry.object)
                        if (value.type == JSONType.string)
                            providerId = value.str;
                    if (auto value = "baseUrl" in entry.object)
                        if (value.type == JSONType.string)
                            providerBase = value.str;
                    if (providerBase.length ? normalizeBaseUrl(providerBase) !=
                        normalizeBaseUrl(base) : providerId != expected)
                        continue;
                    string[] keys;
                    foreach (name; ["apiKey", "additionalApiKey"])
                        if (auto value = name in entry.object)
                            if (value.type == JSONType.string)
                                keys ~= value.str;
                    if (auto extra = "extraApiKeys" in entry.object)
                        if (extra.type == JSONType.array)
                            foreach (value; extra.array)
                                if (value.type == JSONType.string)
                                    keys ~= value.str;
                    size_t active;
                    if (auto value = "activeKeyIndex" in entry.object)
                        if (value.type == JSONType.integer && value.integer >= 0)
                            active = cast(size_t) value.integer;
                    if (active < keys.length && keys[active].length > 0)
                        return keys[active];
                    foreach (key; keys)
                        if (key.length > 0)
                            return key;
                }
            }
        }
        catch (Exception)
        {
            // Ignore a damaged legacy file and keep looking.
        }
    }
    if (commandCode) return "";
    auto key = environment.get("OPENCODE_API_KEY", "").strip();
    if (key.length > 0)
        return key;
    const profile = environment.get("USERPROFILE", "");
    if (profile.length == 0)
        return "";
    try
    {
        const authPath = buildPath(profile, ".local", "share", "opencode",
            "auth.json");
        if (!exists(authPath))
            return "";
        const document = parseJSON(readText(authPath));
        foreach (provider; ["opencode-go", "opencode"])
        {
            if (auto entry = provider in document.object)
            {
                if (entry.type != JSONType.object)
                    continue;
                if (auto value = "key" in entry.object)
                    if (value.type == JSONType.string && value.str.length > 0)
                        return value.str;
                if (auto value = "access" in entry.object)
                    if (value.type == JSONType.string && value.str.length > 0)
                        return value.str;
            }
        }
    }
    catch (Exception)
    {
    }
    return "";
}

void saveSettings(in LiteSettings settings, string path = null)
{
    if (path.length == 0)
        path = defaultSettingsPath();
    const directory = dirName(path);
    if (directory.length != 0 && !exists(directory))
        mkdirRecurse(directory);
    JSONValue document;
    document["baseUrl"] = settings.baseUrl;
    document["model"] = settings.model;
    document["apiKey"] = settings.apiKey;
    document["openCodeKey"] = settings.openCodeKey;
    document["openAiKey"] = settings.openAiKey;
    document["commandCodeKey"] = settings.commandCodeKey;
    document["commandCodeModelName"] = settings.commandCodeModelName;
    document["effort"] = settings.effort;
    document["keylessLocal"] = settings.keylessLocal;
    document["railHidden"] = settings.railHidden;
    document["openCodeModelName"] = settings.openCodeModelName;
    document["openAiModelName"] = settings.openAiModelName;
    document["workspace"] = settings.workspace;
    document["recentWorkspaces"] = settings.recentWorkspaces;
    document["providerProfiles"] = settings.providerProfiles;
    document["allowWrites"] = JSONValue(settings.allowWrites);
    document["commandsOn"] = JSONValue(settings.commandsOn);
    document["thinkingOn"] = JSONValue(settings.thinkingOn);
    document["toolsOn"] = JSONValue(settings.toolsOn);
    document["planOn"] = JSONValue(settings.planOn);
    publishFile(path, document.toString() ~ "\n", true);
}
