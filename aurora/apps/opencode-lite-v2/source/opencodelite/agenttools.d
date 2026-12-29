module opencodelite.agenttools;

import aurorahost.text_preview : previewText, utf8Prefix;
import opencodelite.attachments : attachFile;
import opencodelite.changes : ChangeSet, editChange, patchChange, writeChange;
import opencodelite.command : runWorkspaceCommand;
import opencodelite.context : ChatMessage, TurnContext, parsePlan, planText, recall;
import opencodelite.http : Cancellation;
import opencodelite.messages : Attachment, ToolActivity;
import opencodelite.settings : LiteSettings;
import opencodelite.web : requestWeb, webEnabled, webRequest;
import opencodelite.workspace : workspaceReady, workspacePath, readWorkspaceFile, scanWorkspace;
import std.conv : to;
import std.datetime.stopwatch : StopWatch;
import std.exception : enforce;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : indexOf, replace, startsWith, strip;

/// One policy for both advertising and executing tools. An unsolicited tool
/// call from a provider is subject to exactly the same permissions.
private string refusal(in LiteSettings settings, string name, bool ready)
{
    if (!settings.toolsOn) return "Tools are disabled.";
    if (name == "websearch" || name == "webfetch")
        return webEnabled() ? "" : "Web access is disabled.";
    if (name == "read_history" || name == "update_plan" || name == "read_plan") return "";
    const edit = name == "write_file" || name == "edit_file" || name == "apply_patch";
    const command = name == "run_command" || name == "verify";
    if ((edit || command) && settings.planOn)
        return "Plan mode is read-only; turn Plan off before editing files or running commands.";
    if (!ready) return settings.workspace.length ? "Workspace not found." : "Set a workspace first.";
    if (edit && !settings.allowWrites) return "Writes are disabled. Enable Writes to request edits.";
    if (command && !settings.commandsOn) return "Commands are disabled. Enable Commands to request a run.";
    return "";
}

JSONValue[] toolDefinitions(in LiteSettings settings)
{
    if (!settings.toolsOn) return null;
    const ready = workspaceReady(settings.workspace);
    JSONValue[] definitions;

    void define(string name, string description, string[] fields)
    {
        if (refusal(settings, name, ready).length) return;
        JSONValue fn, item, schema;
        auto properties = JSONValue((JSONValue[string]).init);
        string[] required;
        foreach (entry; fields)
        {
            const key = entry[0] == '?' ? entry[1 .. $] : entry;
            if (entry[0] != '?') required ~= key;
            JSONValue prop;
            prop["type"] = key == "replace_all" ? "boolean" :
                key == "timeout_seconds" || key == "start_line" || key == "line_count" ||
                key == "max_results" ? "integer" :
                key == "plan" ? "array" : "string";
            if (key == "path") prop["description"] = "Relative path inside the selected workspace.";
            if (key == "workdir") prop["description"] = "Working directory relative to the project root.";
            if (key == "include") prop["description"] = "File name pattern such as *.d or *test.py.";
            if (key == "role") prop["enum"] = JSONValue(["user", "assistant"]);
            if (key == "plan")
                prop["items"] = parseJSON(
                    "{\"type\":\"object\",\"properties\":{\"step\":{\"type\":\"string\"}," ~
                    "\"status\":{\"type\":\"string\",\"enum\":[\"pending\",\"in_progress\",\"completed\"]}}," ~
                    "\"required\":[\"step\",\"status\"]}");
            properties[key] = prop;
        }
        schema["type"] = "object";
        schema["properties"] = properties;
        schema["required"] = required;
        fn["name"] = name;
        fn["description"] = description;
        fn["parameters"] = schema;
        item["type"] = "function";
        item["function"] = fn;
        definitions ~= item;
    }

    define("list_files", "List files below an optional workspace folder.", ["?path", "?include"]);
    define("read_file", "Read a UTF-8 file. Optional 1-based start_line and line_count.",
        ["path", "?start_line", "?line_count"]);
    define("search_files", "Find literal text in a file or folder, with line numbers.",
        ["query", "?path", "?include"]);
    define("view_image", "Read a workspace image for visual inspection on a vision model.", ["path"]);
    define("websearch", "Request approval to search the public web via Exa. Never include private data.", ["query"]);
    define("webfetch", "Request approval to read one public HTTPS page via Exa. Never include private URLs.", ["url"]);
    define("read_history", "Recall earlier messages in this chat by text or author. Up to 16 results, newest first.",
        ["?query", "?role", "?max_results"]);
    define("read_plan", "Read the current checklist for this chat.", []);
    define("update_plan", "Set or update the complete checklist, keeping completed steps. Use one in_progress step at most.",
        ["plan"]);
    define("write_file", "Create or replace a UTF-8 file after review.", ["path", "content"]);
    define("edit_file", "Replace exact text after review. Use a unique match unless replace_all is true.",
        ["path", "old_text", "new_text", "?replace_all"]);
    define("apply_patch", "Apply reviewed text changes. Wrap in *** Begin Patch and *** End Patch. " ~
        "Use *** Update File: path then @@ hunks with space context, -old and +new lines. " ~
        "Use *** Add File: path and + lines for new files. No deletes or moves.", ["patch"]);
    define("run_command", "Request approval for a Windows cmd command in the workspace. Timeout 1-120 seconds.",
        ["command", "?workdir", "?timeout_seconds"]);
    define("verify", "Run a test or build via Windows cmd after approval. Report pass/fail from the actual exit code.",
        ["command", "?workdir", "?timeout_seconds"]);
    return definitions;
}

struct ToolResult
{
    ToolActivity activity;
    string output;
    Attachment image;
    ChangeSet change;
    bool planChanged;
}

ToolResult executeTool(string name, string arguments, in LiteSettings settings,
    ref TurnContext context, in ChatMessage[] history, Cancellation cancellation,
    scope void delegate(string) progress, scope bool delegate(string) approve,
    in Attachment[] supplied = null, scope void delegate(string) outputLine = null)
{
    ToolResult result;
    result.activity.name = name;
    result.activity.label = name;
    StopWatch timer;
    timer.start();
    try
    {
        const denied = refusal(settings, name, workspaceReady(settings.workspace));
        enforce(!denied.length, denied);
        auto args = parseJSON(arguments.length ? arguments : "{}");
        enforce(args.type == JSONType.object, "Expected a JSON object.");
        string field(string key, bool required = false)
        {
            if (auto value = key in args.object)
                if (value.type == JSONType.string)
                {
                    enforce(value.str.indexOf('\0') < 0, "Invalid " ~ key);
                    return value.str;
                }
            enforce(!required, "Missing " ~ key);
            return "";
        }
        int number(string key, int fallback = 0)
        {
            if (auto value = key in args.object)
                if (value.type == JSONType.integer && value.integer >= 0 && value.integer <= int.max)
                    return cast(int) value.integer;
            return fallback;
        }
        const relative = field("path");
        const command = field("command").replace("\r\n", "\n").strip;
        const label = name == "read_file" ? "Read " ~ relative :
            name == "websearch" ? "Search web · " ~ field("query") :
            name == "webfetch" ? "Read page · " ~ field("url") :
            name == "search_files" ? "Search · " ~ field("query") :
            name == "list_files" ? "List files " ~ relative :
            name == "view_image" ? "View " ~ relative :
            name == "update_plan" ? "Update plan" : name == "read_plan" ? "Read plan" :
            name == "read_history" ? "Recall " ~ field("query") :
            name == "run_command" ? "Run · " ~ command : name == "verify" ? "Verify · " ~ command :
            name == "apply_patch" ? "Review patch" :
            name == "write_file" ? "Write " ~ relative : "Edit " ~ relative;
        result.activity.label = previewText(label.strip.replace("\n", " "), 120);
        progress(result.activity.label);
        const root = settings.workspace;
        enforce(!cancellation.requested, "Stopped");
        switch (name)
        {
            case "websearch":
            case "webfetch":
                const fetch = name == "webfetch";
                const input = field(fetch ? "url" : "query", true);
                const web = webRequest(fetch, input);
                result.activity.detail = input;
                enforce(approve(web.preview) && !cancellation.requested, "Web request denied by user.");
                result.output = requestWeb(web, cancellation);
                break;
            case "list_files":
            case "search_files":
                result.output = scanWorkspace(root, workspacePath(root, relative), field("query"),
                    name == "search_files", () => cancellation.requested(), field("include"));
                break;
            case "read_file":
                result.output = readWorkspaceFile(workspacePath(root, relative),
                    number("start_line"), number("line_count"));
                break;
            case "view_image":
                result.image = attachFile(workspacePath(root, relative), supplied, true);
                result.output = "Image attached: " ~ relative;
                break;
            case "read_history":
                result.output = recall(history, field("query"), field("role"), number("max_results", 8));
                break;
            case "read_plan":
                result.output = context.plan.length ? planText(context.plan) : "No plan yet.";
                break;
            case "update_plan":
                context.plan = parsePlan(args);
                result.planChanged = true;
                result.output = planText(context.plan);
                break;
            case "write_file":
            case "edit_file":
            case "apply_patch":
                const all = "replace_all" in args.object;
                auto change = name == "write_file" ? writeChange(root, relative, field("content", true)) :
                    name == "edit_file" ? editChange(root, relative, field("old_text", true),
                        field("new_text", true), all && all.type == JSONType.true_) :
                    patchChange(root, field("patch", true));
                result.activity.detail = change.preview;
                result.activity.label = change.summary;
                enforce(approve(change.review()) && !cancellation.requested,
                    name == "write_file" ? "Write denied by user." :
                    name == "edit_file" ? "Edit denied by user." : "Patch denied by user.");
                change.commit();
                result.change = change;
                result.output = name == "write_file" ?
                    "Wrote " ~ to!string(change.files[0].after.length) ~ " bytes to " ~ relative :
                    name == "edit_file" ? "Edited " ~ change.summary[5 .. $] :
                    "Applied " ~ change.summary;
                break;
            case "run_command":
            case "verify":
                enforce(command.length && command.length <= 16000, "Supply a command of at most 16 KB.");
                foreach (dchar ch; command)
                    enforce((ch >= 32 || ch == '\n' || ch == '\t') && ch != 127 &&
                        !(ch >= 0x202a && ch <= 0x202e) && !(ch >= 0x2066 && ch <= 0x2069),
                        "Remove hidden control characters from the command before review.");
                const directory = field("workdir");
                const working = workspacePath(root, directory);
                enforce(workspaceReady(working), "Working directory not found.");
                result.activity.detail = directory.length ? "In " ~ directory ~ "\n" ~ command : command;
                const requested = number("timeout_seconds", 30);
                const timeout = requested == 0 ? 30 : requested > 120 ? 120 : requested;
                const title = name == "verify" ? "Verify in " : "Run command in ";
                enforce(approve(title ~ working ~ "\nWindows cmd · " ~ to!string(timeout) ~
                    "s limit · Runs as you, with access outside this folder.\n\n" ~ command) &&
                    !cancellation.requested,
                    "Command denied by user.");
                progress(result.activity.label);
                // Recheck after review in case the chosen directory became a junction.
                result.output = runWorkspaceCommand(workspacePath(root, directory),
                    command, timeout, cancellation, outputLine);
                result.activity.failed = !result.output.startsWith("Exit code: 0\n");
                if (name == "verify")
                    result.output = (result.activity.failed ? "Verification failed\n" :
                        "Verification passed\n") ~ result.output;
                break;
            default:
                throw new Exception("Unknown tool: " ~ name);
        }
    }
    catch (Exception error)
    {
        result.output = "Tool error: " ~ error.msg;
        result.activity.failed = true;
    }
    result.activity.elapsedMs = cast(int) timer.peek.total!"msecs";
    if (result.activity.detail.length > 8000)
        result.activity.detail = utf8Prefix(result.activity.detail, 8000) ~ "\n[preview shortened]";
    result.activity.result = result.output.length > 4000 ?
        utf8Prefix(result.output, 4000) ~ "\n[preview shortened]" : result.output;
    return result;
}
