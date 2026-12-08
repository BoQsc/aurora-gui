module simple_request_completion_contracts;

import auroraopencode.core;
import auroraopencode.requestintent;
import auroraopencode.taskflow;
import auroraopencode.taskpolicy : requiredEvidence;
import auroraopencode.executioncontrol : executionState;
import auroraopencode.turnpolicy : TurnPolicy, TurnAction, decideTurn;
import auroraopencode.goalmode : goalIsAnswerTurn;
import auroraopencode.requestpolicy : RequestPolicy, prepareAgentRequest;
import std.conv : to;
import std.process : environment;
import std.stdio : writeln;

void add(ref ChatSession s, string role, string content, string tool = "", bool internal = false)
{
    ChatMessage m; m.id = "m" ~ to!string(s.messages.length); m.parentId = s.activeLeafId;
    m.role = role; m.content = content; m.internal = internal; m.toolName = tool;
    if (tool.length) { m.toolCallId = m.id ~ "-call"; m.toolArgs = `{"filePath":"README.md"}`; }
    s.messages ~= m; s.activeLeafId = m.id;
    if (role == "user" && !internal) acceptTaskRequest(s, content, m.id);
}

TurnPolicy policy() { TurnPolicy p; p.toolsEnabled = true; return p; }

int main()
{
    environment["AURORA_STRICT_PLAN"] = "0";
    const replies = [
        "Say hello.", "Tell me a joke.", "Reply with OK.",
        "Respond with exactly one word.", "Return a JSON object with a name field.",
        "Output only CSV with a name column.", "Repeat the word blue.", "Echo hello.",
        "Write a haiku about rain.", "Create a short greeting for a friend.",
        "Make a Markdown table comparing apples and pears.", "Generate three title ideas.",
        "Compose a short thank-you note.", "Draft a polite reply in this chat.",
        "Give me a synonym for fast.", "Suggest a name for a pet.",
        "Translate \"Hello\" into French.", "Paraphrase this sentence: The sky is blue.",
        "Rewrite this sentence more clearly: We made a thing.",
        "Shorten this paragraph: The quick brown fox jumps over the lazy dog.",
        "Capitalize \"hello\".", "Uppercase the word blue.",
        "Format this JSON: {\"name\":\"sample\"}.",
        "Sort these words alphabetically: pear, apple.",
        "Convert this JSON to YAML: {\"name\":\"sample\"}.",
        "Write a Python function in the reply that reverses a string.",
        "Generate a SQL query as an example in chat.",
        "Explain what a hash is.", "What is the capital of France?",
        "Reply with exactly: delete the cache.",
        "Rewrite this sentence: Delete the file.",
        "Summarize these instructions: Run the tests and commit the changes.",
        "Say \"fix the parser\" and \"delete the cache\".",
        "Translate the following text into French:\nFix the parser. Delete the file.",
        "Explain this command: git commit -m fix.",
        "Give a Markdown example:\n```sh\nrm cache.txt\ngit commit -am fix\n```",
        "Tell me what \"it is still broken\" means.",
        "Compose a story where the character says \"continue\".",
        "Write \"hello\".", "Write a Python function that reverses a string.",
        "Make a table about database concepts.", "Create a greeting for the app.",
        "Summarize the following text:\nRun the tests.\n\nDelete the file.",
        "Translate the following text:\nThen delete the file.",
        "Define polymorphism.", "Spell banana.", "Name three animals.", "Brainstorm titles.",
        "Distill this sentence.", "Reflect on code quality.",
        "Florbulate a paragraph about rain.",
        "Tell me what “it is still broken” means.", "Say ‘do not edit’.",
        "Write a limerick.", "Create a mnemonic.", "Compose a villanelle.",
        "Generate a metaphor.", "Make a riddle.", "Write a Python script in the reply.",
        "Only explain a hash.", "Explain why it is still broken; do not fix anything.",
    ];
    const lookups = [
        "List the Desktop files.", "Tell me what is in README.md.",
        "Summarize README.md.", "Describe the contents of config.json.",
        "Display the directory contents.", "Print the current branch name.",
        "Read the log and give a summary.", "Show the running processes.",
        "Explain the code in parser.py.", "Translate README.md into French in the reply.",
        "Write a summary of README.md.", "Summarize config.toml.", "Describe /proc/version.",
        "Summarize app.properties.", "Summarize LICENSE.", "Describe Makefile.",
        "Summarize the release status notes.",
        `Summarize C:\project\notes.txt.`, "Summarize https://example.com/notes.",
        "Quote README.md.", "Identify the active workspace.",
        "Read README.md without changing files. Return only JSON keys actual, repair, save.",
    ];
    const actions = [
        "Write the parser implementation in parser.py.", "Create a new project.",
        "Generate a README.md file.", "Rewrite parser.py to support quoted fields.",
        "Sort items.txt in place.", "Format source/main.d in place.",
        "Convert input.json to an output.yaml file.",
        "Write a haiku and save it to poem.txt.",
        "Tell me what is wrong and fix the parser.",
        "Explain the approach, then implement it.",
        "Summarize README.md and update the installation section.",
        "Reply with OK, then run the tests.",
        "Generate an example query and execute it against the database.",
        "Hide the empty categories.", "Reorganize the settings panel.",
        "Run the existing test suite.", "Open the app and check its response.",
        "Commit and push the change.", "Return to the main menu.",
        "Print report.pdf on the printer.",
        "Translate the sentence and save it to translation.txt.",
        "Translate README.md into translation.md.", "Write seven Markdown documents.",
        "Summarize this text: Example.\n\nThen fix parser.py and verify it.",
        "Fix parser.py handling the strings \"do not edit\" and \"pause for now\".",
        `Write a summary to C:\project\summary.txt.`,
        `Translate C:\project\notes.txt into C:\project\translation.txt.`,
        "Florbulate parser.py.", "Frob it.", "Let's ensure stable 60 fps.",
        "Create a backup archive.", "Make the font larger.", "Generate an image.",
        "Write the test suite.", "Create a website.", "Make it smaller.",
        "Deliver every requested outcome.", "Make everything work.", "Make sure the behavior holds.",
    ];
    size_t failed;
    foreach (lookup; [false, true]) foreach (text; lookup ? lookups : replies)
    {
        ChatSession s; add(s, "user", text);
        add(s, "assistant", "Provider attempt failed: HTTP 503"); s.messages[$-1].failed = true;
        add(s, "tool", "Temporary filesystem helper startup failure", "read"); s.messages[$-1].failed = true;
        if (lookup) add(s, "tool", "Observed requested source contents", "read");
        add(s, "assistant", "Here is the requested response.");
        const decision = decideTurn(s, policy());
        const state = executionState(s);
        const okay = decision.action == TurnAction.settle && decision.turnStatus == "completed" &&
            !decision.guidance.length && !state.actionMissing && !requiredEvidence(s).length &&
            !artifactChangeRequested(text) && goalIsAnswerTurn(text);
        if (!okay)
        {
            ++failed;
            writeln("FAIL reply/lookup: ", text, " | intent=", requestIntent(text),
                " actionMissing=", state.actionMissing, " required=", requiredEvidence(s),
                " decision=", decision.action);
        }
        else
        {
            // A saved bad header must not keep demanding action after the
            // classifier is fixed; retain every message and the original scope.
            s.contract.id = s.contract.startMessageId = s.messages[0].id;
            s.contract.requestedOutcome = s.objective = text;
            s.contract.intent = s.contract.currentIntent = "implementation";
            const history = s.messages.dup;
            assert(initializeLegacyTask(s), text);
            assert(s.messages == history && !executionState(s).actionMissing && !requiredEvidence(s).length, text);
            assert(!initializeLegacyTask(s), "Restoration is not idempotent");
            s.goal = text; s.goalStatus = "active";
            const completedGoal = decideTurn(s, policy());
            assert(completedGoal.action == TurnAction.settle && completedGoal.settleGoal == "completed", text);
        }
        // A separate action must survive every response frame, including
        // source-material colons and code fences.
        const mixed = text ~ "\n\nThen fix parser.py and verify its behavior.";
        ChatSession action; add(action, "user", mixed);
        add(action, "tool", "Inspected source", "read");
        add(action, "assistant", "Only the requested response is ready.");
        assert(artifactChangeRequested(mixed) && !goalIsAnswerTurn(mixed), mixed);
        // An ordinary prose-only turn settles with its unfinished work kept for
        // Continue. An active goal is the case that continues automatically;
        // either way the action half of the mixed request must survive.
        action.goal = mixed; action.goalStatus = "active";
        assert(decideTurn(action, policy()).action == TurnAction.request,
            "a mixed reply/action goal settled instead of continuing: " ~ mixed);
        if (lookup)
        {
            // A lookup after a completed edit must keep its tools. A response
            // verb does not prove that the new source has already been read.
            ChatSession prior; add(prior, "user", "Fix parser.py.");
            add(prior, "tool", "Patched source", "edit");
            prior.verificationStatus = "passed"; prior.taskStatus = "completed";
            add(prior, "user", text);
            RequestPolicy rp; rp.toolsEnabled = true;
            OpenCodeToolDef read; read.name = "read"; read.parametersJson = "{}";
            rp.availableTools = [read];
            assert(prepareAgentRequest(prior, rp).tools.length == 1,
                "A fresh source lookup lost its tools: " ~ text);
        }
    }
    foreach (text; actions)
    {
        ChatSession s; add(s, "user", text);
        add(s, "tool", "Only source was inspected", "read");
        add(s, "assistant", "The work is complete.");
        const decision = decideTurn(s, policy());
        // The current policy delivers the reply and keeps the action open for
        // Continue; it must not treat the action as answered prose.
        if (decision.action != TurnAction.settle || goalIsAnswerTurn(text) ||
            (!executionState(s).actionMissing && !requiredEvidence(s).length))
        {
            ++failed;
            writeln("FAIL action: ", text, " | intent=", requestIntent(text));
        }
    }
    // Actual artifact effects cannot inherit a reply's verification exemption.
    ChatSession changed; add(changed, "user", "Write a haiku.");
    add(changed, "tool", "Changed an artifact", "edit");
    changed.messages[$-1].workspaceChanged = true;
    add(changed, "assistant", "Here is the reply.");
    foreach (status; ["not_required", "required", "failed"])
    {
        changed.verificationStatus = status;
        const decision = decideTurn(changed, policy());
        assert(requiredEvidence(changed) == ["tests"] &&
            decision.action == TurnAction.settle &&
            (status == "not_required" || decision.taskStatus == "verifying"),
            "A reply classification waived verification of an actual edit");
        assert(changed.verificationStatus == status);
    }
    changed.verificationStatus = "passed";
    assert(decideTurn(changed, policy()).action == TurnAction.settle);
    // A diagnostic check may create outputs while observing a genuine failure;
    // that receipt is not an implementation edit or authorization to repair it.
    ChatSession diagnostic; add(diagnostic, "user", "Analyze the failure; do not edit files.");
    add(diagnostic, "tool", "The existing test fails", "run");
    diagnostic.messages[$-1].failed = true;
    diagnostic.messages[$-1].verificationCheck = "verify:tests";
    diagnostic.messages[$-1].workspaceChanged = true;
    diagnostic.verificationStatus = "failed";
    add(diagnostic, "assistant", "The reproducer fails; no repair was requested.");
    assert(decideTurn(diagnostic, policy()).action == TurnAction.settle && diagnostic.verificationStatus == "failed");
    writeln("PASS actual edits retain verification; diagnostic failures remain observations");
    writeln("CORPUS replies=", replies.length, " lookups=", lookups.length,
        " actions=", actions.length, " failures=", failed);
    assert(failed == 0, "Simple requests still loop or real actions lost their evidence requirements");
    return 0;
}
