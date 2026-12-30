module auroraopencode.composersuggestion;

// ===========================================================================
// Composer suggestion: one dimmed line inside an empty message box guessing
// what the user might send next, accepted with Tab. The instruction, the
// context clipping and the reply cleaning are pure and GUI-free so they can be
// unit-tested directly; the request itself lives in appui.d next to the
// quick-title rewrite.
// ===========================================================================

import std.string : indexOf, splitLines, strip, toLower;

/// The instruction sent alongside the compact context brief. The brief is
/// written by appui.d: the project folder, goal/plan state, recent tool
/// activity and the tail of the conversation. Tool activity matters because an
/// assistant reply that only says "fixed it" cannot ground a useful guess on
/// its own.
public string composerSuggestionInstruction()
{
    return "You suggest what the user might send next in a chat with a " ~
        "coding assistant. The next message is a brief with the project folder, " ~
        "any goal or open plan steps, recent tool activity, and the tail of the " ~
        "conversation.\n\n" ~
        "Reply with exactly one message the user could plausibly send next: at " ~
        "most 16 words, in the user's own voice, as a direct instruction or " ~
        "question.\n\n" ~
        "Ground it in specifics from the brief: name the file, function, error, " ~
        "option, or remaining step it refers to. If the assistant asked a " ~
        "question or offered choices, answer it or pick one. If the assistant " ~
        "left something unfinished or noted a problem, address that exact thing. " ~
        "Do not repeat a request the user already sent. Do not suggest running " ~
        "tests, checking the build, or verifying the work unless the assistant " ~
        "explicitly asked for it. No quotes, no label, no explanation. Output " ~
        "only the message.";
}

/// The nearest UTF-8 leading byte at or before `index`, so a slice ending there
/// does not split a multibyte character.
private size_t utf8End(string text, size_t index)
{
    if (index >= text.length) return text.length;
    while (index > 0 && (text[index] & 0xC0) == 0x80) --index;
    return index;
}

/// The nearest UTF-8 leading byte at or after `index`, so a slice starting
/// there does not split a multibyte character.
private size_t utf8Start(string text, size_t index)
{
    while (index < text.length && (text[index] & 0xC0) == 0x80) ++index;
    return index;
}

/// Clip text to `limit` characters while keeping both the beginning and the
/// end. The start names the subject; the end carries the conclusion, question
/// or remaining step a useful next message should follow from.
public string clipSuggestionText(string text, size_t limit)
{
    if (text.length <= limit) return text;
    if (limit < 32) return text[0 .. utf8End(text, limit)].strip;
    const head = limit / 3;
    const tail = limit - head - 6;
    return text[0 .. utf8End(text, head)].strip ~ "\n...\n" ~
        text[utf8Start(text, text.length - tail) .. $].strip;
}

/// Whether a tool result carries a short outcome worth showing in the brief.
/// Commands always do; other tools only when the output looks like a failure,
/// so ordinary file contents do not drown out the conversation.
private bool toolResultWanted(string toolName, string result)
{
    switch (toolName)
    {
        case "run":
        case "bash":
        case "process":
            return true;
        default:
            break;
    }
    if (result.length == 0) return false;
    const head = result.length > 240 ? result[0 .. 240] : result;
    const lower = head.toLower;
    return lower.indexOf("error") >= 0 || lower.indexOf("failed") >= 0 ||
        lower.indexOf("exception") >= 0 || lower.indexOf("exit code") >= 0;
}

/// The first meaningful line of a tool result, or "" when the result is
/// ordinary success output. Kept short so one chatty command cannot consume the
/// whole activity budget.
private string toolResultSummary(string toolName, string result)
{
    if (result.length == 0 || !toolResultWanted(toolName, result)) return "";
    foreach (line; splitLines(result))
    {
        auto text = line.strip;
        if (text.length == 0) continue;
        const lower = text.toLower;
        if (lower == "success" || lower.indexOf("exit code: 0") == 0 ||
            lower.indexOf("exit code 0") == 0)
            return "";
        if (text.length > 120) text = text[0 .. utf8End(text, 120)].strip;
        return text;
    }
    return "";
}

/// One compact line for the recent-work brief: which tool touched what and, for
/// commands or failures, the first meaningful line of its output. `detail` is
/// the human subtitle the transcript shows (a command, file name or pattern),
/// so the brief names the same thing the user sees in the chat.
public string toolActivityLine(string toolName, string detail,
    string result = "")
{
    if (toolName.length == 0) return "";
    string verb;
    switch (toolName)
    {
        case "read": verb = "read"; break;
        case "edit":
        case "write":
        case "apply_patch": verb = "edited"; break;
        case "remove": verb = "removed"; break;
        case "copy": verb = "copied"; break;
        case "move": verb = "moved"; break;
        case "rename": verb = "renamed"; break;
        case "create_folder": verb = "created"; break;
        case "run":
        case "bash": verb = "ran"; break;
        case "dshell": verb = "inspected"; break;
        case "process": verb = "checked process"; break;
        case "grep":
        case "glob": verb = "searched for"; break;
        case "webfetch": verb = "fetched"; break;
        case "websearch": verb = "searched the web for"; break;
        case "youtube_transcript": verb = "fetched the transcript of"; break;
        case "youtube_download": verb = "downloaded the video"; break;
        case "computer": verb = "used the computer"; break;
        case "update_plan":
        case "update_subplan": verb = "updated the plan"; break;
        case "download": verb = "downloaded"; break;
        case "checksum": verb = "checksummed"; break;
        case "open": verb = "opened"; break;
        default: verb = "used"; break;
    }
    auto line = verb ~ (detail.length > 0 ? " " ~ detail : "");
    const summary = toolResultSummary(toolName, result);
    if (summary.length > 0) line ~= " -> " ~ summary;
    return line.length > 180 ? line[0 .. utf8End(line, 180)] : line;
}

/// A comparison key for "did the user already send this?": lower case, runs of
/// whitespace collapsed, trailing sentence punctuation removed.
private string normalizedMessage(string value)
{
    string result;
    bool space;
    foreach (ch; value.toLower)
    {
        if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r')
        {
            space = result.length > 0;
            continue;
        }
        if (space)
        {
            result ~= ' ';
            space = false;
        }
        result ~= ch;
    }
    while (result.length > 0 && (result[$ - 1] == '.' || result[$ - 1] == '!' ||
        result[$ - 1] == '?'))
        result = result[0 .. $ - 1];
    return result;
}

/// Whether Tab in an empty composer may ask for a suggestion. A request that is
/// already running owns the key (pressing Tab again just consumes it), while an
/// idle composer needs the feature on and some conversation to read.
public bool composerSuggestionCanRequest(bool enabled, bool generating,
    bool busy, bool hasContext)
{
    if (generating) return true;
    return enabled && !busy && hasContext;
}

/// Whether the tiny "suggest" button beside Send may be clicked right now: the
/// feature is on, the box is empty so a guess has somewhere to appear, no turn
/// is running, and no guess is already being generated. `hasContext` is the
/// cheap "some conversation can be read" test; the exact excerpt is built only
/// when the button is actually clicked.
public bool composerSuggestionTriggerReady(bool enabled, bool generating,
    bool busy, bool hasContext, bool composerEmpty)
{
    if (!composerEmpty || generating) return false;
    return composerSuggestionCanRequest(enabled, generating, busy, hasContext);
}

/// Trim list bullets, blockquote markers and wrapping quotes from one line.
private string undecorate(string value)
{
    auto text = value.strip;
    while (text.length > 0)
    {
        if (text[0] == '-' || text[0] == '*' || text[0] == '>')
        {
            text = text[1 .. $].strip;
            continue;
        }
        break;
    }
    while (text.length >= 2 &&
        ((text[0] == '"' && text[$ - 1] == '"') ||
         (text[0] == '\'' && text[$ - 1] == '\'') ||
         (text[0] == '`' && text[$ - 1] == '`')))
        text = text[1 .. $ - 1].strip;
    return text;
}

/// Drop an explicit label such as "Suggestion: open the file".
private string withoutLabel(string value)
{
    const colon = value.indexOf(':');
    if (colon <= 0 || colon >= 24) return value;
    const label = value[0 .. colon].strip.toLower;
    if (label != "suggestion" && label != "next message" && label != "user" &&
        label != "user message")
        return value;
    return undecorate(value[colon + 1 .. $]);
}

/// Accept the model's reply as one composer suggestion line. Fenced code,
/// labels, lines that merely repeat a message in `alreadyAsked`, and anything
/// after the first usable line are dropped; an empty or unusable reply yields
/// "" so nothing is shown.
public string cleanComposerSuggestion(string raw, size_t maxChars = 160,
    const(string)[] alreadyAsked = null)
{
    if (raw.strip.length == 0) return "";
    foreach (line; splitLines(raw))
    {
        auto text = line.strip;
        if (text.length == 0) continue;
        // Check fences before decoration stripping: a bare closing fence would
        // otherwise be reduced to one stray backtick and offered as a message.
        bool fence = text[0] == '`';
        foreach (ch; text) if (ch != '`' && !(ch == ' ' || ch == '\t'))
        {
            fence = false;
            break;
        }
        if (fence) continue;
        if (text.length >= 3 && text[0 .. 3] == "```") continue;
        text = withoutLabel(undecorate(text));
        if (text.length == 0) continue;
        // The model ignored the instruction and answered with JSON.
        if (text[0] == '{' || text[0] == '[') continue;
        if (text.length > maxChars) text = text[0 .. maxChars];
        text = undecorate(text);
        if (text.length == 0) continue;
        const key = normalizedMessage(text);
        bool repeated;
        foreach (prior; alreadyAsked)
            if (normalizedMessage(prior) == key)
            {
                repeated = true;
                break;
            }
        if (repeated) continue;
        return text;
    }
    return "";
}

unittest
{
    import std.utf : validate;

    // A quoted single-line reply becomes the bare message.
    assert(cleanComposerSuggestion("\"Run the tests and fix the failures.\"") ==
        "Run the tests and fix the failures.");

    // An explicit label is removed and only the first usable line survives.
    assert(cleanComposerSuggestion(
        "Suggestion: Open the composer file\n\nThis would help.") ==
        "Open the composer file");

    // Bullets and backticks are presentation, not part of the message.
    assert(cleanComposerSuggestion("- `Update the changelog`") ==
        "Update the changelog");

    // Fenced/JSON replies and blank replies produce nothing.
    assert(cleanComposerSuggestion("```json\n{\"next\":\"x\"}\n```") == "");
    assert(cleanComposerSuggestion("{\"next\": \"x\"}") == "");
    assert(cleanComposerSuggestion("   ") == "");

    // The cap keeps the line short enough for one input row.
    string padded = "y";
    foreach (i; 0 .. 300) padded ~= "y";
    assert(cleanComposerSuggestion(padded).length == 160);

    // The instruction asks for one short message in the user's voice.
    const instruction = composerSuggestionInstruction();
    assert(instruction.length > 0);
    assert(instruction.indexOf("one message") > 0);
    assert(instruction.indexOf("Ground it in specifics") > 0);
    assert(instruction.indexOf("Do not repeat") > 0);
    assert(instruction.indexOf("answer it or pick one") > 0);

    // A guess that merely repeats a message the user already sent is skipped,
    // and a later usable line still wins.
    assert(cleanComposerSuggestion("Run the tests again", 160,
        ["run the tests again"]) == "");
    assert(cleanComposerSuggestion(
        "Run the tests again\nAdd a regression test", 160,
        ["Run the tests again"]) == "Add a regression test");

    // Long text keeps the subject at the start and the conclusion at the end.
    string longText = "head";
    foreach (i; 0 .. 200) longText ~= "x";
    longText ~= "tail";
    auto clippedText = clipSuggestionText(longText, 80);
    assert(clippedText.length <= 80, "clip exceeded its budget");
    assert(clippedText[0 .. 4] == "head", clippedText);
    assert(clippedText[$ - 4 .. $] == "tail", clippedText);

    // Clipping never splits a multibyte character at either end.
    string unicode = "α";
    foreach (i; 0 .. 100) unicode ~= "α";
    const unicodeClipped = clipSuggestionText(unicode, 20);
    assert(unicodeClipped.length <= 20);
    validate(unicodeClipped);

    // Tool activity names the human-visible detail, and commands carry a short
    // result so the guess reflects what actually happened.
    assert(toolActivityLine("edit", "appui.d") == "edited appui.d");
    assert(toolActivityLine("read", "source/app.d", "module x;") ==
        "read source/app.d");
    auto ran = toolActivityLine("run", "dub test", "PASS all modules");
    assert(ran == "ran dub test -> PASS all modules", ran);
    assert(toolActivityLine("grep", "suggestion") == "searched for suggestion");
    assert(toolActivityLine("run", "dub test", "exit code: 0") ==
        "ran dub test");

    // Tab may generate only in an idle composer that has something to read.
    assert(composerSuggestionCanRequest(true, false, false, true));
    assert(!composerSuggestionCanRequest(false, false, false, true));
    assert(!composerSuggestionCanRequest(true, false, false, false));
    assert(!composerSuggestionCanRequest(true, false, true, true));
    // A running request always keeps the key so Tab is not typed as whitespace.
    assert(composerSuggestionCanRequest(true, true, true, false));

    // The tiny click target asks only in an empty composer, and never while a
    // guess is already in flight (the box shows the pulse instead).
    assert(composerSuggestionTriggerReady(true, false, false, true, true));
    assert(!composerSuggestionTriggerReady(false, false, false, true, true));
    assert(!composerSuggestionTriggerReady(true, false, false, false, true));
    assert(!composerSuggestionTriggerReady(true, false, true, true, true));
    assert(!composerSuggestionTriggerReady(true, true, false, true, true));
    assert(!composerSuggestionTriggerReady(true, false, false, true, false));
}