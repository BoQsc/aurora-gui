module opencodelite.session;

import aurorahost.text_preview : utf8Prefix, utf8Suffix;
import core.sync.mutex : Mutex;
import core.sync.condition : Condition;
import aurorahost.background : WorkerGroup;
import core.thread : Thread;
import core.time : msecs;
import std.array : join;
import std.conv : to;
import std.datetime : Clock;
import std.datetime.stopwatch : StopWatch;
import std.file : SpanMode, dirEntries, exists, getcwd, isDir, mkdirRecurse,
    read, readText, remove, write;
import std.json : JSONType, JSONValue, parseJSON;
import std.path : absolutePath, baseName, buildNormalizedPath, buildPath,
    dirName, isAbsolute;
import std.process : Config, kill, spawnProcess, tryWait;
import std.string : indexOf, replace, split, splitLines, startsWith, strip,
    stripRight, toLower;
import std.utf : validate;
import opencodelite.http : Cancellation, SseResult, streamSse;
import opencodelite.settings : LiteSettings, defaultSettingsPath;

string modeInstructions(in LiteSettings settings)
{
    string[] parts;
    if (settings.thinkingOn)
        parts ~= "Thinking mode: reason carefully before the final answer.";
    if (settings.toolsOn)
    {
        parts ~= "Workspace tools are enabled. Inspect and edit files when the task needs it.";
        if (settings.commandsOn && !settings.planOn)
            parts ~= "You may run shell commands inside the workspace; every command waits for the user's approval.";
    }
    if (settings.planOn)
        parts ~= "Plan mode is on: use read-only tools to inspect the workspace, then reply with a concise, ordered plan. Do not modify files or run commands; wait for the user to turn Plan mode off before making changes.";
    return parts.join(" ");
}

unittest
{
    LiteSettings settings;
    auto instructions = modeInstructions(settings);
    assert(instructions.indexOf("Thinking") >= 0);
    settings.thinkingOn = false;
    settings.toolsOn = true;
    instructions = modeInstructions(settings);
    assert(instructions.indexOf("Thinking") < 0);
    assert(instructions.indexOf("tools") >= 0);
}

enum SessionEventKind
{
    delta,
    reasoning,
    tool,
    approval,
    done,
    failed,
}

struct SessionEvent
{
    SessionEventKind kind;
    string text;
}

struct ChatMessage
{
    string role;
    string content;
    string reasoning;
    string toolCallsJson;
    string toolCallId;

    this(string role, string content, string reasoning = "",
        string toolCallsJson = "", string toolCallId = "")
    {
        this.role = role;
        this.content = content;
        this.reasoning = reasoning;
        this.toolCallsJson = toolCallsJson;
        this.toolCallId = toolCallId;
    }
}

private struct StreamDelta
{
    string content;
    string reasoning;
    JSONValue[] toolCalls;
    string error;
    int promptTokens;
    int completionTokens;
    int totalTokens;
    bool hasUsage;
}

private struct ToolCallBuffer
{
    int index;
    string id;
    string name;
    string arguments;
}

/// One in-memory conversation with one in-flight streaming request.
final class ChatSession
{
    private LiteSettings _settings;
    private ChatMessage[] _messages;
    private Mutex _mutex;
    private SessionEvent[] _events;
    private Cancellation _cancellation;
    private static WorkerGroup workers;

    static bool workersIdle() { return workers.idle(); }
    private bool _busy;
    private int _promptTokens;
    private int _completionTokens;
    private int _totalTokens;
    private string _sessionId;
    private Mutex _approvalMutex;
    private Condition _approvalCondition;
    private bool _approvalPending;
    private bool _approvalDecided;
    private bool _approvalGranted;

    this(LiteSettings settings)
    {
        _settings = settings;
        _mutex = new Mutex();
        _approvalMutex = new Mutex();
        _approvalCondition = new Condition(_approvalMutex);
        _sessionId = "aurora-lite-" ~ to!string(Clock.currTime.stdTime);
    }

    LiteSettings settings() const
    {
        return _settings;
    }

    void updateSettings(LiteSettings settings)
    {
        synchronized (_mutex)
            _settings = settings;
    }

    ChatMessage[] messages()
    {
        synchronized (_mutex)
            return _messages.dup;
    }

    int totalTokens()
    {
        synchronized (_mutex)
            return _totalTokens;
    }

    /// Rebuild provider history when the user switches sessions or retries a
    /// turn. The caller owns the store; the session only needs a copy.
    void restore(ChatMessage[] history)
    {
        synchronized (_mutex)
            _messages = history.dup;
    }

    bool busy()
    {
        synchronized (_mutex)
            return _busy;
    }

    SessionEvent[] drain()
    {
        synchronized (_mutex)
        {
            auto copy = _events;
            _events = null;
            return copy;
        }
    }

    void cancel()
    {
        Cancellation cancellation;
        synchronized (_mutex)
            cancellation = _cancellation;
        if (cancellation !is null)
            cancellation.cancel();
        synchronized (_approvalMutex)
        {
            if (_approvalPending && !_approvalDecided)
            {
                _approvalGranted = false;
                _approvalDecided = true;
                _approvalCondition.notifyAll();
            }
        }
    }

    void approveWrite(bool granted)
    {
        synchronized (_approvalMutex)
        {
            if (!_approvalPending || _approvalDecided)
                return;
            _approvalGranted = granted;
            _approvalDecided = true;
            _approvalCondition.notifyAll();
        }
    }

    private bool requestWriteApproval(string preview)
    {
        synchronized (_approvalMutex)
        {
            _approvalPending = true;
            _approvalDecided = false;
            _approvalGranted = false;
        }
        emit(SessionEventKind.approval, preview);
        synchronized (_approvalMutex)
        {
            while (!_approvalDecided)
                _approvalCondition.wait();
            _approvalPending = false;
            return _approvalGranted;
        }
    }

    void send(string prompt, bool appendUser = true)
    {
        prompt = prompt.strip;
        if (prompt.length == 0)
            return;
        synchronized (_mutex)
        {
            if (_busy)
                return;
            if (appendUser)
                _messages ~= ChatMessage("user", prompt);
            _busy = true;
            _cancellation = new Cancellation();
        }
        workers.start(&runStream);
    }

    private void emit(SessionEventKind kind, string text)
    {
        synchronized (_mutex)
            _events ~= SessionEvent(kind, text);
    }

    private static StreamDelta parseDelta(string payload)
    {
        StreamDelta result;
        try
        {
            const document = parseJSON(payload);
            if (document.type != JSONType.object)
                return result;
            if (auto errorField = "error" in document.object)
            {
                if (errorField.type == JSONType.string)
                    result.error = errorField.str;
                else if (errorField.type == JSONType.object)
                    if (auto message = "message" in errorField.object)
                        if (message.type == JSONType.string)
                            result.error = message.str;
                if (result.error.length == 0)
                    result.error = "Provider returned a stream error";
                return result;
            }
            if (auto usage = "usage" in document.object)
                if (usage.type == JSONType.object)
                {
                    if (auto value = "prompt_tokens" in usage.object)
                        if (value.type == JSONType.integer)
                            result.promptTokens = cast(int) value.integer;
                    if (auto value = "completion_tokens" in usage.object)
                        if (value.type == JSONType.integer)
                            result.completionTokens = cast(int) value.integer;
                    if (auto value = "total_tokens" in usage.object)
                        if (value.type == JSONType.integer)
                            result.totalTokens = cast(int) value.integer;
                    if (result.totalTokens == 0)
                        result.totalTokens = result.promptTokens +
                            result.completionTokens;
                    result.hasUsage = true;
                }
            auto choices = "choices" in document.object;
            if (choices is null || choices.type != JSONType.array ||
                choices.array.length == 0)
                return result;
            const choice = choices.array[0];
            if (choice.type != JSONType.object)
                return result;
            auto delta = "delta" in choice.object;
            if (delta is null || delta.type != JSONType.object)
                return result;
            if (auto content = "content" in delta.object)
                if (content.type == JSONType.string)
                    result.content = content.str;
            if (auto reasoning = "reasoning_content" in delta.object)
                if (reasoning.type == JSONType.string)
                    result.reasoning = reasoning.str;
            if (result.reasoning.length == 0)
                if (auto aliasReasoning = "reasoning" in delta.object)
                    if (aliasReasoning.type == JSONType.string)
                        result.reasoning = aliasReasoning.str;
            if (auto calls = "tool_calls" in delta.object)
                if (calls.type == JSONType.array)
                    result.toolCalls = calls.array.dup;
        }
        catch (Exception)
        {
        }
        return result;
    }

    private static string buildToolCallsJson(ToolCallBuffer[] calls)
    {
        JSONValue[] items;
        foreach (call; calls)
        {
            JSONValue item;
            item["id"] = call.id.length > 0 ? call.id
                : "call_" ~ to!string(call.index);
            item["type"] = "function";
            JSONValue fn;
            fn["name"] = call.name;
            fn["arguments"] = call.arguments;
            item["function"] = fn;
            items ~= item;
        }
        return JSONValue(items).toString();
    }

    private static JSONValue toolDefinition(string name, string description,
        JSONValue properties, string[] required)
    {
        JSONValue parameters;
        parameters["type"] = "object";
        parameters["properties"] = properties;
        JSONValue requiredValue = JSONValue(string[].init);
        foreach (value; required)
            requiredValue.array ~= JSONValue(value);
        parameters["required"] = requiredValue;
        JSONValue functionValue;
        functionValue["name"] = name;
        functionValue["description"] = description;
        functionValue["parameters"] = parameters;
        JSONValue item;
        item["type"] = "function";
        item["function"] = functionValue;
        return item;
    }

    private static JSONValue[] toolDefinitions()
    {
        JSONValue[] result;
        JSONValue path;
        path["type"] = "string";
        path["description"] = "Path relative to the workspace.";
        JSONValue text;
        text["type"] = "string";
        text["description"] = "File contents to write.";
        JSONValue query;
        query["type"] = "string";
        query["description"] = "Text to search for.";
        JSONValue listProps;
        listProps["path"] = path;
        result ~= toolDefinition("list_files",
            "List files in the workspace.", listProps, []);
        JSONValue readProps;
        readProps["path"] = path;
        result ~= toolDefinition("read_file",
            "Read a workspace file.", readProps, ["path"]);
        JSONValue searchProps;
        searchProps["query"] = query;
        searchProps["path"] = path;
        result ~= toolDefinition("search_files",
            "Search workspace text files for a query.", searchProps,
            ["query"]);
        JSONValue writeProps;
        writeProps["path"] = path;
        writeProps["content"] = text;
        result ~= toolDefinition("write_file",
            "Write a workspace file, creating directories as needed.",
            writeProps, ["path", "content"]);
        JSONValue oldText;
        oldText["type"] = "string";
        oldText["description"] = "Exact existing text to replace.";
        JSONValue newText;
        newText["type"] = "string";
        newText["description"] = "Replacement text.";
        JSONValue replaceAll;
        replaceAll["type"] = "boolean";
        replaceAll["description"] =
            "Replace every occurrence instead of requiring a unique match.";
        JSONValue editProps;
        editProps["path"] = path;
        editProps["old_text"] = oldText;
        editProps["new_text"] = newText;
        editProps["replace_all"] = replaceAll;
        result ~= toolDefinition("edit_file",
            "Replace exact text inside a workspace file. Requires a unique match unless replace_all is true.",
            editProps, ["path", "old_text", "new_text"]);
        JSONValue commandProp;
        commandProp["type"] = "string";
        commandProp["description"] = "Shell command to run inside the workspace.";
        JSONValue timeoutProp;
        timeoutProp["type"] = "integer";
        timeoutProp["description"] = "Timeout in seconds (1-120, default 30).";
        JSONValue runProps;
        runProps["command"] = commandProp;
        runProps["timeout_seconds"] = timeoutProp;
        result ~= toolDefinition("run_command",
            "Run a shell command in the workspace and return its output. Requires the Commands toggle and user approval.",
            runProps, ["command"]);
        return result;
    }

    private string workspaceRoot()
    {
        const configured = _settings.workspace.strip;
        return configured.length > 0 ? configured : getcwd();
    }

    private static string safeWorkspacePath(string root, string relative)
    {
        if (relative.length == 0)
            relative = ".";
        if (isAbsolute(relative))
            return "";
        foreach (part; relative.split("/"))
            if (part == "..")
                return "";
        const base = buildNormalizedPath(absolutePath(root));
        const target = buildNormalizedPath(absolutePath(buildPath(base, relative)));
        const baseLower = base.toLower;
        const targetLower = target.toLower;
        if (targetLower != baseLower &&
            !targetLower.startsWith(baseLower ~ "\\") &&
            !targetLower.startsWith(baseLower ~ "/"))
            return "";
        return target;
    }

    private string executeTool(string name, string argumentsJson)
    {
        const root = workspaceRoot();
        if (_settings.workspace.strip.length > 0 && !exists(root))
            return "Workspace not found: " ~ root;
        JSONValue args;
        try
            args = parseJSON(argumentsJson.length > 0 ? argumentsJson : "{}");
        catch (Exception error)
            return "Tool argument error: " ~ error.msg;
        string field(string key)
        {
            if (args.type != JSONType.object)
                return "";
            if (auto value = key in args.object)
                if (value.type == JSONType.string)
                    return value.str;
            return "";
        }
        bool boolField(string key)
        {
            if (args.type != JSONType.object)
                return false;
            if (auto value = key in args.object)
                if (value.type == JSONType.true_ ||
                    value.type == JSONType.false_)
                    return value.boolean;
            return false;
        }
        int intField(string key, int fallback)
        {
            if (args.type != JSONType.object)
                return fallback;
            if (auto value = key in args.object)
                if (value.type == JSONType.integer)
                    return cast(int) value.integer;
            return fallback;
        }
        if (_settings.planOn &&
            (name == "write_file" || name == "edit_file" ||
             name == "run_command"))
            return "Plan mode is read-only; turn Plan off before editing files or running commands.";
        const requested = field("path");
        const path = safeWorkspacePath(root, requested);
        if (path.length == 0)
            return "Path rejected: must stay inside the workspace.";
        try
        {
            if (name == "list_files")
            {
                if (!exists(path))
                    return "Directory not found.";
                string[] files;
                foreach (entry; dirEntries(path, SpanMode.breadth))
                {
                    if (files.length >= 200)
                        break;
                    if (isDir(entry.name))
                        continue;
                    const relative = entry.name[buildNormalizedPath(root).length .. $]
                        .strip("/\\");
                    files ~= relative;
                }
                return files.length > 0 ? files.join("\n") : "No files.";
            }
            if (name == "read_file")
            {
                if (!exists(path))
                    return "File not found.";
                auto content = readText(path);
                if (content.length > 64000)
                    content = utf8Prefix(content, 64000) ~ "\n[truncated]";
                return content;
            }
            if (name == "search_files")
            {
                const query = field("query");
                if (query.length == 0)
                    return "Query is required.";
                const needle = query.toLower;
                string[] matches;
                foreach (entry; dirEntries(root, SpanMode.breadth))
                {
                    if (matches.length >= 100)
                        break;
                    if (isDir(entry.name) || entry.name.length == 0)
                        continue;
                    try
                    {
                        const content = readText(entry.name);
                        if (content.length > 1_000_000)
                            continue;
                        const relative = entry.name[buildNormalizedPath(root).length .. $]
                            .strip("/\\");
                        int lineNumber;
                        foreach (line; content.splitLines)
                        {
                            ++lineNumber;
                            if (line.toLower.indexOf(needle) >= 0)
                                matches ~= relative ~ ":" ~ to!string(lineNumber) ~
                                    ": " ~ line.strip;
                            if (matches.length >= 100)
                                break;
                        }
                    }
                    catch (Exception)
                    {
                    }
                }
                return matches.length > 0 ? matches.join("\n") : "No matches.";
            }
            if (name == "write_file")
            {
                if (!_settings.allowWrites)
                    return "Writes are disabled. Enable Writes in the header.";
                const content = field("content");
                const preview = (exists(path) ? "Overwrite " : "Create ") ~
                    requested ~ "\n\n" ~ (content.length > 800
                        ? utf8Prefix(content, 800) ~ "\n[truncated]" : content);
                if (!requestWriteApproval(preview))
                    return "Write denied by user.";
                const parent = dirName(path);
                if (parent.length > 0 && !exists(parent))
                    mkdirRecurse(parent);
                write(path, content);
                return "Wrote " ~ to!string(content.length) ~ " bytes to " ~
                    requested;
            }
            if (name == "edit_file")
            {
                if (!_settings.allowWrites)
                    return "Writes are disabled. Enable Writes in the header.";
                const oldText = field("old_text");
                const newText = field("new_text");
                if (oldText.length == 0)
                    return "old_text is required.";
                if (!exists(path) || isDir(path))
                    return "File not found.";
                auto content = readText(path);
                size_t count;
                ptrdiff_t position = content.indexOf(oldText);
                while (position >= 0)
                {
                    ++count;
                    position = content.indexOf(oldText,
                        cast(size_t) position + oldText.length);
                }
                if (count == 0)
                    return "old_text was not found in " ~ requested;
                const replaceAll = boolField("replace_all");
                if (count > 1 && !replaceAll)
                    return "old_text matched " ~ to!string(count) ~
                        " times; add more context or set replace_all.";
                const preview = "Edit " ~ requested ~ " (" ~ to!string(count) ~
                    (count == 1 ? " replacement)" : " replacements)") ~
                    "\n\n--- before\n" ~ truncatePreview(oldText) ~
                    "\n+++ after\n" ~ truncatePreview(newText);
                if (!requestWriteApproval(preview))
                    return "Edit denied by user.";
                if (replaceAll)
                    write(path, content.replace(oldText, newText));
                else
                {
                    const at = cast(size_t) content.indexOf(oldText);
                    write(path, content[0 .. at] ~ newText ~
                        content[at + oldText.length .. $]);
                }
                return "Edited " ~ requested ~ " (" ~ to!string(count) ~
                    (count == 1 ? " replacement)" : " replacements)");
            }
            if (name == "run_command")
            {
                if (!_settings.commandsOn)
                    return "Commands are disabled. Enable Commands in the header.";
                if (_settings.workspace.strip.length == 0)
                    return "Set a workspace before running commands.";
                const command = field("command").strip;
                if (command.length == 0)
                    return "command is required.";
                const timeoutSeconds = intField("timeout_seconds", 30);
                const rootPath = buildNormalizedPath(root);
                const preview = "Run command in " ~ rootPath ~ ":\n\n" ~
                    command;
                if (!requestWriteApproval(preview))
                    return "Command denied by user.";
                return runWorkspaceCommand(rootPath, command, timeoutSeconds,
                    _cancellation);
            }
        }
        catch (Exception error)
            return "Tool error: " ~ error.msg;
        return "Unknown tool: " ~ name;
    }

    private static string truncatePreview(string value, size_t limit = 400)
    {
        return value.length > limit
            ? value[0 .. limit] ~ "\n[truncated]" : value;
    }

    private static void removeIfExists(string path) nothrow
    {
        try
        {
            if (exists(path))
                remove(path);
        }
        catch (Exception)
        {
        }
    }

    private static string sanitizeCommandOutput(const(ubyte)[] bytes)
    {
        auto text = cast(string) bytes;
        try
        {
            validate(text);
            return text;
        }
        catch (Exception)
        {
            char[] cleaned;
            cleaned.reserve(text.length);
            foreach (char ch; text)
                cleaned ~= ((cast(ubyte) ch) < 0x80 ? ch : '?');
            return cast(string) cleaned;
        }
    }

    private static string runWorkspaceCommand(string root, string command,
        int timeoutSeconds, Cancellation cancellation)
    {
        if (timeoutSeconds <= 0)
            timeoutSeconds = 30;
        if (timeoutSeconds > 120)
            timeoutSeconds = 120;
        static uint sequence;
        const directory = dirName(defaultSettingsPath());
        if (!exists(directory))
            mkdirRecurse(directory);
        const stamp = to!string(Clock.currTime.stdTime) ~ "-" ~
            to!string(++sequence);
        const batchPath = buildPath(directory, "command-" ~ stamp ~ ".cmd");
        const outputPath = buildPath(directory, "command-" ~ stamp ~ ".out");
        scope (exit)
        {
            removeIfExists(batchPath);
            removeIfExists(outputPath);
        }
        const script = "@echo off\r\n(\r\n" ~ command ~
            "\r\n) < nul > \"" ~ outputPath ~ "\" 2>&1\r\n";
        write(batchPath, script);
        auto process = spawnProcess(["cmd.exe", "/d", "/c", batchPath], null,
            Config.suppressConsole, root);
        StopWatch watch;
        watch.start();
        bool finished;
        int exitCode;
        bool timedOut;
        bool canceled;
        while (true)
        {
            auto status = tryWait(process);
            if (status.terminated)
            {
                finished = true;
                exitCode = status.status;
                break;
            }
            if (cancellation !is null && cancellation.requested())
            {
                canceled = true;
                break;
            }
            if (watch.peek.total!"msecs" >=
                cast(long) timeoutSeconds * 1000)
            {
                timedOut = true;
                break;
            }
            Thread.sleep(50.msecs);
        }
        if (!finished)
        {
            try
            {
                spawnProcess(["taskkill", "/F", "/T", "/PID",
                    to!string(process.processID)], null,
                    Config.suppressConsole | Config.detached);
            }
            catch (Exception)
            {
            }
            try kill(process);
            catch (Exception) {}
            try tryWait(process);
            catch (Exception) {}
        }
        string output;
        try
        {
            if (exists(outputPath))
                output = sanitizeCommandOutput(
                    cast(const(ubyte)[]) read(outputPath));
        }
        catch (Exception error)
            output = "(could not read command output: " ~ error.msg ~ ")";
        output = output.strip;
        if (output.length > 8000)
            output = utf8Prefix(output, 6000) ~ "\n…[middle truncated]…\n" ~
                utf8Suffix(output, 1800);
        if (canceled)
            return "Command canceled.\n" ~ (output.length > 0 ? output : "");
        if (timedOut)
            return "Command timed out after " ~ to!string(timeoutSeconds) ~
                "s.\n" ~ (output.length > 0 ? output : "");
        return "Exit code: " ~ to!string(exitCode) ~ "\n" ~ output;
    }

    private static string toolTrace(string name, string argumentsJson,
        string result)
    {
        auto shown = result;
        if (shown.length > 1600)
            shown = utf8Prefix(shown, 1600) ~ "\n[truncated]";
        return "\n\n**Tool · " ~ name ~ "**\n\n```text\n" ~
            argumentsJson ~ "\n" ~ shown ~ "\n```\n";
    }

    private void runStream()
    {
        try
        {
            runStreamGuarded();
        }
        catch (Throwable error)
        {
            complete(SessionEventKind.failed, error.msg.length > 0
                ? error.msg : "Request failed");
        }
    }

    private void complete(SessionEventKind kind, string text)
    {
        synchronized (_mutex)
        {
            _events ~= SessionEvent(kind, text);
            _busy = false;
            _cancellation = null;
        }
    }

    private void runStreamGuarded()
    {
        enum int maxToolRounds = 12;
        bool canceled;
        string failure;
        bool hitStepLimit;
        for (int turn = 0; turn < maxToolRounds; ++turn)
        {
            ChatMessage[] history;
            LiteSettings settings;
            Cancellation cancellation;
            synchronized (_mutex)
            {
                history = _messages.dup;
                settings = _settings;
                cancellation = _cancellation;
            }
            if (cancellation !is null && cancellation.requested())
            {
                canceled = true;
                break;
            }

            JSONValue[] messages;
            foreach (message; history)
            {
                JSONValue item;
                item["role"] = message.role;
                if (message.content.length > 0 ||
                    message.role != "assistant")
                    item["content"] = message.content;
                if (message.toolCallId.length > 0)
                    item["tool_call_id"] = message.toolCallId;
                if (message.toolCallsJson.length > 0)
                    try
                        item["tool_calls"] = parseJSON(message.toolCallsJson);
                    catch (Exception)
                    {
                    }
                messages ~= item;
            }
            const modes = modeInstructions(settings);
            if (modes.length > 0)
            {
                JSONValue system;
                system["role"] = "system";
                system["content"] = modes;
                messages = [system] ~ messages;
            }
            JSONValue payload;
            payload["model"] = settings.model;
            payload["stream"] = true;
            payload["messages"] = messages;
            if (settings.toolsOn)
            {
                auto definitions = toolDefinitions();
                if (settings.planOn)
                {
                    JSONValue[] readOnly;
                    foreach (definition; definitions)
                    {
                        const functionValue = "function" in definition.object;
                        if (functionValue is null ||
                            functionValue.type != JSONType.object)
                            continue;
                        const nameValue = "name" in functionValue.object;
                        if (nameValue is null ||
                            nameValue.type != JSONType.string)
                            continue;
                        if (nameValue.str == "list_files" ||
                            nameValue.str == "read_file" ||
                            nameValue.str == "search_files")
                            readOnly ~= definition;
                    }
                    definitions = readOnly;
                }
                payload["tools"] = JSONValue(definitions);
            }

            string headers = "Content-Type: application/json\r\n"
                ~ "Accept: text/event-stream\r\n"
                ~ "User-Agent: AuroraOpenCodeLiteV2/0.1\r\n";
            if (settings.apiKey.length != 0)
                headers ~= "Authorization: Bearer " ~ settings.apiKey ~ "\r\n";
            if (settings.baseUrl.toLower.indexOf("opencode.ai") >= 0)
                headers ~= "x-opencode-session: " ~ _sessionId ~ "\r\n";
            const url = settings.baseUrl.stripRight("/") ~ "/chat/completions";

            string assistant;
            string reasoning;
            ToolCallBuffer[] toolCalls;
            int promptTokens;
            int completionTokens;
            int totalTokens;
            bool usageSeen;
            string streamError;
            const result = streamSse(url, headers, payload.toString(),
                (string data) {
                    const delta = parseDelta(data);
                    if (delta.error.length > 0)
                    {
                        if (streamError.length == 0)
                            streamError = delta.error;
                        return;
                    }
                    if (delta.hasUsage)
                    {
                        promptTokens = delta.promptTokens;
                        completionTokens = delta.completionTokens;
                        totalTokens = delta.totalTokens;
                        usageSeen = true;
                    }
                    if (delta.content.length > 0)
                    {
                        assistant ~= delta.content;
                        emit(SessionEventKind.delta, delta.content);
                    }
                    if (delta.reasoning.length > 0)
                    {
                        reasoning ~= delta.reasoning;
                        emit(SessionEventKind.reasoning, delta.reasoning);
                    }
                    foreach (call; delta.toolCalls)
                    {
                        if (call.type != JSONType.object)
                            continue;
                        int index;
                        if (auto value = "index" in call.object)
                            if (value.type == JSONType.integer)
                                index = cast(int) value.integer;
                        size_t slot;
                        while (slot < toolCalls.length &&
                            toolCalls[slot].index != index)
                            ++slot;
                        if (slot == toolCalls.length)
                            toolCalls ~= ToolCallBuffer(index, "", "", "");
                        if (auto value = "id" in call.object)
                            if (value.type == JSONType.string)
                                toolCalls[slot].id = value.str;
                        if (auto functionValue = "function" in call.object)
                            if (functionValue.type == JSONType.object)
                            {
                                if (auto value = "name" in functionValue.object)
                                    if (value.type == JSONType.string)
                                        toolCalls[slot].name = value.str;
                                if (auto value = "arguments" in functionValue.object)
                                    if (value.type == JSONType.string)
                                        toolCalls[slot].arguments ~= value.str;
                            }
                    }
                }, cancellation);

            if (result.canceled)
            {
                canceled = true;
                break;
            }
            if (result.error.length > 0)
            {
                failure = result.error;
                break;
            }
            if (streamError.length > 0)
            {
                failure = streamError;
                break;
            }
            if (usageSeen)
                synchronized (_mutex)
                {
                    _promptTokens = promptTokens;
                    _completionTokens = completionTokens;
                    _totalTokens = totalTokens;
                }

            const callsJson = buildToolCallsJson(toolCalls);
            synchronized (_mutex)
                _messages ~= ChatMessage("assistant", assistant, reasoning,
                    callsJson);
            if (toolCalls.length == 0)
                break;
            foreach (call; toolCalls)
            {
                if (cancellation !is null && cancellation.requested())
                {
                    canceled = true;
                    break;
                }
                if (call.name.length == 0)
                    continue;
                const output = executeTool(call.name, call.arguments);
                emit(SessionEventKind.tool,
                    toolTrace(call.name, call.arguments, output));
                synchronized (_mutex)
                    _messages ~= ChatMessage("tool", output, "", "",
                        call.id.length > 0 ? call.id
                            : "call_" ~ to!string(call.index));
            }
            if (canceled || (cancellation !is null &&
                cancellation.requested()))
            {
                canceled = true;
                break;
            }
            if (turn + 1 == maxToolRounds)
                hitStepLimit = true;
        }

        if (canceled)
            complete(SessionEventKind.done, "Stopped");
        else if (failure.length > 0)
            complete(SessionEventKind.failed, failure);
        else if (hitStepLimit)
            complete(SessionEventKind.done, "Step limit reached");
        else
            complete(SessionEventKind.done, "Complete");
    }
}
