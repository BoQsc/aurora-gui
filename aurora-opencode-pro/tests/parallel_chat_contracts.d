module parallel_chat_contracts;

// The agent gets more parallelism from the existing bounded read lanes by
// batching independent read-only calls in one response. Mutations stay ordered
// barriers, and read-only inspection must not split a read lane.

import auroraopencode.core : OpenCodeToolCall;
import auroraopencode.systemprompt : SystemPromptContext, renderSystemPrompt;
import auroraopencode.toolscheduler : parallelTool;
import std.string : indexOf;
import std.stdio : writeln;

private void require(bool condition, string message)
{
    if (!condition) throw new Exception(message);
}

int main()
{
    const prompt = renderSystemPrompt(SystemPromptContext.init);
    require(prompt.indexOf("Batch independent read-only tool calls in one response") >= 0,
        "the tool policy does not tell the agent to batch independent read-only calls");
    require(prompt.indexOf("run concurrently on bounded workers") >= 0,
        "the tool policy does not explain that consecutive read-only calls run concurrently");
    require(prompt.indexOf("do not depend on another call's result") >= 0,
        "the tool policy does not forbid batching dependent calls");
    require(prompt.indexOf("exclusive barriers") >= 0 &&
        prompt.indexOf("run in issue order") >= 0,
        "the tool policy does not preserve ordered mutation barriers");
    require(prompt.indexOf("keeps results in request order") >= 0,
        "the tool policy does not state the transcript ordering guarantee");

    foreach (name; ["read", "grep", "glob", "dshell", "view_image", "process",
        "checksum", "webfetch", "websearch", "youtube_transcript", "calculate", "environment",
        "screen", "task", "read_plan", "read_history", "tool_status"])
    {
        auto call = OpenCodeToolCall("probe-" ~ name, name, `{}`);
        require(parallelTool(call), "read-only tool is not classified parallel-safe: " ~ name);
    }
    foreach (name; ["write", "edit", "apply_patch", "remove", "run", "bash",
        "sync", "rebuild", "download", "update_plan", "update_subplan",
        "open", "computer"])
    {
        auto call = OpenCodeToolCall("probe-" ~ name, name, `{}`);
        require(!parallelTool(call), "mutating/exclusive tool is classified parallel-safe: " ~ name);
    }
    writeln("PASS parallel read lanes, ordered mutation barriers and prompt guidance are in place");
    return 0;
}