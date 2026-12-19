module auroraopencode.requestintent;

import std.algorithm : canFind;
import std.string : toLower, split, join, startsWith, strip;

/// `changeRequest` and `indeterminate` are parses, not turn decisions. An
/// indicative-mood statement and text with no cue at all both need the session's
/// work state before they mean anything; `resolvedRequestIntent` turns them into
/// one of the six turn intents.
enum RequestIntent { conversation, clarification, diagnosis, analysis, implementation,
    continuation, changeRequest, indeterminate }

private immutable string[] artifactRevisionVerbs = ["revise", "re-envision", "reenvision", "rework",
    "overhaul", "modernize", "modernise"];

/// Share directive parsing with capability routing. Quoted/source material and
/// negated verbs must never grant desktop interaction.
string instructionText(string text) { return requestInstructions(text); }
bool requestsVerb(string text, const(string)[] verbs)
{
    text = requestInstructions(text);
    const words = requestWords(text), raw = text.toLower().split();
    foreach (i, word; words)
        if (verbs.canFind(word) && requestedVerb(words, raw, i)) return true;
    return false;
}

private string[] requestWords(string text)
{
    auto words = text.toLower().split();
    foreach (ref word; words)
    {
        while (word.length && "\"'([{".canFind(word[0])) word = word[1 .. $];
        while (word.length && ",.!?:;\"')]}".canFind(word[$ - 1])) word = word[0 .. $ - 1];
    }
    return words;
}

private bool leadingQuestion(const(string)[] words)
{
    size_t i;
    while (i < words.length &&
        ["so", "now", "then", "please", "instead", "just"].canFind(words[i])) ++i;
    return i < words.length &&
        ["what", "how", "why", "when", "where", "who", "which", "is", "are",
         // Contracted questions are still questions. Without these a goal like
         // "What's your opinion on this?" looked like a conversation-shaped
         // action goal and demanded work receipts for an answer.
         "what's", "whats", "where's", "wheres", "who's", "whos", "how's", "hows",
         "when's", "whens",
         "does", "did", "do", "can", "could", "would", "should", "shall", "will",
         "may", "might", "explain", "describe", "summarize", "summarise",
         "status", "recap", "hello", "hi", "thanks"].canFind(words[i]);
}

/// The user asked to be told the cause without authorizing any repair. The
/// guard is explicit so a bare "why" is a diagnosis request, not an answer-only
/// question that leaves a failure unresolved.
private immutable string[] explanationRestrictions = ["answer only", "explain only", "explanation only",
    "just explain", "only explain", "just answer", "only answer", "just tell me",
    "do not edit", "don't edit", "do not change", "don't change",
    "do not implement", "don't implement", "do not fix", "don't fix",
    "without changing", "no changes", "make no changes"];

private bool explicitExplanationOnly(string text)
{
    text = requestInstructions(text);
    const normalized = text.toLower.split().join(" ");
    // "Don't just explain it, fix it" emphasizes action. Reading the negated
    // phrase as an explanation restriction inverted the user's emphasis and
    // turned an emphatic repair order into an answer-only turn.
    foreach (phrase; ["don't just explain", "dont just explain", "do not just explain",
            "don't just tell", "dont just tell", "don't just answer",
            "not just explain", "not just tell", "not just answer"])
        if (normalized.canFind(phrase)) return false;
    foreach (phrase; explanationRestrictions)
        if (normalized.canFind(phrase)) return true;
    return false;
}

/// A why-question about the agent's own authorization asks for an account of
/// what happened, not for a repair. Treating it as a diagnosis let the agent
/// "resolve" the answer by rolling back work the user had already requested and
/// received, so this stays an answer-only question.
bool processAccountabilityQuestion(string text)
{
    text = requestInstructions(text);
    import std.regex : matchFirst;
    const value = text.toLower.split().join(" ");
    if (matchFirst(value,
        `\bwhy\b.*\b(?:without|before)\b.*\b(?:approval|permission|asking|a question|consent)\b`))
        return true;
    if (matchFirst(value, `\bwhy (?:nothing|no work|no action|no progress)\b`) ||
        matchFirst(value, `\bwhy (?:is|are|was|were) (?:you|we)\b.*\b(?:doing|working|acting|responding)\b`))
        return true;
    // "Why are you refusing?" is an account of the agent's conduct, not a
    // request to diagnose and repair the product. Reading it as a diagnosis
    // restarted a paused goal's outstanding work after the answer.
    if (matchFirst(value,
        `\bwhy (?:are|is|was|were) (?:you|it|we|they) (?:refusing|declining|stopping|pausing|ignoring)\b`))
        return true;
    return cast(bool) matchFirst(value,
        `\bwhy (?:did|was|were) (?:you|it|implementation|the implementation|the agent|this work)\b.*\b(?:start|begin|began|implement|implemented|change|changed|edit|edited|write|wrote)\b`);
}

private bool requestedVerb(const(string)[] words, const(string)[] raw, size_t i)
{
    // Field names in a response schema are data, even when they happen to be
    // verbs ("Return JSON keys actual, repair, test"). A later sentence can
    // still independently authorize implementation.
    size_t sentence;
    foreach_reverse (j; 0 .. i)
        if (raw[j].length && ".!?;".canFind(raw[j][$ - 1])) { sentence = j + 1; break; }
    bool response, json, fields;
    foreach (word; words[sentence .. i])
    {
        if (fields && word == "then") { fields = false; response = false; json = false; }
        if (["return", "respond", "reply", "output", "answer"].canFind(word)) response = true;
        if (response && word == "json") json = true;
        if (json && ["keys", "fields", "properties"].canFind(word)) fields = true;
    }
    if (fields) return false;
    // A modal question about an approach is advice, not a command. Restrict
    // this to its clause so a later "Please implement it" still takes effect.
    if (i >= 2 && ["you", "we", "i"].canFind(words[i - 1]) &&
        ["can", "could", "would", "should", "will", "might"].canFind(words[i - 2]))
    {
        size_t clause;
        foreach_reverse (j; 0 .. i)
            if (raw[j].length && ".!?:;".canFind(raw[j][$ - 1])) { clause = j + 1; break; }
        while (clause < i && ["please", "now", "instead", "so", "just"].canFind(words[clause])) ++clause;
        if (clause < i && ["what", "how", "which", "why", "where", "when", "who"].canFind(words[clause])) return false;
    }
    const sentenceStart = i > 0 && raw[i - 1].length && ".!?:;".canFind(raw[i - 1][$ - 1]);
    const clauseStart = i > 0 && raw[i - 1].length && raw[i - 1][$ - 1] == ',' &&
        !["what", "how", "why", "when", "where", "who", "which"].canFind(words[0]);
    if (!sentenceStart && i && ["not", "don't", "dont", "never", "without", "avoid", "stop"].canFind(words[i - 1])) return false;
    if (!sentenceStart && i >= 2 && words[i - 2] == "do" && words[i - 1] == "not") return false;
    if (i == 0 || sentenceStart || clauseStart || (i && ["and", "then", "please", "let's"].canFind(words[i - 1]))) return true;
    if (i >= 2 && words[i - 1] == "you" && ["can", "could", "would", "will"].canFind(words[i - 2])) return true;
    if (i >= 2 && words[i - 1] == "we" && ["can", "could", "would", "will"].canFind(words[i - 2]) &&
        (i == 2 || (i >= 3 && raw[i - 3].length && ".!?:;".canFind(raw[i - 3][$ - 1])))) return true;
    if (i >= 2 && words[i - 1] == "to" && ["me", "you", "need", "want"].canFind(words[i - 2])) return true;
    if (i >= 2 && words[i - 1] == "me" && words[i - 2] == "help") return true;
    if (i >= 2 && words[0] == "i" && ["want", "need"].canFind(words[1])) return true;
    // "Do a quick review" and "do quick review" are instructions even when a
    // qualifier separates the imperative from the verb. Before this rule such a
    // review looked like a bare clarification ("is it organized well, do quick
    // review?"), so the completed task answered it through the tool-free
    // final-answer handoff and the model printed its lookup as XML call text.
    if (i >= 1 && ["do", "perform", "give", "take", "have"].canFind(words[i - 1]))
        return true;
    if (i >= 1)
    {
        size_t begin = i;
        foreach (step; 0 .. 2)
            if (begin > 0 && ["a", "an", "the", "quick", "short", "brief",
                    "full", "thorough", "small", "proper"].canFind(words[begin - 1]))
                --begin;
        if (begin < i && begin > 0 &&
            ["do", "perform", "give", "take", "have"].canFind(words[begin - 1]))
            return true;
    }
    if (i)
    {
        bool prefix = true;
        foreach (word; words[0 .. i])
            if (!["please", "now", "instead", "so", "just"].canFind(word)) prefix = false;
        if (prefix) return true;
    }
    if (i >= 3 && words[0] == "i" && words[1] == "said" && words[2] == "to") return true;
    return false;
}

/// Quoted text and code supplied to a request are data, not new directives.
/// Keep offsets and line breaks so the surrounding instruction still parses.
private string maskedRequestData(string text)
{
    auto result = text.dup;
    foreach (i; 0 .. text.length)
    {
        if (result[i] != text[i]) continue;
        const ch = text[i];
        if (ch != '"' && ch != '\'' && ch != '`' && ch != '~') continue;
        const wordQuote = ch == '\'' && i &&
            ((text[i - 1] >= 'a' && text[i - 1] <= 'z') ||
             (text[i - 1] >= 'A' && text[i - 1] <= 'Z'));
        if (wordQuote) continue;
        const fenced = (ch == '`' || ch == '~') && i + 2 < text.length &&
            text[i + 1] == ch && text[i + 2] == ch;
        if (ch == '~' && !fenced) continue;
        const width = fenced ? 3 : 1;
        size_t end = i + width;
        bool found;
        while (end < text.length)
        {
            if (text[end] == '\\' && end + 1 < text.length) { end += 2; continue; }
            if (text[end] == ch && (!fenced ||
                (end + 2 < text.length && text[end + 1] == ch && text[end + 2] == ch)))
            { end += width; found = true; break; }
            ++end;
        }
        if (!found && !fenced) continue;
        foreach (j; i .. end)
            if (result[j] != '\n' && result[j] != '\r') result[j] = ' ';
    }
    return result.idup;
}

/// Reuse each compiled expression on its policy thread.
private auto requestPattern(string pattern)()
{
    import std.regex : regex;
    static typeof(regex(pattern)) compiled;
    static bool initialized;
    if (!initialized) { compiled = regex(pattern); initialized = true; }
    return compiled;
}

/// Interpret the deliverable before classifying imperative verbs. Producing a
/// reply is not a workspace mutation merely because its verb is "write" or
/// "create". Conversely a reply followed by a real action still owns that
/// action. Both intent and artifact-evidence inference use this same scope.
private string requestInstructions(string text)
{
    import std.regex : matchAll, matchFirst;
    import std.array : appender;
    // Policy helpers ask about the same instruction repeatedly. Cache its
    // interpretation, including re-entry with the already interpreted text.
    static string previousInput, previousOutput;
    if (text == previousInput || text == previousOutput) return previousOutput;
    const originalInput = text;
    import std.string : replace;
    text = text.replace("“", "\"").replace("”", "\"").replace("‘", "'").replace("’", "'");
    auto masked = maskedRequestData(text);
    auto data = masked.dup;
    const words = requestWords(masked);
    const raw = masked.toLower().split();
    struct Replacement { size_t begin, end; string value; }
    Replacement[] replacements;
    size_t i;
    foreach (token; matchAll(masked, requestPattern!`\S+`()))
    {
        const begin = token.pre.length;
        const end = begin + token.hit.length;
        const word = words[i];
        if (!["answer", "explain", "describe", "summarize", "summarise", "recap", "say", "tell",
            "suggest", "recommend", "propose", "list", "enumerate", "reply", "respond", "output",
            "return", "repeat", "echo", "quote", "write", "create", "make", "generate", "compose", "draft", "give",
            "translate", "paraphrase", "rephrase", "rewrite", "shorten", "lengthen", "capitalize",
            "uppercase", "lowercase", "format", "sort", "convert", "display", "print"].canFind(word))
        { ++i; continue; }
        const requested = requestedVerb(words, raw, i++);
        if (!requested || data[begin] == ' ') continue;
        size_t scopeEnd = text.length;
        foreach (boundary; matchAll(masked[end .. $], requestPattern!`[.!?](?=\s|$)|[;\n]`()))
        { scopeEnd = end + boundary.pre.length; break; }
        // A source-material colon binds its body to the response verb. An
        // explicit later directive starts a new instruction, not more data.
        size_t colon = scopeEnd;
        foreach (j; end .. scopeEnd)
            if (masked[j] == ':' && !(j + 1 < masked.length &&
                (masked[j + 1] == '\\' || masked[j + 1] == '/')))
            { colon = j; break; }
        const prefix = masked[begin .. colon].toLower();
        const rawPrefix = text[begin .. colon].toLower();
        string target = rawPrefix;
        foreach (sourceClause; matchAll(rawPrefix, requestPattern!`\b(?:of|from|about|using|for|based on)\b`()))
        { target = rawPrefix[0 .. sourceClause.pre.length]; break; }
        const literalBody = colon < scopeEnd &&
            !prefix.canFind('{') && !prefix.canFind('[') &&
            cast(bool)matchFirst(prefix,
                requestPattern!`\b(?:this|these|following|exactly|command|instructions?|example|sentence|paragraph|text|json|yaml|csv)\b`());
        const source = cast(bool)matchFirst(rawPrefix,
            requestPattern!(`(?:[\\/]|\b[\w.-]+\.[a-z][a-z0-9]*\b|` ~
            `\b(?:desktop|screen|directory|folder|files|logs?|repository|repo|processes|current|running)\b)`)());
        const destination = cast(bool)matchFirst(rawPrefix,
            requestPattern!(`\bin place\b|\b(?:to|into|in|at|as|inside|under|within)\s+(?:the\s+)?(?:an?\s+)?` ~
            `(?:[\w:.-]*[\\/]|[\w.-]+\.[a-z][a-z0-9]*\b|` ~
            `(?:file|directory|folder|repository|repo|project|package|module|app|application|database|printer)\b)`)());
        const inlineOutput = cast(bool)matchFirst(prefix,
            requestPattern!`\b(?:inline|in (?:this |the |your )?(?:chat|reply|response)|as an? example|code snippet)\b`());
        const fileTarget = destination || cast(bool)matchFirst(target,
            requestPattern!`(?:[\\/]|\b[\w.-]+\.[a-z][a-z0-9]*\b)`()) ||
            (!inlineOutput && cast(bool)matchFirst(target,
                requestPattern!(`\b(?:files?|documents?|directories|directory|folder|repository|repo|project|package|` ~
                `module|app|application|database|printer|code|implementation|feature|service|widget|page|website|dashboard|game|` ~
                `tests?|suite|fixture|script|archive|image|video|audio|screenshot|font|layout|panel|button|icon|categories|settings|` ~
                `goals?|bars?|` ~
                `work|outcomes?|deliverables?|requirements|behaviou?r|improvements|parser|classifier|compiler|renderer|` ~
                `interpreter)\b|` ~
                `\b(?:make|write|create|generate)\s+(?:it|this|that)\b`)()));
        const chat = cast(bool)matchFirst(prefix,
            requestPattern!(`\b(?:reply|chat|inline|poem|haiku|joke|greeting|story|letter|paragraph|sentence|word|synonym|` ~
            `translation|explanation|answer|list|table|summary|outline|plan|example|snippet|query|` ~
            `title|name|ideas?|bullets?|json|yaml|csv|markdown|text|note|function)\b`)());
        const speech = ["answer", "explain", "describe", "summarize", "summarise", "recap",
            "say", "quote", "suggest", "recommend", "propose", "list", "enumerate"].canFind(word) ||
            (word == "tell" && i < words.length && ["me", "us"].canFind(words[i])) ||
            (["reply", "respond", "output", "return", "repeat", "echo"].canFind(word) &&
             !(word == "return" && i < words.length && words[i] == "to"));
        const generator = ["write", "create", "make", "generate", "compose", "draft", "give"].canFind(word);
        const generation = generator && !fileTarget &&
            !(word == "make" && i < words.length && words[i] == "sure") &&
            (word != "give" || chat || masked[begin .. colon] != text[begin .. colon]);
        const transformer = ["translate", "paraphrase", "rephrase", "rewrite", "shorten", "lengthen",
            "capitalize", "uppercase", "lowercase", "format", "sort", "convert"].canFind(word);
        const transform = transformer &&
            (chat || literalBody || masked[begin .. colon] != text[begin .. colon]) &&
            (!fileTarget || (word == "translate" && !destination));
        const display = ["display", "print"].canFind(word) &&
            (source || chat || masked[begin .. colon] != text[begin .. colon]) &&
            !prefix.canFind("printer") && !prefix.canFind(" app") && !prefix.canFind("application");
        if (!speech && !generation && !transform && !display)
        {
            // These transformations explicitly target an artifact. Keep an
            // edit requirement instead of accepting arbitrary command output.
            if (transformer && fileTarget) replacements ~= Replacement(begin, end, "edit");
            continue;
        }
        replacements ~= Replacement(begin, end, source ? "inspect" : "answer");
        if (!literalBody) continue;
        size_t payloadEnd = text.length;
        foreach (boundary; matchAll(masked[colon + 1 .. $],
            requestPattern!`(?i)\n\s*\n(?=(?:then|next|now|also|afterwards|please)\b)`()))
        { payloadEnd = colon + 1 + boundary.pre.length; break; }
        foreach (j; colon + 1 .. payloadEnd)
            if (data[j] != '\n' && data[j] != '\r') data[j] = ' ';
    }
    auto result = appender!string();
    size_t previous;
    foreach (replacement; replacements)
    {
        result.put(data[previous .. replacement.begin]);
        result.put(replacement.value);
        previous = replacement.end;
    }
    result.put(data[previous .. $]);
    previousInput = originalInput;
    previousOutput = result.data;
    return previousOutput;
}

/// A request for a computed value is evidence gathering, including arithmetic
/// instructions such as "apply a discount" and "add shipping". An explicit
/// artifact/change request keeps its implementation intent.
private bool calculationResultRequest(string text)
{
    const words = requestWords(text);
    const raw = text.toLower().split();
    size_t first;
    while (first < words.length && ["please", "now", "just", "so"].canFind(words[first])) ++first;
    if (first >= words.length || !["calculate", "compute"].canFind(words[first])) return false;
    foreach (i, word; words)
    {
        if (!requestedVerb(words, raw, i)) continue;
        if (artifactRevisionVerbs.canFind(word) || ["fix", "repair", "implement", "edit", "change", "refactor", "optimize", "optimise",
                "create", "remove", "delete", "replace", "rename", "move", "save", "commit",
                "ship", "publish", "deploy", "install", "launch", "start", "update", "build",
                "improve", "make", "write", "rebuild", "redesign", "generate", "code", "rewrite",
                "integrate", "upgrade", "migrate", "enable", "disable", "configure", "download",
                "copy"].canFind(word)) return false;
        if (word == "add" || word == "apply")
        {
            size_t operand = i + 1;
            while (operand < words.length && ["a", "an", "the"].canFind(words[operand])) ++operand;
            if (operand == words.length) return false;
            const value = words[operand];
            if (!(value.length && value[0] >= '0' && value[0] <= '9') &&
                !["tax", "taxes", "shipping", "delivery", "discount", "discounts", "coupon",
                  "rate", "rates", "rounding", "interest", "fees", "fee", "cap"].canFind(value)) return false;
        }
    }
    return true;
}

/// A yes/no status question ("so is all done and complete?") mentions
/// completion but asks for state. Treating it as an implementation request
/// created a task whose objective was the question, which then anchored later
/// corrections to a stale objective.
private bool statusQuestion(const(string)[] words)
{
    size_t i;
    while (i < words.length &&
        ["so", "now", "then", "please", "just", "and", "but"].canFind(words[i])) ++i;
    if (i >= words.length) return false;
    if (!["is", "are", "was", "were", "am", "do", "does", "did",
            "has", "have", "had"].canFind(words[i]))
        return false;
    // "Can you complete it?" is an action request with a modal actor, not a
    // status question about the work.
    foreach (j; i + 1 .. words.length)
        if (["can", "could", "would", "will", "should"].canFind(words[j]) &&
            j + 1 < words.length && ["you", "we"].canFind(words[j + 1]))
            return false;
    return true;
}

/// Lowercase, whitespace-collapsed text with sentence punctuation removed, so a
/// phrase matches whether or not a comma or full stop sits next to it
/// ("thanks, that's all").
private string paddedLower(string text)
{
    char[] buffer;
    buffer.reserve(text.length + 2);
    foreach (ch; text.toLower)
        buffer ~= (ch == ',' || ch == '.' || ch == '!' || ch == '?' ||
            ch == ';' || ch == ':') ? ' ' : ch;
    return " " ~ buffer.idup.split().join(" ") ~ " ";
}

private bool anyWord(const(string)[] words, const(string)[] wanted)
{
    foreach (word; wanted) if (words.canFind(word)) return true;
    return false;
}

/// Wh-words ask for information. They keep a statement-shaped change cue from
/// turning a genuine question ("what should be the default?") into work.
private bool whQuestion(const(string)[] words)
{
    size_t i;
    while (i < words.length &&
        ["so", "now", "then", "please", "instead", "just", "and", "but"].canFind(words[i])) ++i;
    return i < words.length && ["what", "what's", "whats", "how", "how's", "hows",
        "why", "when", "where", "who", "which"].canFind(words[i]);
}

/// A cause question is a "why" clause, not the word in a statement. "That's why
/// I asked for tests" and "I don't know why the build fails" report a cause;
/// reading them as diagnosis authorized repair the user had not requested.
private bool causeQuestion(string text)
{
    import std.regex : matchAll;
    foreach (span; matchAll(text.toLower, requestPattern!`[^.!?,;]+[.!?,;]?`()))
    {
        const clause = span.hit.strip;
        if (!clause.length) continue;
        const words = requestWords(clause);
        size_t i;
        while (i < words.length &&
            ["so", "now", "then", "please", "instead", "just", "and", "but"].canFind(words[i])) ++i;
        if (i < words.length && words[i] == "why") return true;
        if (clause[$ - 1] == '?' && words.canFind("why")) return true;
    }
    return false;
}

/// "Can you X", "is it possible to X" and "would it be hard to X" ask for X.
/// Reading them as questions made an offered change an explanation request, so
/// the turn answered instead of doing the work.
private bool capabilityRequest(string text, const(string)[] words)
{
    if (anyWord(words, ["what", "what's", "whats", "how", "why", "when", "where",
            "who", "which", "whether"])) return false;
    const value = paddedLower(text);
    foreach (frame; [" can you ", " could you ", " would you ", " will you ",
            " is it possible ", " are you able ", " is there a way ", " any way to ",
            " would it be hard ", " would it be easy ", " would it be possible ",
            " would it be difficult ", " would it be feasible "])
        if (value.canFind(frame)) return true;
    return false;
}

/// A defect or a desired state stated without an imperative verb. Most users
/// report work this way ("the icon is too small", "it keeps jumping"), and a
/// verb-first parser read every one of them as casual conversation.
private bool changeCue(string text)
{
    const value = paddedLower(text);
    foreach (phrase; [" is too ", " are too ", " too small ", " too big ", " too slow ",
            " too fast ", " too large ", " too narrow ", " too wide ", " too bright ",
            " too dark ", " needs to ", " need to ", " should be ", " should probably ",
            " shouldn't ", " would be nice ", " would be better ", " would be good ",
            " it'd be nice ", " that'd be better ", " i'd like ", " i would like ",
            " i want ", " i don't want ", " i dont want ", " keeps ", " keeps failing ",
            " fails on ", " fails when ", " fails to ", " failing to ",
            " is failing ", " are failing ", " does not handle ", " doesn't handle ",
            " does not support ", " doesn't support ", " won't let ",
            " is not handling ", " isn't handling ",
            " forgets ", " jumps ", " flickers ", " flicker ", " hangs ", " crashes ",
            " crash ", " stutters ", " freezes ", " is slow ", " is broken ",
            " is missing ", " is unusable ", " is off ", " looks off ", " looks wrong ",
            " looks bad ", " is wrong ", " handled this better ", " the old version ",
            " used to ", " was better ", " no way to ", " missing ", " leaks ", " lags ",
            " doesn't work ", " does not work ", " won't ", " can't ", " cannot ",
            " isn't working ", " aren't ", " always ", " never ", " from now on ",
            " scrap that ", " go back to ", " roll back ",
            " don't just ", " dont just ", " do not just ", " not just "])
        if (value.canFind(phrase)) return true;
    return false;
}

/// Instructions whose verb lives in the previous turn.
private bool elidedRequest(string text)
{
    const value = paddedLower(text);
    foreach (phrase; [" same for ", " same with ", " and the other ",
            " the other one ", " the second one ", " the first one ", " likewise ",
            " do the same ", " and then the ", " the rest of them "])
        if (value.canFind(phrase)) return true;
    import std.regex : matchFirst;
    return cast(bool) matchFirst(value, `\bdo (?:step )?\d`);
}

/// "keep going" and "carry on" continue the current work without naming it.
private bool continuesWork(string text)
{
    const value = paddedLower(text);
    foreach (phrase; [" keep going ", " go on ", " carry on ", " keep at it ",
            " keep working ", " next step ", " the next one ", " next one ",
            " finish the rest ", " do the rest ", " the remaining "])
        if (value.canFind(phrase)) return true;
    return false;
}

/// Greetings and short acknowledgements carry no work. "hello" and "thanks" sat
/// in the question-word list, so a greeting took the answer-only path.
private bool socialPhrase(string text)
{
    const words = requestWords(text);
    if (words.length > 4) return false;
    const value = paddedLower(text);
    foreach (phrase; [" hello ", " hi ", " hey ", " thanks ", " thank you ",
            " good morning ", " good night ", " cool ", " nice ", " cheers ",
            " bye ", " good job ", " well done "])
        if (value.canFind(phrase)) return true;
    return false;
}

/// An unfamiliar opening word can introduce an instruction, but does not by
/// itself establish that an external change is requested.
private bool leadingImperative(string text, const(string)[] words)
{
    if (words.length < 2) return false;
    const stripped = text.strip;
    if (stripped.length && stripped[$ - 1] == '?') return false;
    static immutable string[] nonVerbs = ["not", "don't", "dont", "no", "yes", "yeah", "yep", "ok",
        "okay", "sure", "maybe", "well", "so", "but", "and", "or", "the", "a", "an",
        "it", "this", "that", "these", "those", "i", "you", "we", "they", "he", "she",
        "there", "here", "please", "now", "then", "also", "just", "only", "still",
        "never", "always", "wait", "hmm", "uh", "oh", "ah", "hello", "hi", "hey",
        "won't", "can't", "cannot", "isn't", "aren't", "doesn't", "didn't",
        "wasn't", "weren't", "shouldn't", "wouldn't", "couldn't",
        "thanks", "what", "how", "why", "when", "where", "who", "which", "is", "are",
        "was", "were", "am", "do", "does", "did", "can", "could", "would", "should",
        "will", "may", "might", "shall", "have", "has", "had", "any", "some", "if",
        "while", "because", "before", "after", "about", "for", "from", "with",
        "without", "to", "at", "on", "in", "of", "by", "as", "than", "very",
        "really", "again", "too", "all", "both", "each", "every", "same", "other",
        "another", "next", "last", "first", "second", "third", "status", "recap",
        "hypothetically", "suppose", "imagine", "assuming", "new", "different",
        "explain", "describe", "summarize", "summarise", "answer", "plan", "analyze",
        "analyse", "review", "inspect", "check", "compare", "evaluate", "diagnose",
        "investigate", "research", "audit", "find", "look", "examine"];
    return !nonVerbs.canFind(words[0]);
}

/// Feedback that the work in progress is still wrong. It often has no action
/// verb of its own, so the generic parser would classify it as casual
/// conversation and stop the turn before the correction was applied.
bool completionDisputeRequest(string text)
{
    text = requestInstructions(text);
    const words = requestWords(text);
    if (!words.length || leadingQuestion(words) || explicitExplanationOnly(text)) return false;
    size_t first;
    while (first < words.length && ["please", "now", "just", "so"].canFind(words[first])) ++first;
    if (first < words.length && ["answer", "inspect", "define", "translate", "quote", "suppose",
        "hypothetically"].canFind(words[first])) return false;
    const value = text.toLower.split().join(" ");
    foreach (prefix; ["answer ", "inspect ", "explain ", "describe ", "define ", "translate ", "quote ",
        "what if ", "suppose ", "hypothetically ", "different topic", "new topic"])
        if (value.startsWith(prefix)) return false;
    bool outcome, owner;
    foreach (word; words)
    {
        if (["expectations", "requirements", "scope", "completeness", "deliverable", "deliverables",
            "complete", "completed", "finished", "fulfilled", "implemented", "incomplete",
            "unfinished", "unfulfilled", "unmet", "feature", "features", "functionality",
            "capability", "capabilities", "workflow", "workflows"].canFind(word)) outcome = true;
        if (["you", "your", "we", "this", "that", "program", "app", "project", "implementation"].canFind(word)) owner = true;
    }
    if (value.startsWith("not all requirements") || value.startsWith("not all expectations")) owner = true;
    if (!outcome || !owner) return false;
    import std.regex : matchFirst;
    return cast(bool) matchFirst(value,
        `\b(?:not|never|incomplete|unfinished|unfulfilled|unmet|missing|skipped|omitted|ignored|excluded|narrowed|downgraded|didn't|haven't|hasn't|isn't|aren't|wasn't|weren't)\b`);
}

bool correctiveFollowUpRequest(string text)
{
    text = requestInstructions(text);
    const normalized = " " ~ text.toLower.split().join(" ") ~ " ";
    foreach (phrase; [" i said ", " i meant ", " i told you ",
            " second time ", " third time ",
            " not fixing ", " not doing anything ", " not doing anythign ",
            " not what i asked ", " not what was asked ", " not what i wanted ",
            " you're editing ", " you are editing ", " wrong file ", " wrong panel ",
            " wrong one ", " that's not what ", " that is not what ",
            " no, the ", " no, not ", " not that one ", " wait, not ",
            " you keep saying ", " you said it was fixed ",
            " keeps failing ", " keeps happening ", " failed again ",
            " still not ", " still broken ", " still failing ", " still not working ",
            " still does not ", " still doesn't ", " still cannot ", " still can't ",
            " does not work ", " doesn't work ", " not working ", " not fixed ",
            " problem persists ", " same problem ", " same issue ",
            " impossible to click ", " impossible to drag ", " impossible to select ",
            " impossible to move ",
            " testing things that are already known ", " you keep testing "])
        if (normalized.canFind(phrase)) return true;
    return completionDisputeRequest(text);
}

/// A complaint that the agent is not acting is a demand to continue the work,
/// even when it is phrased as a why-question ("so why you are not doing
/// anything about it"). A genuine why-question about a failure stays a
/// diagnosis and does not match these inaction phrases.
bool inactionComplaint(string text)
{
    text = requestInstructions(text);
    const normalized = wordPhraseText(text);
    foreach (phrase; [" you are not fixing ", " you're not fixing ",
            " not fixing what ", " you are not doing ", " you're not doing ",
            " not doing anything ", " not doing anythign ",
            " you are testing ", " you're testing ", " you keep testing ",
            " testing things that are already known ",
            // A demand to start acting is a demand to continue the work in
            // flight, not a new task. Reading "start working ... why are you
            // wasting time" as a fresh implementation request archived the live
            // task and cleared its checklist.
            " wasting time ", " wasting my time ", " stop wasting ",
            " start working ", " start doing ", " get to work ", " get working ",
            " nothing is happening ", " nothing is being done ", " no progress ",
            " why are you not ", " why aren't you ", " why you are not ",
            " why you aren't ", " you are not working ", " you're not working ",
            " just sitting ", " how will we progress ", " how do we progress ",
            " how are we going to progress ", " how will you progress ",
            " why we are not progressing ", " why are we not progressing "])
        if (normalized.canFind(phrase)) return true;
    return false;
}

private string wordPhraseText(string text)
{
    import std.array : join;
    return " " ~ join(requestWords(requestInstructions(text)), " ") ~ " ";
}

/// Feedback that a requested outcome is absent, invisible, or unchanged is a
/// corrective action signal, not an invitation to explain or stop. Genuine
/// "why don't I see..." cause questions still retain their diagnostic path via
/// the leading-question guard in requestIntent.
bool visibilityFeedbackRequest(string text)
{
    text = requestInstructions(text);
    import std.regex : matchFirst;
    const normalized = wordPhraseText(text);
    if (matchFirst(normalized,
        `\b(?:do not|don't|dont|cannot|can't)\s+(?:see|seeing)\s+(?:the\s+|any\s+|a\s+|an\s+|my\s+|your\s+)?(?:live|notepad|window|screen|app|application|program|programme|ui|interface|page|panel|dialog|palette|button|control|change|changes|difference|update|result|fix|effect|progress|anything)\b`))
        return true;
    foreach (phrase; [" not showing ", " not visible ", " not reflected ",
            " not applied ", " not updated ", " not changed ", " unchanged ",
            " looks the same ", " looks unchanged ", " still looks the same ",
            " still looks old ", " still looks like the old ", " still the old ",
            " no visible change ", " no change is visible ", " same as before ",
            " hasn't changed ", " has not changed ", " haven't changed ",
            " have not changed ", " didn't change ", " did not change ",
            " didn't update ", " did not update ", " still shows the old ",
            " still showing the old ", " nothing changed ", " nothing has changed "])
        if (normalized.canFind(phrase)) return true;
    return false;
}

/// A complaint that the agent is making the user wait, prompt again, or carry
/// the progression itself is authorization to continue the work, even when it
/// arrives as a why/how question.
bool progressOwnershipComplaint(string text)
{
    text = requestInstructions(text);
    const normalized = wordPhraseText(text);
    foreach (phrase; [" waiting on me ", " waiting for me ", " wait on me ",
            " wait for me ", " why are you waiting ", " why you are waiting ",
            " why are we waiting ", " what are you waiting for ",
            " what are we waiting for ", " why are you asking me ",
            " why you are asking me ", " why do you ask me ",
            " why do i have to ", " why do i keep ", " why must i ",
            " constantly have to ", " always have to ", " keep telling you ",
            " keep asking you ", " have to keep telling ", " expect you to do ",
            " expected you to do ", " why are you making me ", " why make me ",
            " do it yourself ", " don't wait for me ", " dont wait for me ",
            " stop waiting for me "])
        if (normalized.canFind(phrase)) return true;
    return false;
}

/// A redo of the work in flight keeps the same task and checklist. "Try the
/// window again" asks for another attempt, not a new objective, so archiving
/// the task for it dropped the plan the user was watching.
bool retryWorkRequest(string text)
{
    const value = paddedLower(requestInstructions(text));
    return value.canFind(" again ") || value.canFind(" once more ") ||
        value.canFind(" one more time ") || value.canFind(" redo ") ||
        value.canFind(" retry ");
}

/// A terse suffix such as "at all" continues the previous user message rather
/// than becoming a new request on its own. It inherits that message's intent.
bool continuationFragment(string text)
{
    text = requestInstructions(text);
    const words = requestWords(text);
    if (!words.length || (text.length && text[$ - 1] == '?')) return false;
    const normalized = words.join(" ");
    foreach (phrase; ["at all", "not at all", "still", "still not", "again",
            "same", "not yet", "and", "too"])
        if (normalized == phrase) return true;
    return false;
}

/// This conservative local classifier controls continuation, not authorization
/// for arbitrary tools. The model still sees the complete current instruction.
private RequestIntent restrictedResultIntent(string text)
{
    import std.regex : matchAll, replaceAll, regex;
    string after;
    bool restricted;
    foreach (match; matchAll(text.toLower(),
        `(?:^|[.!?;\n]\s*)(?:do not|don't)\s+(?:edit|modify|change)\s+(?:any\s+)?(?:files|code|anything)(?:[.!?;]|$)|` ~
        `\bwithout\s+(?:editing|modifying|changing)\s+files(?:[.!?;]|$)`))
    { restricted = true; after = match.post; }
    if (!restricted) return RequestIntent.indeterminate;
    // A subsequent explicit instruction can lift the restriction. A response
    // schema, descriptive sentence or a research verb cannot manufacture edits.
    // Verbs in a labeled rule describe the calculation, not new authorization
    // to edit. Sentence punctuation excludes decimal points within the rule.
    const actionText = replaceAll(after,
        regex(`(?i)\b(?:required|business|calculation)\s+rules?\s*:[\s\S]*?(?:[.!?](?=\s|$)|$)`), " ");
    const later = requestIntent(actionText);
    if ((later == RequestIntent.implementation || later == RequestIntent.changeRequest) &&
        artifactChangeRequested(actionText)) return later;
    return RequestIntent.analysis;
}

RequestIntent requestIntent(string text)
{
    text = requestInstructions(text);
    const restricted = restrictedResultIntent(text);
    if (restricted != RequestIntent.indeterminate) return restricted;
    if (calculationResultRequest(text)) return RequestIntent.analysis;
    const words = requestWords(text);
    const raw = text.toLower().split();
    bool analysis, continuation, completion, clarification;
    foreach (i, word; words)
    {
        if (!requestedVerb(words, raw, i)) continue;
        if (["continue", "resume", "retry"].canFind(word)) { continuation = true; continue; }
        if (["finish", "complete"].canFind(word)) { completion = true; continue; }
        if (["answer", "explain", "describe", "summarize", "summarise", "recap"].canFind(word))
        { clarification = true; continue; }
        // "Do it/that/this" is an instruction to act. Elsewhere "do" is an
        // auxiliary verb ("How do I fix it?") and must not imply action.
        if (word == "do" && i + 1 < words.length &&
            ["it", "that", "this", "so"].canFind(words[i + 1]))
            return RequestIntent.implementation;
        if (artifactRevisionVerbs.canFind(word)) return RequestIntent.implementation;
        if (["fix", "repair", "implement", "edit", "apply", "change", "refactor", "optimize", "optimise",
                "create", "add", "remove", "delete", "replace", "rename", "move", "save", "commit",
                "ship", "publish", "deploy", "install", "launch", "play", "run", "try",
                "start", "begin",
                "select", "update", "build", "resolve", "improve", "make", "write", "rebuild", "test", "verify",
                "redesign", "generate", "code", "rewrite", "integrate", "upgrade", "migrate", "enable", "disable",
                "extract", "convert", "configure", "connect", "download", "open", "copy",
                "ensure", "hide", "reorganize", "reorganise", "rearrange", "align", "resize", "adjust",
                "tweak", "set", "click", "press", "scroll", "dismiss", "close", "restart", "merge",
                "revert", "restore", "reset", "toggle", "stage", "squash", "undo"].canFind(word))
            return RequestIntent.implementation;
        if (["plan", "analyze", "analyse", "review", "inspect", "check", "compare", "evaluate", "diagnose",
                "investigate", "research", "audit", "find", "look", "examine",
                "list", "enumerate", "read", "search", "show", "measure", "quantify", "count",
                "identify", "locate"].canFind(word)) analysis = true;
    }
    if (continuation) return RequestIntent.continuation;
    if (continuesWork(text)) return RequestIntent.continuation;
    if (!explicitExplanationOnly(text) && progressOwnershipComplaint(text))
        return RequestIntent.continuation;
    if (!explicitExplanationOnly(text) && visibilityFeedbackRequest(text) &&
        (!leadingQuestion(words) || inactionComplaint(text)))
        return RequestIntent.continuation;
    // An explicit answer-only restriction wins over a correction so the
    // requested scope is preserved ("explain why it is still broken; do not
    // change anything").
    if (!explicitExplanationOnly(text) && correctiveFollowUpRequest(text) &&
        (!leadingQuestion(words) || inactionComplaint(text)))
        return RequestIntent.continuation;
    if (completion && !statusQuestion(words)) return RequestIntent.implementation;
    if (analysis) return RequestIntent.analysis;
    if (correctiveActionRequest(text)) return RequestIntent.implementation;
    if (clarification) return RequestIntent.clarification;
    if (explicitExplanationOnly(text)) return RequestIntent.clarification;
    // An account of the agent's own conduct is not authorization to undo the
    // delivered work; only an explicit repair request above authorizes a change.
    if (processAccountabilityQuestion(text)) return RequestIntent.clarification;
    // "What is producing/causing this?" asks for the cause of the failure, so
    // it authorizes the same diagnosis and repair as a why-question. Reading it
    // as casual conversation settled the app into a prose-only answer, and the
    // agent then refused to continue the work.
    import std.regex : matchFirst, matchAll, regex;
    if (matchFirst(text.toLower.split().join(" "),
        `\bwhat(?:'s| is| are| was| were)?\s+(?:producing|causing|triggering)\b|` ~
        `\bwhat causes\b|\bwhat is behind\b|` ~
        `\bwhat(?:'s| is)? the (?:cause|reason) (?:of|for|behind)\b`))
        return RequestIntent.diagnosis;
    // A question about a cause authorizes investigation and correction. It is
    // not a request to stop at an explanation; only an explicit explain-only
    // instruction above remains answer-only.
    // A question about a cause authorizes investigation and correction. It is
    // not a request to stop at an explanation; only an explicit explain-only
    // instruction above remains answer-only. A statement that merely mentions a
    // cause ("that's why I asked for tests") does not authorize repair.
    if (causeQuestion(text)) return RequestIntent.diagnosis;
    // A change request does not need an imperative verb that the list knows:
    // a capability frame, an indicative-mood statement, an elided instruction or
    // sentence position all carry it. These stay parses; the caller resolves them
    // against the session's unfinished work.
    if (capabilityRequest(text, words)) return RequestIntent.changeRequest;
    if (socialPhrase(text)) return RequestIntent.conversation;
    if (!whQuestion(words) && changeCue(text)) return RequestIntent.changeRequest;
    if (elidedRequest(text)) return RequestIntent.changeRequest;
    if (leadingQuestion(words) || words.canFind("explanation"))
        return RequestIntent.clarification;
    if (leadingImperative(text, words))
    {
        // Unknown verbs keep their tools; they do not invent a mutation/test
        // obligation. A concrete work target or a reference to the work in
        // flight still carries the generic action request used by terse edits.
        string target = text.toLower();
        foreach (sourceClause; matchAll(target, `\b(?:about|of|from|on|upon|using)\b`))
        { target = target[0 .. sourceClause.pre.length]; break; }
        if (matchFirst(target,
            `(?:[\\/]|\b[\w.-]+\.[a-z][a-z0-9]*\b|` ~
            `\b(?:file|directory|folder|repository|repo|project|package|module|app|application|program|software|code|parser|` ~
            `database|printer|panel|widget|button|icon|categories|window|menu|layout|settings|elements|fps|` ~
            `tests?|checks?|build|green|passing|stable|working|running|errors?|warnings?|regressions?|coverage|` ~
            `features?|migrations?|everything|goals?|early|premature|completion|pauses?|accuracy|reliability|stops?|` ~
            `work|outcomes?|deliverables?|requirements)\b|` ~
            `\b(?:it|this|that)\s*[.!?]*$)`)) return RequestIntent.changeRequest;
        return RequestIntent.analysis;
    }
    return RequestIntent.indeterminate;
}

string requestIntentName(RequestIntent intent)
{
    final switch (intent)
    {
        case RequestIntent.conversation: return "conversation";
        case RequestIntent.clarification: return "clarification";
        case RequestIntent.diagnosis: return "diagnosis";
        case RequestIntent.analysis: return "analysis";
        case RequestIntent.implementation: return "implementation";
        case RequestIntent.continuation: return "continuation";
        // Stored contract intent keeps the six turn values so restored sessions
        // and older builds read the same state.
        case RequestIntent.changeRequest: return "implementation";
        case RequestIntent.indeterminate: return "conversation";
    }
}

bool explanationOnlyRequest(string text)
{
    if (requestIntent(text) != RequestIntent.clarification) return false;
    const words = requestWords(text);
    return words.canFind("explain") || words.canFind("explanation") ||
        words.canFind("describe") || words.canFind("summarize") ||
        words.canFind("summarise") || words.canFind("recap");
}

bool answerOnlyRequest(string text) { return requestIntent(text) == RequestIntent.clarification; }

/// A question whose answer is recorded task state needs no lookup. Without this
/// the tool-free final answer fired for any direct question, so "what's in the
/// log?" had no channel to read the log.
bool stateQuestionRequest(string text)
{
    text = requestInstructions(text);
    const words = requestWords(text);
    bool state;
    foreach (noun; ["left", "remaining", "status", "steps", "step", "plan", "goal",
            "progress", "queue", "next", "summary", "cost", "tokens", "turns",
            "chats", "objective", "blocker", "change", "changes", "result", "results"])
        if (words.canFind(noun)) state = true;
    if (!state) return false;
    // Withholding tools is safe only for a question wholly about recorded task
    // state. A state word inside an unrelated lookup does not establish that
    // its source has been observed ("summarize the release status notes").
    foreach (word; words)
        if (!["what", "what's", "whats", "how", "is", "are", "was", "were", "the", "a", "an",
            "it", "this", "that", "our", "my", "your", "we", "you", "of", "for", "in", "on",
            "and", "to", "so", "now", "please", "just", "tell", "me", "us", "answer", "explain",
            "current", "currently", "task", "work", "chat", "done", "complete", "completed", "all",
            "change", "changes", "result", "results", "again", "once", "more", "previous", "last", "delivered",
            "left", "remaining", "status", "steps", "step", "plan", "goal", "progress", "queue",
            "next", "summary", "cost", "tokens", "turns", "chats", "objective", "blocker"].canFind(word))
            return false;
    return true;
}

/// Turn a parse into a turn intent using the session's work state. While work is
/// unfinished, unplaced text belongs to it. An indicative-mood change belongs to
/// any recorded work, finished or not: "it is still too small" points at what was
/// just delivered, and starting a new task for it archives the work the user is
/// complaining about. With no recorded work a change starts a task.
RequestIntent resolvedRequestIntent(RequestIntent parsed, bool workActive, bool recordedWork)
{
    final switch (parsed)
    {
        case RequestIntent.indeterminate:
            return workActive ? RequestIntent.continuation : RequestIntent.conversation;
        case RequestIntent.changeRequest:
            return recordedWork ? RequestIntent.continuation : RequestIntent.implementation;
        case RequestIntent.conversation:
        case RequestIntent.clarification:
        case RequestIntent.diagnosis:
        case RequestIntent.analysis:
        case RequestIntent.implementation:
        case RequestIntent.continuation:
            return parsed;
    }
}

/// Internal control records can be appended as user-role messages so the model
/// sees them, but they are not user instructions and must never become a new
/// task objective. Recovery, plan review, goal continuation and handoff text
/// all belong to the turn that is already running.
bool controlInstructionText(string text)
{
    const value = text.strip;
    foreach (prefix; [
        "Durable task-state checkpoint.",
        "Internal control-history boundary.",
        "Progress guidance",
        "Plan progress checkpoint",
        "Plan review reminder",
        "Continuation: unfinished authorized work",
        "Execution recovery",
        "Execution obstacle",
        "Persistent goal continuation",
        "Continuation request",
        "Proactive action checkpoint",
        "Agent output recovery",
        "Execution diagnosis checkpoint",
        "Completion handoff requested",
        "The user resumed the",
        "The user started the",
        "The user replaced the",
        "The user updated the"])
        if (value.startsWith(prefix)) return true;
    return false;
}

/// A follow-up that opens with "how/whether/why... scope" asks for a direct
/// answer, not another action round. After a completed turn the final-answer
/// handoff otherwise withheld every tool, so the model emitted its lookup as
/// literal `<tool_calls>` text and the turn ended with no result at all.
bool directQuestionRequest(string text)
{
    text = requestInstructions(text);
    if (explicitExplanationOnly(text)) return true;
    const words = requestWords(text);
    size_t i;
    while (i < words.length &&
        ["so", "now", "then", "please", "instead", "just", "and", "but"].canFind(words[i])) ++i;
    if (i >= words.length) return false;
    return ["what", "how", "whether", "why", "when", "where", "who", "which",
        "is", "are", "was", "were", "does", "did", "do", "can", "could", "would",
        "should", "will", "answer", "explain", "describe", "summarize", "summarise", "recap",
        "status", "any", "anything"].canFind(words[i]) ||
        (text.length && text[$ - 1] == '?');
}

/// A side answer does not suspend a standing goal. Only an explicit work
/// restriction does; a later actual implementation directive can lift it.
bool workRestrictionRequest(string text)
{
    if (holdRequest(text)) return true;
    if (!explicitExplanationOnly(text)) return false;
    import std.string : indexOf;
    import std.regex : matchFirst;
    const scoped = requestInstructions(text).toLower().split().join(" ");
    ptrdiff_t latest = -1;
    size_t end;
    foreach (phrase; explanationRestrictions)
    {
        size_t cursor;
        while (cursor < scoped.length)
        {
            const relative = scoped[cursor .. $].indexOf(phrase);
            if (relative < 0) break;
            const at = cursor + cast(size_t)relative;
            cursor = at + phrase.length;
            // "Return only JSON" limits presentation. It does not suspend an
            // active project; a separate no-edit/hold instruction still does.
            const format = ["answer only", "only answer", "just answer"].canFind(phrase) &&
                cast(bool)matchFirst(scoped[cursor .. $],
                    requestPattern!`^\s*[:,-]?\s*(?:(?:one|a|an|single|valid|in|with|as|the)\s+)*(?:json|csv|xml|yaml|markdown|html|plain text|code|word)\b`());
            if (!format && (cast(ptrdiff_t)at > latest ||
                (cast(ptrdiff_t)at == latest && cursor > end)))
            { latest = cast(ptrdiff_t)at; end = cursor; }
        }
    }
    if (latest < 0) return false;
    const later = scoped[end .. $];
    const intent = requestIntent(later);
    return intent != RequestIntent.implementation &&
        !(intent == RequestIntent.changeRequest && artifactChangeRequested(later));
}

/// A hold is not an explanation, but it withholds work just the same. An active
/// goal kept running after "hold off for now" because only explanation requests
/// counted as restrictions.
public bool holdRequest(string text)
{
    text = requestInstructions(text);
    const value = paddedLower(text);
    const stripped = value.strip;
    // A hold phrase inside a message that still asks for implementation work
    // is context, not an instruction to stop ("wait a moment; fix the build").
    const intent = requestIntent(text);
    const actionable = intent == RequestIntent.implementation ||
        (intent == RequestIntent.changeRequest && artifactChangeRequested(text));
    foreach (phrase; [" hold off ", " hold on ", " hold that ", " hold the work ",
            " don't do anything ", " dont do anything ",
            " do nothing ", " leave it for now ", " stay put ",
            " wait for now ", " stop for now ", " stand by ", " pause for now ",
            " pause this ", " pause the work "])
        if (value.canFind(phrase) && !actionable) return true;
    // "The tests are not yet passing" is a status update, not a hold. Only a
    // standalone leading "not yet" directive pauses the work.
    if (!actionable && stripped.startsWith("not yet"))
    {
        auto rest = stripped["not yet".length .. $].strip;
        while (rest.length && ".,;:!?".canFind(rest[0])) rest = rest[1 .. $].strip;
        foreach (allowed; ["", "please", "thanks", "thank you", "stop", "wait", "hold", "pause"])
            if (rest == allowed) return true;
    }
    foreach (phrase; [" not now ", " wait a moment ", " wait a bit ", " wait a minute ",
            " let me check ", " let me look ", " let me think ",
            " give me a moment ", " one moment "])
        if (value.canFind(phrase) && !actionable && stripped.startsWith(phrase.strip))
            return true;
    return false;
}

/// A cause-seeking follow-up must not resume desktop input, even though it does
/// authorize code and tool investigation. This keeps a kill-switch stop intact
/// while the agent works on the cause through non-desktop tools.
bool diagnosticFollowUpRequest(string text)
{
    return explanationOnlyRequest(text) || requestIntent(text) == RequestIntent.diagnosis;
}

/// A short approval authorizes the work the agent already described. It is not
/// a new objective and must not be mistaken for casual conversation, which
/// would leave an unfinished task stalled after a needless confirmation.
bool actionApprovalRequest(string text)
{
    text = requestInstructions(text);
    auto words = requestWords(text);
    if (!words.length) return false;
    size_t begin, end;
    if (words[0] == "please") begin = 1;
    end = words.length;
    if (end > begin && words[end - 1] == "please") --end;
    if (begin >= end) return false;
    const phrase = words[begin .. end];
    if (phrase.length == 2 &&
        ((phrase[0] == "go" && phrase[1] == "ahead") ||
         (phrase[0] == "carry" && phrase[1] == "on") ||
         (phrase[0] == "handle" && phrase[1] == "it") ||
         (phrase[0] == "handle" && phrase[1] == "that") ||
         (phrase[0] == "sounds" && phrase[1] == "good") ||
         (phrase[0] == "that" && phrase[1] == "works")))
        return true;
    if (phrase.length == 3 && phrase[0] == "go" && phrase[1] == "for" &&
        phrase[2] == "it")
        return true;
    if (phrase.length == 3 && phrase[0] == "make" && phrase[1] == "it" && phrase[2] == "so")
        return true;
    if (phrase.length == 4 && phrase[0] == "take" && phrase[1] == "care" &&
        phrase[2] == "of" && phrase[3] == "it")
        return true;
    if (["yes", "yeah", "yep", "sure", "ok", "okay", "proceed", "approved", "approve"].canFind(phrase[0]) &&
        (phrase.length == 1 || (phrase.length == 2 && ["now", "then"].canFind(phrase[1]))))
        return true;
    // An approval can introduce the next concrete step ("Go ahead, start with
    // the creature widget."). The exact forms above accept an approval on its
    // own; a following directive is the same authorization. A question,
    // diagnosis or explanation after the approval still asks for an answer.
    const normalized = text.toLower.strip;
    // Delegation transfers the decision to the agent, which authorizes the work
    // it already described just as "go ahead" does.
    foreach (delegation; ["you decide", "you choose", "you pick", "your call",
            "your choice", "up to you", "whatever you think", "whatever you prefer",
            "whatever works", "whichever you think", "whichever you prefer",
            "use your judgment", "use your judgement", "use your best judgment",
            "your best judgment", "your judgment", "your judgement"])
        if (normalized.startsWith(delegation)) return true;
    static immutable string[] approvalPrefixes = ["go ahead", "carry on",
        "sounds good", "that works", "yes", "yeah", "yep",
        "sure", "ok", "okay", "proceed"];
    foreach (prefix; approvalPrefixes)
    {
        if (!normalized.startsWith(prefix)) continue;
        auto rest = normalized[prefix.length .. $];
        if (!rest.length) return true;
        if (rest[0] != ',' && rest[0] != ':' && rest[0] != ';' && rest[0] != '.')
            continue;
        auto directive = rest[1 .. $].strip;
        while (directive.length &&
            (directive[$ - 1] == '.' || directive[$ - 1] == '!' ||
             directive[$ - 1] == ',' || directive[$ - 1] == ';' ||
             directive[$ - 1] == ':'))
            directive = directive[0 .. $ - 1].strip;
        if (!directive.length) return true;
        if (directive[$ - 1] == '?') continue;
        const directiveIntent = requestIntent(directive);
        if (directiveIntent == RequestIntent.clarification ||
            directiveIntent == RequestIntent.diagnosis ||
            directiveIntent == RequestIntent.analysis) continue;
        return true;
    }
    return false;
}

/// Feedback such as "stop asking and just do it" is a corrective action
/// request, not casual conversation. Treating it as chat leaves the old task
/// stalled even though the user has clearly asked for a behavior change.
bool correctiveActionRequest(string text)
{
    text = requestInstructions(text);
    const normalized = text.toLower.split().join(" ");
    foreach (phrase; ["be proactive", "stop asking", "stop clarifying",
            "don't ask", "dont ask", "instead of asking", "instead of clarifying",
            "instead of figuring out", "instead of doing", "figure it out",
            "just do it", "just do the", "do the work", "do what i asked",
            "do what's asked", "do what is asked", "do what was asked",
            "do as asked", "do what's needed", "do what is needed",
            "do what needs to be done", "do what you need to do",
            "always clarifying", "always asking", "without asking", "keep asking"])
        if (normalized.canFind(phrase)) return true;
    return false;
}

/// A visible permission question in the assistant's prose is not a completed
/// outcome. The agent already has authorization for routine reversible steps.
bool permissionQuestionReply(string text)
{
    const lower = text.toLower;
    // Phrases first: "I can do that if you want." asks permission without a
    // question mark, and reading it as a completed outcome settled the turn.
    foreach (phrase; ["would you like me to", "should i ", "may i ",
            "do you want me to", "shall i ", "can i proceed", "could i proceed",
            "do you want to proceed", "please confirm", "would you prefer",
            "which option do you prefer", "which approach would you like",
            "let me know if you want me to", "let me know if you'd like me to",
            "if you want me to", "if you'd like me to", "if you want",
            "if you'd like", "say the word", "let me know and i", "want me to",
            "happy to do that if", "just say go"])
        if (lower.canFind(phrase)) return true;
    return false;
}

bool artifactChangeRequested(string text)
{
    text = requestInstructions(text);
    const restricted = restrictedResultIntent(text);
    if (restricted == RequestIntent.analysis) return false;
    if (restricted == RequestIntent.implementation || restricted == RequestIntent.changeRequest) return true;
    if (calculationResultRequest(text)) return false;
    const words = requestWords(text);
    const raw = text.toLower().split();
    foreach (i, word; words)
        if ((artifactRevisionVerbs.canFind(word) || ["fix", "repair", "implement", "edit", "apply", "change", "refactor", "optimize", "optimise",
                "create", "add", "remove", "delete", "replace", "rename", "move", "save", "make", "write",
                "redesign", "generate", "code", "rewrite", "integrate", "upgrade", "migrate", "configure"].canFind(word)) &&
            requestedVerb(words, raw, i)) return true;
    return false;
}

bool explicitlyNewTask(string text)
{
    text = requestInstructions(text);
    const value = text.toLower();
    // "Instead, verify the fix" and "Switch to the parser fix" amend the work
    // in flight; they do not authorize replacing the objective or pausing an
    // active goal. Only an explicit task reset starts a new task.
    return value.startsWith("new task") || value.startsWith("forget that");
}

/// Explicit references to ongoing work refine its acceptance. Independent
/// action requests get their own scope; semantic overlap alone is insufficient.
/// A small refinement of the work in front of the user. One turn after "add a
/// settings page", "make the font bigger" amends that page; treating it as a new
/// action archived the page and started a task named after the refinement.
private bool refinementRequest(string text)
{
    text = requestInstructions(text);
    const value = paddedLower(text);
    foreach (phrase; [" bigger ", " smaller ", " wider ", " narrower ", " faster ",
            " slower ", " taller ", " shorter ", " lighter ", " darker ", " dimmer ",
            " brighter ", " quieter ", " louder ", " bolder ", " thinner ", " instead "])
        if (value.canFind(phrase)) return true;
    foreach (prefix; [" make it ", " make that ", " make this ", " make the ",
            " change the ", " set the ", " move the ", " resize the ", " rename the ",
            " tweak ", " adjust ", " use the ", " use that "])
        if (value.startsWith(prefix)) return true;
    import std.regex : matchFirst;
    if (requestsVerb(text, artifactRevisionVerbs) && matchFirst(value,
        `\b(?:it|this|that|the (?:program|app|application|project|software))\b`)) return true;
    return false;
}

bool taskAmendmentRequest(string text)
{
    text = requestInstructions(text);
    const value = text.toLower().split().join(" ");
    const words = requestWords(text);
    if (words.canFind("remaining") || words.canFind("original") ||
        value.startsWith("also ") || value.startsWith("additionally ") ||
        value.startsWith("in addition ")) return true;
    // Leading additive phrasing extends the work in flight ("add a preview",
    // "include the empty state"). Starting a new task for these archived the
    // live checklist, so the plan card vanished until the agent recorded a
    // replacement.
    foreach (prefix; ["add ", "adds ", "include ", "includes ", "append ",
            "extend ", "plus ", "one more ", "and also ", "and then add ",
            "don't forget ", "dont forget "])
        if (value.startsWith(prefix)) return true;
    if (refinementRequest(text)) return true;
    return ["fix it", "so fix it", "just fix it", "try to fix it", "do it", "do that", "do this"].canFind(value);
}

bool explicitPlanReplacementRequested(string text)
{
    text = requestInstructions(text);
    const words = requestWords(text);
    const raw = text.toLower().split();
    foreach (i, word; words)
        if (requestedVerb(words, raw, i))
        {
            if (word == "replan") return true;
            if (["replace", "discard", "drop", "rewrite"].canFind(word) &&
                (words.canFind("plan") || words.canFind("checklist") || words.canFind("steps") || words.canFind("outcomes"))) return true;
        }
    return false;
}

/// A new failure report supersedes earlier passing checks. This is deliberately
/// separate from action intent: a complaint can also ask for an explanation.
bool reportedFailureRequest(string text)
{
    text = requestInstructions(text);
    import std.regex : matchFirst;
    const value = text.toLower();
    return cast(bool)matchFirst(value, `\b(?:not fixed|not working|does not work|doesn't work|does nothing|no longer|still broken|still not|incorrect|bugged|regress\w*|speed(?:ed)? up|incredibly fast|selects? (?:the )?wrong)\b`);
}

/// Corrective feedback also contradicts the old behavioral claim when it uses
/// no conventional failure phrase. Share this boundary with receipt coverage.
bool verificationDisputedRequest(string text)
{
    if (reportedFailureRequest(text) || completionDisputeRequest(text) ||
        visibilityFeedbackRequest(text)) return true;
    // Feedback about wasted checking changes the agent's approach, not the
    // truth of an otherwise current receipt. Do not provoke more retesting.
    const value = paddedLower(requestInstructions(text));
    if (value.canFind(" testing things that are already known ") || value.canFind(" you keep testing ")) return false;
    // A desired addition or a request for review does not contradict a
    // previously checked fact. Only a reported defect supplies this boundary.
    const defect = value.canFind(" missing ") || value.canFind(" is too ") || value.canFind(" are too ") ||
        value.canFind(" looks wrong ") || value.canFind(" is unusable ") || value.canFind(" no way to ");
    return correctiveFollowUpRequest(text) || (defect && requestIntent(text) == RequestIntent.changeRequest);
}
