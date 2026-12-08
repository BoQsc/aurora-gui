module auroraopencode.slashtemplate;

// ===========================================================================
// "/" template selector logic for the composer.
//
// The composer opens the same starter templates the empty ("What can I help
// you with?") state offers when the user types a leading slash. This module
// owns the pure text rules - detecting the slash token under the caret and
// filtering the template list - so they can be unit-tested without a GUI.
// ===========================================================================

import std.utf : toUTF8;

/// One selectable composer template: the label the selector shows and the text
/// a choice inserts into the prompt.
public struct TemplateEntry
{
    string label;
    string prompt;
}

private bool slashWhitespace(dchar ch)
    @safe pure nothrow @nogc
{
    return ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' ||
        ch == '\v' || ch == '\f';
}

/// True when the caret sits inside a slash token that starts the prompt or a
/// line. `tokenStart` is the index of the '/', and `query` is the text typed
/// after it ("" for a bare slash).
///
/// A slash in the middle of a line is deliberately not a command: paths such
/// as `/home/me` or `C:/work` stay ordinary text. This matches the existing
/// leading `/goal`, `/btw` and `/review` directives.
public bool slashTokenAt(const(dchar)[] text, size_t caret,
    out size_t tokenStart, out string query)
{
    tokenStart = 0;
    query = "";
    if (caret > text.length) caret = text.length;
    if (caret == 0) return false;

    size_t start = caret;
    while (start > 0 && !slashWhitespace(text[start - 1])) --start;
    if (start >= caret) return false;
    if (text[start] != '/') return false;
    // Only the first token of the prompt or of a fresh line is a template
    // request, so an absolute path mentioned in prose never opens the list.
    if (start > 0 && text[start - 1] != '\n' && text[start - 1] != '\r')
        return false;
    tokenStart = start;
    query = toUTF8(text[start + 1 .. caret]);
    return true;
}

private char foldedAscii(char ch)
    @safe pure nothrow @nogc
{
    return ch >= 'A' && ch <= 'Z' ? cast(char) (ch + ('a' - 'A')) : ch;
}

/// Case-insensitive substring test that is enough for the ASCII template
/// labels and paths these commands expose.
private bool containsFolded(string haystack, string needle)
    @safe pure nothrow @nogc
{
    if (needle.length == 0) return true;
    if (needle.length > haystack.length) return false;
    foreach (offset; 0 .. haystack.length - needle.length + 1)
    {
        bool matched = true;
        foreach (index; 0 .. needle.length)
            if (foldedAscii(haystack[offset + index]) !=
                foldedAscii(needle[index]))
            {
                matched = false;
                break;
            }
        if (matched) return true;
    }
    return false;
}

/// End index (exclusive) of the whitespace-delimited token that starts at
/// `start`. Used to replace or clear the whole slash command even when the
/// caret sits inside it rather than at the end.
public size_t slashTokenEnd(const(dchar)[] text, size_t start, size_t caret)
{
    size_t end = caret < start ? start : caret;
    if (end > text.length) end = text.length;
    while (end < text.length && !slashWhitespace(text[end])) ++end;
    return end;
}

/// Templates whose label or inserted prompt contains `query`, in their
/// original order. An empty query offers every template.
public TemplateEntry[] filterTemplates(const(TemplateEntry)[] entries,
    string query)
{
    TemplateEntry[] matches;
    foreach (entry; entries)
    {
        if (containsFolded(entry.label, query) ||
            containsFolded(entry.prompt, query))
            matches ~= entry;
    }
    return matches;
}

unittest
{
    // A bare slash at the start of the prompt is a template request.
    size_t start;
    string query;
    assert(slashTokenAt("/"d, 1, start, query));
    assert(start == 0 && query.length == 0);

    // Typing after the slash filters the list.
    assert(slashTokenAt("/rev"d, 4, start, query));
    assert(start == 0 && query == "rev");

    // A completed command followed by a space is ordinary prompt text.
    assert(!slashTokenAt("/review "d, 8, start, query));

    // Only a leading token counts: prose and absolute paths stay text.
    assert(!slashTokenAt("please /rev"d, 11, start, query));
    assert(!slashTokenAt("C:\\work/app"d, 11, start, query));

    // A slash after a newline starts a fresh command line.
    assert(slashTokenAt("line one\n/te"d, 13, start, query));
    assert(start == 9 && query == "te");
    assert(slashTokenEnd("/explain more"d, 0, 3) == 8,
        "the whole slash token should be replaced, not just the caret prefix");

    // Filtering matches labels and prompt text without case sensitivity.
    const entries = [
        TemplateEntry("Explain this codebase", "Explain this codebase"),
        TemplateEntry("Fix Aurora OpenCode", "Investigate and fix an issue"),
        TemplateEntry("Search the web ", "Search the web "),
    ];
    assert(filterTemplates(entries, "").length == 3);
    assert(filterTemplates(entries, "EXPLAIN").length == 1);
    assert(filterTemplates(entries, "issue").length == 1);
    assert(filterTemplates(entries, "issue")[0].label == "Fix Aurora OpenCode");
    assert(filterTemplates(entries, "nothing").length == 0);
}
