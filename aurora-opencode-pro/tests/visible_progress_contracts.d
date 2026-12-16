module visible_progress_contracts;

// Regression: the agent must write visible progress text during tool work,
// not only hidden reasoning and tool calls.

import auroraopencode.systemprompt : promptVerbosityDirective,
    renderSystemPrompt, SystemPromptContext;
import std.string : indexOf;
import std.stdio : writeln;

private void require(bool condition, string message)
{
    if (!condition) throw new Exception(message);
}

int main()
{
    const prompt = renderSystemPrompt(SystemPromptContext.init);
    require(prompt.indexOf("# Conversation") >= 0,
        "the conversation guidance section is missing");
    require(prompt.indexOf("visible progress updates") >= 0 &&
        prompt.indexOf("normal reply content") >= 0 &&
        prompt.indexOf("not only in private reasoning") >= 0,
        "the prompt must require visible progress text outside hidden reasoning");
    require(prompt.indexOf("Before or with tool-call responses") >= 0 &&
        prompt.indexOf("user-facing reply") >= 0,
        "the prompt must attach visible text to tool-call rounds");
    require(prompt.indexOf("only hidden thinking and tool calls") >= 0,
        "the prompt must rule out reasoning-only tool loops");
    require(prompt.indexOf("do not narrate every individual tool") >= 0,
        "the prompt must keep progress updates concise");

    const concise = promptVerbosityDirective("concise");
    require(concise.indexOf("visible sentence") >= 0 &&
        concise.indexOf("tool-call response") >= 0,
        "concise mode must keep progress updates visible and attached to tools");

    writeln("PASS visible progress updates are required with tool-call rounds");
    return 0;
}