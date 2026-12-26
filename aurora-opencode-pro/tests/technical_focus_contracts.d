module technical_focus_contracts;

// Regression for the conversation failure: the general technical picture must
// drive the reply, not narrow wording, user-driven step-by-step prompting, or a
// meta-essay about the assistant's own process.

import auroraopencode.core : ChatMessage, ChatSession;
import auroraopencode.contextpolicy : durableTaskPrompt;
import auroraopencode.systemprompt : SystemPromptContext, renderSystemPrompt;
import std.string : indexOf;
import std.stdio : writeln;

private void require(bool condition, string message)
{
    if (!condition) throw new Exception(message);
}

int main()
{
    SystemPromptContext ctx;
    ctx.platformName = "win32";
    const prompt = renderSystemPrompt(ctx);

    require(prompt.indexOf("# General technical focus") >= 0,
        "the general technical focus section is missing");
    require(prompt.indexOf("User respect") < 0,
        "the user-centric section is still in the prompt");
    require(prompt.indexOf(
        "Make the general technical focus the main driver of the conversation") >= 0,
        "the prompt must make general technical focus the conversation driver");
    require(prompt.indexOf(
        "The user's message selects the subject; the technical picture drives the analysis.") >= 0,
        "the prompt must distinguish the user's subject from the technical driver");
    require(prompt.indexOf("Bring the whole relevant picture to the question") >= 0,
        "the prompt must require the whole relevant technical picture");
    require(prompt.indexOf("Carry the analysis through its necessary consequences") >= 0,
        "the prompt must carry analysis through to its necessary consequences");
    require(prompt.indexOf("Do not make the user the driver of each step") >= 0,
        "the prompt must forbid making the user drive each step");
    require(prompt.indexOf("ask only for facts that are genuinely user-owned") >= 0,
        "the prompt must limit user input to genuinely user-owned facts");
    require(prompt.indexOf(
        "without turning the reply into flattery, emotional labor, or an academic debate") >= 0,
        "the prompt must keep the technical focus without pandering or debating");
    require(prompt.indexOf("When evidence contradicts your prior answer, own the correction plainly") >= 0,
        "the prompt must require plainly owning a contradicted answer");
    require(prompt.indexOf("Prefer the smallest complete answer that preserves the general technical picture") >= 0,
        "the prompt must keep replies complete without filler");
    require(prompt.indexOf("Stop when the question and its necessary consequence are answered.") >= 0,
        "the prompt must stop once the question and its consequence are answered");

    const loop = prompt.indexOf("# Execution loop");
    const section = prompt.indexOf("# General technical focus");
    require(loop >= 0 && loop < section && section < prompt.indexOf("# Tools"),
        "general technical focus must follow the core loop and precede tool policy");

    ChatSession clarify;
    clarify.objective = "explain the failure";
    clarify.contract.id = "clarify";
    clarify.contract.intent = "analysis";
    ChatMessage explanation;
    explanation.id = "m0";
    explanation.role = "user";
    explanation.content = "Explain why it stopped; do not edit anything.";
    clarify.messages ~= explanation;
    clarify.activeLeafId = explanation.id;
    const state = durableTaskPrompt(clarify, true);
    require(state.indexOf("asks for an explanation") >= 0,
        "a normal explicit explanation request lost its explanation directive");
    require(state.indexOf("with the general technical picture in view") >= 0 &&
        state.indexOf("own the mistake briefly") >= 0 &&
        state.indexOf("instead of analyzing your process") >= 0,
        "the explanation directive still invites narrow or meta-answer behavior");

    writeln("PASS general technical focus and direct explanation guidance are active");
    return 0;
}