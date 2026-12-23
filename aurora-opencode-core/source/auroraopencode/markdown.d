module auroraopencode.markdown;

import aurora;
import auroraopencode.core : opencodeFontChat, opencodeFontTitle;
import std.algorithm.comparison : max, min;
import std.array : insertInPlace;
import std.conv : to;
import std.math : ceil;
import std.string : indexOf, lastIndexOf;
import std.typecons : Tuple, tuple;
import aurora.text.unicode.grapheme : previousGraphemeBoundary;

enum InlineStyle : ubyte
{
    text,
    bold,
    italic,
    boldItalic,
    code,
    link
}

struct InlineRun
{
    InlineStyle style = InlineStyle.text;
    dstring text;
    dstring target;
    bool strike;
}

enum BlockType : ubyte
{
    paragraph,
    heading,
    codeBlock,
    bulletList,
    orderedList,
    blockquote,
    rule,
    table
}

struct MarkdownBlock
{
    BlockType type;
    int level;
    InlineRun[] runs;
    InlineRun[][] items;
    // Source indentation depth of each list item (0 = top level), so nested
    // sub-lists render indented under their parent instead of collapsing to
    // the same left edge.
    int[] itemDepths;
    dstring[] codeLines;
    int orderedStart;
    InlineRun[] flowPieces;
    InlineRun[][] itemFlowPieces;
    bool flowPiecesReady;
    // Fenced code is intrinsically line-oriented and does not need to be
    // reshaped when only the surrounding panel width changes.
    TextLayout[] codeLineLayouts;
    int codeLayoutPixelSize;
    // GitHub-flavoured table: row-major cells (row 0 is the header) plus the
    // per-column alignment taken from the delimiter row.
    InlineRun[][] tableCells;
    InlineRun[][] tableCellPieces;
    int tableColumns;
    ubyte[] tableAlign;
}

enum MdItemKind : ubyte
{
    text,
    panel,
    rule,
    quoteBar,
    cellBackground,
    tableLine
}

struct MdItem
{
    MdItemKind kind;
    double x = 0;
    double y = 0;
    double w = 0;
    double h = 0;
    TextLayout layout;
    Color color;
    bool underline;
    bool strike;
    bool codePill;
    bool clipText;
    double clipX;
    double clipW;
    dstring target;   // link URL for text items, empty otherwise
    dstring codeText; // source text for code-block panels (copy button)
    bool textContinuation; // another visible slice of the preceding logical code line
}

struct MdComposition
{
    MdItem[] items;
    double height = 0;
    double cursorX = 0;
    double cursorY = 0;
    int cursorPx = 0;
    // Space the final block would have added after itself. `composeMarkdownInto`
    // omits it from `height` (a composed list should not reserve space below its
    // last block); the incremental composer adds it back for a committed chunk
    // that is still followed by more content.
    double trailingGap = 0;
}

private immutable Color mdText = Color.fromHex(0xe8e8ec);
private immutable Color mdHeading = Color.fromHex(0xffffff);
private immutable Color mdBold = Color.fromHex(0xf4f4f8);
private immutable Color mdItalic = Color.fromHex(0xb8b8c4);
private immutable Color mdCodeText = Color.fromHex(0x9fe8c8);
private immutable Color mdCodeBg = Color.fromHex(0x1e2a24);
private immutable Color mdPanelBg = Color.fromHex(0x1a1a20);
private immutable Color mdLink = Color.fromHex(0x8b7cf6);
private immutable Color mdQuote = Color.fromHex(0x9a9aa5);
private immutable Color mdRule = Color.fromHex(0x33333d);
private immutable Color mdTableBorder = Color.fromHex(0x3a3a45);
private immutable Color mdTableHeaderBg = Color.fromHex(0x23232b);

private immutable double boldLetterSpacing = 1.0;

private bool isSpace(dchar c) @safe pure nothrow @nogc
{
    return c == ' ' || c == '\t';
}

// Treat non-ASCII letters as word characters too, so emphasis delimiters do not
// split words written in scripts such as Cyrillic or Greek.
private bool isAlnum(dchar c) @safe pure nothrow @nogc
{
    return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') ||
        (c >= 'A' && c <= 'Z') || c > 0x7f;
}

private dstring trimStart(dstring s)
{
    size_t i;
    while (i < s.length && isSpace(s[i])) ++i;
    return s[i .. $];
}

/// Strip leading and trailing spaces/tabs, so a code span's padding (`` ` x ` ``)
/// does not hide the path inside it.
private dstring trimSpacesD(dstring s) @safe pure nothrow @nogc
{
    size_t begin;
    while (begin < s.length && isSpace(s[begin])) ++begin;
    size_t end = s.length;
    while (end > begin && isSpace(s[end - 1])) --end;
    return s[begin .. end];
}

// Count leading indentation in spaces, treating a tab as four columns.
private int lineIndent(dstring line)
{
    int spaces;
    foreach (ch; line)
    {
        if (ch == ' ') ++spaces;
        else if (ch == '\t') spaces += 4;
        else break;
    }
    return spaces;
}

private dstring trimEnd(dstring s)
{
    while (s.length > 0 && isSpace(s[$ - 1]))
        s = s[0 .. $ - 1];
    return s;
}

private dstring trim(dstring s)
{
    return trimEnd(trimStart(s));
}

private dstring[] splitLines(dstring text)
{
    dstring[] lines;
    dstring current;
    foreach (ch; text)
    {
        if (ch == '\n')
        {
            lines ~= current;
            current = "";
        }
        else if (ch != '\r')
        {
            current ~= ch;
        }
    }
    if (current.length > 0 || lines.length == 0)
        lines ~= current;
    return lines;
}

private dstring joinLines(dstring[] lines)
{
    dstring result;
    foreach (line; lines)
    {
        if (line.length == 0) continue;
        if (result.length > 0) result ~= ' ';
        result ~= line;
    }
    return result;
}

private struct FenceInfo
{
    bool valid;
    dchar ch;
    int len;
}

private FenceInfo detectFence(dstring line)
{
    FenceInfo info;
    if (line.length < 3) return info;
    const ch = line[0];
    if (ch != '`' && ch != '~') return info;
    int n;
    while (n < line.length && line[n] == ch) ++n;
    if (n < 3) return info;
    info.valid = true;
    info.ch = ch;
    info.len = n;
    return info;
}

private bool isClosingFence(dstring line, const FenceInfo fence)
{
    auto t = trimStart(line);
    if (t.length < 3) return false;
    int n;
    while (n < t.length && t[n] == fence.ch) ++n;
    if (n < fence.len) return false;
    foreach (k; n .. t.length)
    {
        if (!isSpace(t[k])) return false;
    }
    return true;
}

/// Index just past the last blank line at or after `from` that safely ends a
/// block outside a fenced code block. Returns `from` when there is no such
/// boundary. The scan always starts outside a fence because a commit point is
/// itself always outside one, so successive calls need no carried state. This
/// lets a growing streamed document be composed incrementally: everything
/// before the returned index can be parsed and composed once and reused while
/// only the tail is recomposed per frame.
size_t markdownCommitPoint(dstring text, size_t from)
{
    FenceInfo fence;
    size_t commit = from;
    size_t lineStart = from;
    for (size_t i = from; i < text.length; ++i)
    {
        if (text[i] != '\n') continue;
        auto line = text[lineStart .. i];
        if (fence.valid)
        {
            if (isClosingFence(line, fence)) fence = FenceInfo.init;
        }
        else
        {
            auto t = trim(line);
            auto detected = detectFence(t);
            if (detected.valid) fence = detected;
            else
            {
                bool blank = true;
                foreach (ch; line)
                    if (ch != ' ' && ch != '\t' && ch != '\r')
                    {
                        blank = false;
                        break;
                    }
                if (blank) commit = i + 1;
            }
        }
        lineStart = i + 1;
    }
    return commit;
}

private bool isRule(dstring line)
{
    if (line.length < 3) return false;
    const ch = line[0];
    if (ch != '-' && ch != '_' && ch != '*') return false;
    foreach (c; line)
    {
        if (c != ch && !isSpace(c)) return false;
    }
    return true;
}

private bool parseOrdered(dstring line, out int start, out size_t contentStart)
{
    size_t i;
    int value;
    while (i < line.length && line[i] >= '0' && line[i] <= '9')
    {
        value = value * 10 + (line[i] - '0');
        ++i;
    }
    if (i == 0 || i >= line.length) return false;
    if (line[i] != '.' && line[i] != ')') return false;
    if (i + 1 >= line.length || !isSpace(line[i + 1])) return false;
    start = value;
    contentStart = i + 1;
    return true;
}

private bool isBullet(dstring line)
{
    if (line.length == 0) return false;
    if (line[0] != '-' && line[0] != '*' && line[0] != '+') return false;
    return line.length == 1 || isSpace(line[1]);
}

private InlineStyle mergeStyle(InlineStyle outer, InlineStyle inner)
{
    if (outer == InlineStyle.bold)
    {
        if (inner == InlineStyle.italic) return InlineStyle.boldItalic;
        if (inner == InlineStyle.boldItalic) return InlineStyle.boldItalic;
        return InlineStyle.bold;
    }
    if (outer == InlineStyle.italic)
    {
        if (inner == InlineStyle.bold) return InlineStyle.boldItalic;
        if (inner == InlineStyle.boldItalic) return InlineStyle.boldItalic;
        return InlineStyle.italic;
    }
    return InlineStyle.boldItalic;
}

private size_t findCloser(dstring text, size_t start, size_t end, dchar ch, int n,
    bool wordBoundary = false)
{
    for (size_t i = start; i + n <= end; ++i)
    {
        bool match = true;
        for (int k = 0; k < n; ++k)
        {
            if (text[i + k] != ch)
            {
                match = false;
                break;
            }
        }
        if (!match) continue;
        if (wordBoundary)
        {
            // CommonMark: a `_` run bounded by alphanumerics on both sides is
            // intraword and may neither open nor close emphasis.
            const beforeWord = i > 0 && isAlnum(text[i - 1]);
            const afterWord = i + n < end && isAlnum(text[i + n]);
            if (beforeWord && afterWord) continue;
        }
        return i;
    }
    return end;
}

private InlineRun[] parseRuns(dstring text, size_t start, size_t end)
{
    InlineRun[] result;
    dchar[] buf;

    void flush()
    {
        if (buf.length == 0) return;
        if (result.length > 0 && result[$ - 1].style == InlineStyle.text)
            result[$ - 1].text ~= buf.idup;
        else
            result ~= InlineRun(InlineStyle.text, buf.idup);
        buf.length = 0;
    }

    size_t i = start;
    while (i < end)
    {
        const c = text[i];
        // Recognize paths before interpreting escapes or underscores. Otherwise
        // C:\Users\... loses its separators before the autolinker sees it.
        size_t pathEnd;
        if (localPathToken(text, i, pathEnd) && pathEnd <= end)
        {
            flush();
            auto path = text[i .. pathEnd];
            result ~= InlineRun(InlineStyle.link, path, path);
            i = pathEnd;
            continue;
        }
        if (c == '\\' && i + 1 < end &&
            ((text[i + 1] >= '!' && text[i + 1] <= '/') ||
             (text[i + 1] >= ':' && text[i + 1] <= '@') ||
             (text[i + 1] >= '[' && text[i + 1] <= '`') ||
             (text[i + 1] >= '{' && text[i + 1] <= '~')))
        {
            buf ~= text[i + 1];
            i += 2;
            continue;
        }
        if (c == '`')
        {
            size_t close = i + 1;
            bool closed;
            while (close < end)
            {
                if (text[close] == '`')
                {
                    closed = true;
                    break;
                }
                ++close;
            }
            flush();
            const codeText = closed ? text[i + 1 .. close] : text[i + 1 .. end];
            if (codeText.length > 0)
            {
                if (result.length > 0 && result[$ - 1].style == InlineStyle.code)
                    result[$ - 1].text ~= codeText.idup;
                else
                    result ~= InlineRun(InlineStyle.code, codeText.idup);
            }
            i = closed ? close + 1 : end;
            continue;
        }
        if (c == '[')
        {
            // `std.string.indexOf` returns `ptrdiff_t`, and -1 means "not
            // found". Comparing that signed sentinel against an unsigned index
            // promotes -1 to size_t.max, and using it as a slice bound slices
            // to the end of address space. With bounds checks off in the
            // release build (the shipped build) that oversized slice was then
            // copied into the run list, corrupting the heap; the process later
            // died inside MSVCR120's memcpy with no usable stack. Validate the
            // sentinel and cast before any comparison or slice.
            const closeIndex = indexOf(text, ']', i + 1);
            if (closeIndex > 0)
            {
                const close = cast(size_t) closeIndex;
                if (close > i && close + 1 < end && text[close + 1] == '(')
                {
                    const closeParenIndex = indexOf(text, ')', close + 2);
                    if (closeParenIndex > 0)
                    {
                        const closeParen = cast(size_t) closeParenIndex;
                        if (closeParen > close && closeParen < end)
                        {
                            flush();
                            const label = text[i + 1 .. close];
                            const target = text[close + 2 .. closeParen];
                            if (label.length > 0 && target.length > 0)
                                result ~= InlineRun(InlineStyle.link, label.idup,
                                    target.idup);
                            else
                                buf ~= text[i .. closeParen + 1];
                            i = closeParen + 1;
                            continue;
                        }
                    }
                }
            }
            buf ~= '[';
            ++i;
            continue;
        }
        if (c == '~' && i + 1 < end && text[i + 1] == '~')
        {
            // GitHub-flavoured strikethrough: `~~text~~`.
            const close = findCloser(text, i + 2, end, '~', 2);
            if (close < end)
            {
                flush();
                foreach (run; parseRuns(text, i + 2, close))
                {
                    run.strike = true;
                    result ~= run;
                }
                i = close + 2;
                continue;
            }
            buf ~= c;
            ++i;
            continue;
        }
        if (c == '*' || c == '_')
        {
            int n = 1;
            while (i + n < end && text[i + n] == c) ++n;
            const underscore = c == '_';
            if (underscore)
            {
                // Underscores inside a word (`snake_case`, `file_name`) are
                // literal text, not emphasis, per CommonMark.
                const beforeWord = i > 0 && isAlnum(text[i - 1]);
                const afterWord = i + n < end && isAlnum(text[i + n]);
                if (beforeWord && afterWord)
                {
                    buf ~= c;
                    ++i;
                    continue;
                }
            }
            const close = findCloser(text, i + n, end, c, n, underscore);
            if (close < end)
            {
                flush();
                InlineStyle style;
                if (c == '*')
                {
                    if (n >= 3) style = InlineStyle.boldItalic;
                    else if (n == 2) style = InlineStyle.bold;
                    else style = InlineStyle.italic;
                }
                else
                {
                    style = n >= 2 ? InlineStyle.boldItalic : InlineStyle.italic;
                }
                auto inner = parseRuns(text, i + n, close);
                foreach (run; inner)
                {
                    run.style = mergeStyle(style, run.style);
                    result ~= run;
                }
                i = close + n;
                continue;
            }
            buf ~= c;
            ++i;
            continue;
        }
        buf ~= c;
        ++i;
    }
    flush();
    return autolinkLocalPaths(result);
}

unittest
{
    const path = `C:\Users\WINDOW~2\work\pro_path_probe.d`d;
    auto blocks = parseMarkdown("It lives in "d ~ path ~ " right now."d);
    bool found;
    foreach (block; blocks)
        foreach (run; block.runs)
            if (run.target == path && run.text == path) found = true;
    assert(found, "Windows paths must retain backslashes and link targets");
    blocks = parseMarkdown(`Preserve \q and escape \*literally\*.`d);
    dstring visible;
    foreach (block; blocks)
        foreach (run; block.runs) visible ~= run.text;
    assert(visible == `Preserve \q and escape *literally*.`d);
}

/// Whether `c` can appear inside a filesystem path token.
bool isPathChar(dchar c) @safe pure nothrow @nogc
{
    if (c >= 'a' && c <= 'z') return true;
    if (c >= 'A' && c <= 'Z') return true;
    if (c >= '0' && c <= '9') return true;
    switch (c)
    {
        case '_', '-', '.', '/', '\\', ':', '~', '+', '@', '%', '#':
            return true;
        default:
            return false;
    }
}

/// Punctuation a path can pick up from the surrounding sentence and that must
/// be trimmed off before the token is treated as a path.
private bool isTrailingPathPunct(dchar c) @safe pure nothrow @nogc
{
    switch (c)
    {
        case '.', ',', ';', ':', '!', '?', ')', ']', '}':
            return true;
        default:
            return false;
    }
}

private bool isAsciiAlpha(dchar c) @safe pure nothrow @nogc
{
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
}

/// Whether `tok` reads as a local filesystem path rather than an ordinary
/// slash-bearing word. URLs are excluded, and a bare relative path needs a
/// filename extension. Slash counts alone are not evidence: prose such as
/// "Position/size/coordinates" and "block/inline/float/absolute" is common.
bool looksLikeLocalPath(dstring tok) @safe pure nothrow @nogc
{
    const n = tok.length;
    if (n < 2) return false;
    // A `file://` URI is always a local path.
    if (n >= 7 && tok[0] == 'f' && tok[1] == 'i' && tok[2] == 'l' &&
        tok[3] == 'e' && tok[4] == ':' && tok[5] == '/' && tok[6] == '/')
        return true;
    // Reject any other scheme (`http://`, `https://`, `ftp://`, …).
    foreach (idx, ch; tok)
        if (ch == ':' && idx >= 1 && idx + 2 < n &&
            tok[idx + 1] == '/' && tok[idx + 2] == '/')
            return false;
    // Windows drive (`C:\…` / `C:/…`) and UNC (`\\server\share`).
    if (n >= 3 && isAsciiAlpha(tok[0]) && tok[1] == ':' &&
        (tok[2] == '\\' || tok[2] == '/'))
        return true;
    if (tok[0] == '\\' && tok[1] == '\\' && n > 2)
        return true;
    bool hasSep;
    foreach (ch; tok)
        if (ch == '/' || ch == '\\')
        {
            hasSep = true;
            break;
        }
    if (!hasSep) return false;
    // An explicit relative/root prefix is unambiguous.
    if (n >= 2 && tok[0] == '.' && (tok[1] == '/' || tok[1] == '\\'))
        return true;
    if (n >= 3 && tok[0] == '.' && tok[1] == '.' &&
        (tok[2] == '/' || tok[2] == '\\'))
        return true;
    if (n >= 2 && tok[0] == '~' && (tok[1] == '/' || tok[1] == '\\'))
        return true;
    // Otherwise require a filename extension in the final segment. Relative
    // extensionless folders need an explicit prefix/link or filesystem evidence
    // from the caller; guessing from their depth turns prose into fake links.
    foreach_reverse (idx, ch; tok)
    {
        if (ch == '/' || ch == '\\') break;
        if (ch == '.') return true;
    }
    return false;
}

/// Whether a space at `at` can continue a path token. A multi-word folder or
/// filename is path text only when the following chunk carries a separator or
/// filename extension (e.g. `Aurora OpenCode\sandbox`, `my file.d`). This keeps
/// the words after a path ("... right now") outside the token.
private bool pathSpaceContinues(dstring text, size_t at)
    @safe pure nothrow @nogc
{
    size_t k = at;
    while (k < text.length && (text[k] == ' ' || text[k] == '\t')) ++k;
    if (k == at || k >= text.length) return false;
    if (isAsciiAlpha(text[k]) && k + 2 < text.length && text[k + 1] == ':' &&
        (text[k + 2] == '\\' || text[k + 2] == '/'))
        return false;
    if (text[k] == '\\' && k + 1 < text.length && text[k + 1] == '\\')
        return false;
    const start = k;
    bool hasSeparator;
    bool hasExtension;
    while (k < text.length && isPathChar(text[k]))
    {
        if (text[k] == '/' || text[k] == '\\') hasSeparator = true;
        else if (text[k] == '.' && k + 1 < text.length &&
            (isAsciiAlpha(text[k + 1]) ||
             (text[k + 1] >= '0' && text[k + 1] <= '9')))
            hasExtension = true;
        ++k;
    }
    if (k == start) return false;
    return hasSeparator || hasExtension;
}

/// Match a local-path token starting at `i`, yielding the one-past-the-end
/// offset in `stop`. Trailing sentence punctuation and a `:line(:col)` tool
/// suffix are trimmed so the link names the file itself.
bool localPathToken(dstring text, size_t i, out size_t stop)
    @safe pure nothrow @nogc
{
    stop = i;
    if (!isPathChar(text[i])) return false;
    if (i > 0 && isPathChar(text[i - 1])) return false;
    size_t j = i;
    while (j < text.length)
    {
        if (isPathChar(text[j]))
        {
            ++j;
            continue;
        }
        if ((text[j] == ' ' || text[j] == '\t') &&
            looksLikeLocalPath(text[i .. j]) &&
            pathSpaceContinues(text, j))
        {
            while (j < text.length && (text[j] == ' ' || text[j] == '\t')) ++j;
            continue;
        }
        break;
    }
    while (j > i && isTrailingPathPunct(text[j - 1])) --j;
    // Drop a trailing `:line` or `:line:col` diagnostic suffix.
    size_t e = j;
    {
        size_t k = e;
        while (k > i && text[k - 1] >= '0' && text[k - 1] <= '9') --k;
        if (k < e && k > i && text[k - 1] == ':')
        {
            const colon = k - 1;
            size_t c = colon;
            while (c > i && text[c - 1] >= '0' && text[c - 1] <= '9') --c;
            e = (c < colon && c > i && text[c - 1] == ':') ? c - 1 : colon;
        }
    }
    if (e <= i) return false;
    if (!looksLikeLocalPath(text[i .. e])) return false;
    stop = e;
    return true;
}

/// Every local-path token `text` names, in order. The same rule the autolinker
/// applies to prose runs, exposed so the UI can tell which paths a message
/// mentions without re-parsing it and without drifting from the link rule.
/// Scanning starts at every offset, so a word directly before a path cannot
/// hide it.
dstring[] localPathTokens(dstring text)
{
    dstring[] result;
    size_t i;
    while (i < text.length)
    {
        size_t stop;
        if (localPathToken(text, i, stop))
        {
            result ~= text[i .. stop].idup;
            i = stop;
            continue;
        }
        ++i;
    }
    return result;
}

unittest
{
    const spaced = `C:\Users\Example User\AppData\Roaming\Aurora OpenCode\sandbox\sandbox 6\reddit-nsfw-unblock\README.md`d;
    auto prose = parseMarkdown("See "d ~ spaced ~ " now."d);
    bool sawProse;
    foreach (run; prose[0].runs)
        if (run.style == InlineStyle.link && run.target == spaced)
            sawProse = true;
    assert(sawProse, "a Windows path with spaces lost its full target");
    auto code = parseMarkdown("`"d ~ spaced ~ "`"d);
    assert(code[0].runs.length == 1 &&
        code[0].runs[0].style == InlineStyle.code &&
        code[0].runs[0].target == spaced,
        "a code-span path with spaces lost its target");
    auto tokens = localPathTokens("Working project: "d ~ spaced ~ "\n"d);
    assert(tokens.length == 1 && tokens[0] == spaced,
        "localPathTokens truncated a path with spaces");
}

/// Split prose runs so bare local paths become link runs whose target is the
/// path. The visible text is unchanged; the new runs only carry link styling,
/// which lets the message context menu offer "Open file" / "Open folder" on
/// them. Inline code, fenced code and authored `[..](..)` links are untouched.
private InlineRun[] autolinkLocalPaths(InlineRun[] runs)
{
    InlineRun[] outRuns;
    foreach (run; runs)
    {
        if (run.style == InlineStyle.code)
        {
            // An inline code span that holds nothing but a local path is a path
            // the reader points at (`` `source/app.d` ``, `` `C:\work\src` ``),
            // so it carries the same link target as bare prose. Code spans with
            // any prose, wildcard or regex in them are left as code.
            size_t stop;
            if (looksLikeLocalPath(run.text) &&
                localPathToken(trimSpacesD(run.text), 0, stop) &&
                stop == trimSpacesD(run.text).length)
                outRuns ~= InlineRun(run.style, run.text, run.text, run.strike);
            else
                outRuns ~= run;
            continue;
        }
        if (run.target.length > 0)
        {
            outRuns ~= run;
            continue;
        }
        size_t i;
        size_t plainStart;
        while (i < run.text.length)
        {
            size_t stop;
            if (localPathToken(run.text, i, stop))
            {
                if (i > plainStart)
                    outRuns ~= InlineRun(run.style, run.text[plainStart .. i],
                        null, run.strike);
                outRuns ~= InlineRun(InlineStyle.link, run.text[i .. stop],
                    run.text[i .. stop], run.strike);
                i = stop;
                plainStart = stop;
                continue;
            }
            ++i;
        }
        if (plainStart < run.text.length)
            outRuns ~= InlineRun(run.style, run.text[plainStart .. $],
                null, run.strike);
    }
    return outRuns;
}

private InlineRun[] parseInline(dstring text)
{
    return parseRuns(text, 0, text.length);
}

// Table column alignment, taken from the `:` markers in the delimiter row.
private enum TableAlign : ubyte { left, center, right }

/// Parse a GFM table delimiter row (`| --- | :--: |`), returning one alignment
/// per column. Fails on anything that is not purely colons and dashes so a
/// paragraph that merely contains a pipe is not mistaken for a table.
private bool parseTableDelimiter(dstring line, out ubyte[] aligns)
{
    auto t = trim(line);
    if (t.length == 0) return false;
    bool sawDash;
    foreach (ch; t)
        if (ch == '-')
        {
            sawDash = true;
            break;
        }
    if (!sawDash) return false;
    if (t[0] == '|') t = t[1 .. $];
    if (t.length > 0 && t[$ - 1] == '|') t = t[0 .. $ - 1];
    if (t.length == 0) return false;

    ubyte[] result;
    size_t i = 0;
    while (true)
    {
        size_t j = i;
        while (j < t.length && t[j] != '|') ++j;
        auto cell = trim(t[i .. j]);
        size_t k = 0;
        bool leftColon;
        bool rightColon;
        if (k < cell.length && cell[k] == ':')
        {
            leftColon = true;
            ++k;
        }
        const dashStart = k;
        while (k < cell.length && cell[k] == '-') ++k;
        if (k == dashStart) return false;
        if (k < cell.length && cell[k] == ':')
        {
            rightColon = true;
            ++k;
        }
        if (k != cell.length) return false;
        if (leftColon && rightColon) result ~= cast(ubyte) TableAlign.center;
        else if (rightColon) result ~= cast(ubyte) TableAlign.right;
        else result ~= cast(ubyte) TableAlign.left;
        if (j >= t.length) break;
        i = j + 1;
        if (i >= t.length) break;
    }
    if (result.length == 0) return false;
    aligns = result;
    return true;
}

/// Split a table row into its cells. Escaped pipes (`\|`) stay in the cell text
/// so `parseInline` can unescape them, matching how the inline pass handles the
/// rest of the document.
private InlineRun[][] splitTableRow(dstring line)
{
    auto t = trim(line);
    if (t.length > 0 && t[0] == '|') t = t[1 .. $];
    if (t.length > 0 && t[$ - 1] == '|') t = t[0 .. $ - 1];

    InlineRun[][] cells;
    dstring current;
    size_t i = 0;
    while (i < t.length)
    {
        if (t[i] == '\\' && i + 1 < t.length)
        {
            current ~= t[i];
            current ~= t[i + 1];
            i += 2;
            continue;
        }
        if (t[i] == '|')
        {
            cells ~= parseInline(trim(current));
            current = "";
            ++i;
            continue;
        }
        current ~= t[i];
        ++i;
    }
    cells ~= parseInline(trim(current));
    return cells;
}

// Header cells are rendered emphasised, matching common table styling.
private InlineRun[] boldRuns(InlineRun[] runs)
{
    InlineRun[] result = runs.dup;
    foreach (ref run; result)
    {
        if (run.style == InlineStyle.text) run.style = InlineStyle.bold;
        else if (run.style == InlineStyle.italic) run.style = InlineStyle.boldItalic;
    }
    return result;
}

MarkdownBlock[] parseMarkdown(dstring text)
{
    MarkdownBlock[] blocks;
    auto lines = splitLines(text);

    dstring[] paraLines;
    int paraLevel;
    int listKind;
    int listStart;
    InlineRun[][] listItems;
    int[] listDepths;
    dstring[] quoteLines;

    void flushPara()
    {
        if (paraLines.length == 0) return;
        MarkdownBlock block;
        block.level = paraLevel;
        block.type = paraLevel > 0 ? BlockType.heading : BlockType.paragraph;
        block.runs = parseInline(joinLines(paraLines));
        blocks ~= block;
        paraLines.length = 0;
        paraLevel = 0;
    }

    void flushList()
    {
        if (listItems.length == 0) return;
        MarkdownBlock block;
        block.type = listKind == 2 ? BlockType.orderedList : BlockType.bulletList;
        block.orderedStart = listStart;
        block.items = listItems;
        block.itemDepths = listDepths;
        blocks ~= block;
        listItems.length = 0;
        listDepths.length = 0;
        listKind = 0;
    }

    void flushQuote()
    {
        if (quoteLines.length == 0) return;
        MarkdownBlock block;
        block.type = BlockType.blockquote;
        block.runs = parseInline(joinLines(quoteLines));
        blocks ~= block;
        quoteLines.length = 0;
    }

    for (size_t li = 0; li < lines.length; ++li)
    {
        auto t = trim(lines[li]);
        if (t.length == 0)
        {
            flushPara();
            flushList();
            flushQuote();
            continue;
        }

        auto fence = detectFence(t);
        if (fence.valid)
        {
            flushPara();
            flushList();
            flushQuote();
            MarkdownBlock block;
            block.type = BlockType.codeBlock;
            ++li;
            for (; li < lines.length; ++li)
            {
                if (isClosingFence(lines[li], fence)) break;
                block.codeLines ~= lines[li];
            }
            blocks ~= block;
            continue;
        }

        // GitHub-flavoured table: a header row followed by a delimiter row and
        // zero or more body rows. The header must contain a pipe so a bare
        // rule/setext line is never swallowed as a one-column table.
        if (li + 1 < lines.length)
        {
            auto header = trim(lines[li]);
            if (indexOf(header, '|') >= 0)
            {
                ubyte[] aligns;
                if (parseTableDelimiter(lines[li + 1], aligns))
                {
                    auto headerCells = splitTableRow(header);
                    if (headerCells.length == aligns.length)
                    {
                        flushPara();
                        flushList();
                        flushQuote();
                        MarkdownBlock block;
                        block.type = BlockType.table;
                        block.tableColumns = cast(int) aligns.length;
                        block.tableAlign = aligns;
                        block.tableCells = headerCells;
                        foreach (ref cell; block.tableCells)
                            cell = boldRuns(cell);
                        size_t row = li + 2;
                        for (; row < lines.length; ++row)
                        {
                            auto rowText = trim(lines[row]);
                            if (rowText.length == 0) break;
                            if (indexOf(rowText, '|') < 0) break;
                            auto cells = splitTableRow(rowText);
                            if (cells.length > cast(size_t) block.tableColumns)
                                cells = cells[0 .. cast(size_t) block.tableColumns];
                            while (cells.length < cast(size_t) block.tableColumns)
                                cells ~= InlineRun[].init;
                            block.tableCells ~= cells;
                        }
                        blocks ~= block;
                        li = row - 1;
                        continue;
                    }
                }
            }
        }

        if (t[0] == '#')
        {
            size_t n;
            while (n < t.length && t[n] == '#') ++n;
            if (n <= 6 && (n == t.length || isSpace(t[n])))
            {
                flushPara();
                flushList();
                flushQuote();
                paraLevel = cast(int) n;
                paraLines ~= trim(t[n .. $]);
                continue;
            }
        }

        if (isRule(t))
        {
            flushPara();
            flushList();
            flushQuote();
            MarkdownBlock block;
            block.type = BlockType.rule;
            blocks ~= block;
            continue;
        }

        if (t[0] == '>')
        {
            flushPara();
            flushList();
            quoteLines ~= trim(t[1 .. $]);
            continue;
        }

        int orderedStart;
        size_t contentStart;
        if (parseOrdered(t, orderedStart, contentStart))
        {
            flushPara();
            flushQuote();
            if (listKind != 2)
            {
                flushList();
                listKind = 2;
                listStart = orderedStart;
            }
            listItems ~= parseInline(trim(t[contentStart .. $]));
            listDepths ~= min(6, lineIndent(lines[li]) / 2);
            continue;
        }

        if (isBullet(t))
        {
            flushPara();
            flushQuote();
            if (listKind != 1)
            {
                flushList();
                listKind = 1;
            }
            listItems ~= parseInline(trim(t[1 .. $]));
            listDepths ~= min(6, lineIndent(lines[li]) / 2);
            continue;
        }

        flushList();
        flushQuote();
        paraLines ~= t;
    }
    flushPara();
    flushList();
    flushQuote();
    return blocks;
}

// TextLayoutEngine caches unwrapped runs only up to 256 chars. Streaming a
// long unbroken token (a URL, hash or code identifier) therefore re-shapes the
// whole token, and each split prefix, on every frame. Keep a tiny bounded ring
// for those tokens only; normal runs continue to use the engine's own cache.
private static immutable size_t longLayoutCacheEntries = 8;
private static immutable size_t longLayoutCacheMaxText = 1024;
private struct LongLayoutEntry
{
    dstring text;
    int pixelSize;
    bool mono;
    bool bold;
    const(void)* face;
    TextLayout layout;
}
private LongLayoutEntry[longLayoutCacheEntries] longLayoutCache;
private size_t longLayoutCount;
private size_t longLayoutNext;

private TextLayout layoutLongCached(dstring text, TextLayoutOptions options,
    bool mono, bool bold, const(void)* face)
{
    foreach (ref entry; longLayoutCache[0 .. longLayoutCount])
        if (entry.pixelSize == options.pixelSize && entry.mono == mono &&
            entry.bold == bold && entry.face is face && entry.text == text)
            return entry.layout;
    auto layout = FontSystem.sharedInstance().textEngine.layout(text, options);
    ref entry = longLayoutCache[longLayoutCount < longLayoutCache.length
        ? longLayoutCount : longLayoutNext];
    if (longLayoutCount < longLayoutCache.length)
        ++longLayoutCount;
    else
        longLayoutNext = (longLayoutNext + 1) % longLayoutCache.length;
    entry = LongLayoutEntry(text.idup, options.pixelSize, mono, bold, face,
        layout);
    return layout;
}

private TextLayout shapeOne(dstring text, int pixelSize, bool mono, bool bold)
{
    TextLayoutOptions options;
    options.pixelSize = pixelSize;
    options.wrap = false;
    auto fonts = FontSystem.sharedInstance();
    if (mono)
    {
        options.role = FontRole.monospace;
    }
    else
    {
        options.role = FontRole.ui;
        options.overrideFace = cast(FontFace) (bold
            ? SystemFonts.sansBold() : fonts.uiFace);
        if (bold) options.letterSpacing = boldLetterSpacing;
    }
    // Inline markdown shaping is independent of the available paragraph
    // width. Cache these word/style layouts so resizing only performs cheap
    // flow placement instead of invoking the Unicode shaper again for every
    // width visited by the window border.
    const face = mono
        ? cast(const(void)*) fonts.collection(FontRole.monospace)
        : cast(const(void)*) options.overrideFace;
    // The engine's limit is private; keep the two thresholds in sync.
    if (text.length > 256 && text.length <= longLayoutCacheMaxText)
        return layoutLongCached(text, options, mono, bold, face);
    return fonts.textEngine.layoutCached(text, options);
}

// A streaming code block is re-parsed on every delta, while its earlier lines
// are unchanged. The text engine only caches unwrapped runs up to 256 chars,
// so a long line was re-shaped from scratch on every frame. Cache the shaped
// lines with a character budget so only the line currently being written is
// shaped again.
private static immutable size_t codeLineCacheChars = 2 * 1024 * 1024;
// A single minified line can be hundreds of kilobytes. Shape and cache it in
// grapheme-safe chunks: streaming then re-shapes only the chunk currently being
// written instead of the whole growing line on every fragment.
private static immutable size_t codeLineChunkChars = 4 * 1024;
private struct CodeLineEntry
{
    dstring text;
    int pixelSize;
    TextLayout layout;
}
private CodeLineEntry[] codeLineCache;
private size_t codeLineCacheUsed;

private TextLayout shapeCodeLine(dstring text, int pixelSize)
{
    foreach (ref entry; codeLineCache)
        if (entry.pixelSize == pixelSize && entry.text == text)
            return entry.layout;
    auto layout = shapeOne(text, pixelSize, true, false);
    if (text.length <= codeLineCacheChars)
    {
        codeLineCache ~= CodeLineEntry(text.idup, pixelSize, layout);
        codeLineCacheUsed += text.length;
        while (codeLineCache.length > 1 && codeLineCacheUsed > codeLineCacheChars)
        {
            codeLineCacheUsed -= codeLineCache[0].text.length;
            codeLineCache = codeLineCache[1 .. $].dup;
        }
    }
    return layout;
}

// Natural (unwrapped) width of a run sequence, used to size table columns.
private double runsWidth(InlineRun[] runs, int pixelSize)
{
    double width = 0;
    foreach (run; runs)
    {
        if (run.text.length == 0) continue;
        auto layout = shapeOne(run.text, pixelSize, run.style == InlineStyle.code,
            run.style == InlineStyle.bold || run.style == InlineStyle.boldItalic);
        if (layout is null || layout.lines.length == 0) continue;
        width += layout.lines[0].width;
    }
    return width;
}

private struct PendingText
{
    TextLayout layout;
    InlineStyle style;
    double x;
    double w;
    dstring target;
    bool strike;
    double ascent;
}

version (MarkdownGcProbe)
{
    size_t gcProbePrepareAlloc;
    size_t gcProbeRunsAlloc;
    size_t gcProbeShapeAlloc;
    size_t gcProbeShapeTotal;
    size_t gcProbeShapeMax;
    size_t gcProbeShapeCalls;
    size_t gcProbeItemAlloc;
    size_t gcProbeItemTotal;
    size_t gcProbeItemMax;
    size_t gcProbePendingAlloc;
    private size_t gcProbeNow()
    {
        import core.memory : GC;
        return GC.stats.allocatedInCurrentThread;
    }
}

private Color styleColor(InlineStyle style, Color baseColor)
{
    switch (style)
    {
        case InlineStyle.bold:
        case InlineStyle.boldItalic:
            return mdBold;
        case InlineStyle.italic:
            return mdItalic;
        case InlineStyle.code:
            return mdCodeText;
        case InlineStyle.link:
            return mdLink;
        case InlineStyle.text:
        default:
            return baseColor;
    }
}

private Tuple!(dstring, dstring) splitRun(dstring text, TextLayout layout,
    double targetWidth)
{
    size_t best;
    foreach (cluster; layout.visualClusters)
    {
        if (cluster.xMax <= targetWidth + 0.01 && cluster.logicalEnd > best)
            best = cluster.logicalEnd;
    }
    if (best == 0 || best >= text.length)
    {
        if (layout.visualClusters.length > 0)
            best = layout.visualClusters[0].logicalEnd;
    }
    if (best >= text.length)
        return tuple(text, ""d);
    const sp = lastIndexOf(text[0 .. best], ' ');
    if (sp > 0)
        return tuple(text[0 .. sp], text[sp + 1 .. $]);
    return tuple(text[0 .. best], text[best .. $]);
}

private void addTextItem(ref MdComposition c, PendingText p, double lineTop,
    double lineAscent, int pixelSize)
{
    MdItem item;
    item.kind = MdItemKind.text;
    item.layout = p.layout;
    item.x = p.x;
    item.w = p.w;
    item.y = lineTop + lineAscent - p.ascent;
    item.color = styleColor(p.style, mdText);
    item.underline = p.style == InlineStyle.link;
    item.strike = p.strike;
    item.codePill = p.style == InlineStyle.code;
    item.target = p.target;
    if (p.layout.lines.length > 0)
        item.h = p.layout.lines[0].height;
    version (MarkdownGcProbe)
    {
        const itemMark = gcProbeNow();
        c.items ~= item;
        gcProbeItemAlloc = gcProbeNow() - itemMark;
        gcProbeItemTotal += gcProbeItemAlloc;
        if (gcProbeItemAlloc > gcProbeItemMax)
            gcProbeItemMax = gcProbeItemAlloc;
    }
    else
        c.items ~= item;
    c.cursorX = item.x + item.w;
    c.cursorY = item.y;
    c.cursorPx = pixelSize;
}

private double composeRuns(ref MdComposition c, InlineRun[] runs, int lineWidth,
    double top, Color baseColor, int pixelSize, double indent)
{
    PendingText[] pending;
    double x = indent;
    double lineTop = top;
    double lineAscent = 0;
    double lineDescent = 0;

    void closeLine()
    {
        foreach (p; pending)
            addTextItem(c, p, lineTop, lineAscent, pixelSize);
        lineTop += lineAscent + lineDescent;
        pending.length = 0;
        x = indent;
        lineAscent = 0;
        lineDescent = 0;
    }

    foreach (piece; runs)
    {
        auto run = piece;
        if (run.text.length == 0) continue;
        const whitespace = isSpace(run.text[0]);
        if (whitespace && pending.length == 0)
            continue;
        version (MarkdownGcProbe) const shapeMark = gcProbeNow();
        auto layout = shapeOne(run.text, pixelSize,
            run.style == InlineStyle.code,
            run.style == InlineStyle.bold ||
            run.style == InlineStyle.boldItalic);
        version (MarkdownGcProbe)
        {
            gcProbeShapeAlloc = gcProbeNow() - shapeMark;
            gcProbeShapeTotal += gcProbeShapeAlloc;
            if (gcProbeShapeAlloc > gcProbeShapeMax)
                gcProbeShapeMax = gcProbeShapeAlloc;
            ++gcProbeShapeCalls;
        }
        // `shapeOne` returns whatever the shaper produced, and a null layout
        // dereferenced here took the whole process down mid-repaint (a native
        // access violation resolving to this function). The widget tree is
        // already painted when a bubble composes, so a null must be skipped,
        // not assumed away - the same guard `Box.onMeasure` and
        // `Canvas.drawLayout` carry for their own null inputs.
        if (layout is null || layout.lines.length == 0) continue;
        const line = layout.lines[0];
        const w = line.width;
        if (w <= 0) continue;

        if (x + w > lineWidth && pending.length > 0)
        {
            closeLine();
            if (whitespace) continue;
        }

        // Exceptionally long unbroken tokens still need a grapheme-safe split.
        // This path is linear for normal prose because words enter it at most
        // once; paragraph suffixes are never fed back through the shaper.
        if (pending.length == 0 && x + w > lineWidth)
        {
            dstring remainder = run.text;
            while (remainder.length > 0)
            {
                auto remainderLayout = shapeOne(remainder, pixelSize,
                    run.style == InlineStyle.code,
                    run.style == InlineStyle.bold ||
                    run.style == InlineStyle.boldItalic);
                if (remainderLayout is null || remainderLayout.lines.length == 0) break;
                const remainderLine = remainderLayout.lines[0];
                if (x + remainderLine.width <= lineWidth)
                {
                    pending ~= PendingText(remainderLayout, run.style, x,
                        remainderLine.width, run.target, run.strike,
                        remainderLine.ascent);
                    lineAscent = max(lineAscent, remainderLine.ascent);
                    lineDescent = max(lineDescent, remainderLine.descent);
                    x += remainderLine.width;
                    break;
                }

                auto split = splitRun(remainder, remainderLayout,
                    max(1.0, lineWidth - x));
                if (split[0].length == 0) break;
                auto prefixLayout = shapeOne(split[0], pixelSize,
                    run.style == InlineStyle.code,
                    run.style == InlineStyle.bold ||
                    run.style == InlineStyle.boldItalic);
                if (prefixLayout !is null && prefixLayout.lines.length > 0)
                {
                    const prefixLine = prefixLayout.lines[0];
                    pending ~= PendingText(prefixLayout, run.style, x,
                        prefixLine.width, run.target, run.strike,
                        prefixLine.ascent);
                    lineAscent = max(lineAscent, prefixLine.ascent);
                    lineDescent = max(lineDescent, prefixLine.descent);
                    x += prefixLine.width;
                }
                closeLine();
                remainder = split[1];
            }
            continue;
        }

        version (MarkdownGcProbe) const pendingMark = gcProbeNow();
        pending ~= PendingText(layout, run.style, x, w, run.target, run.strike,
            line.ascent);
        version (MarkdownGcProbe)
            gcProbePendingAlloc = gcProbeNow() - pendingMark;
        lineAscent = max(lineAscent, line.ascent);
        lineDescent = max(lineDescent, line.descent);
        x += w;
    }
    if (pending.length > 0) closeLine();
    return lineTop - top;
}

private double blockGap(int pixelSize)
{
    return pixelSize / 2.0;
}

private InlineRun[] splitFlowRuns(InlineRun[] runs)
{
    InlineRun[] pieces;
    foreach (run; runs)
    {
        size_t first;
        while (first < run.text.length)
        {
            const whitespace = isSpace(run.text[first]);
            size_t end = first + 1;
            while (end < run.text.length &&
                isSpace(run.text[end]) == whitespace)
                ++end;
            pieces ~= InlineRun(run.style, run.text[first .. end], run.target,
                run.strike);
            first = end;
        }
    }
    return pieces;
}

private void prepareFlowPieces(ref MarkdownBlock block)
{
    if (block.flowPiecesReady) return;
    block.flowPieces = splitFlowRuns(block.runs);
    block.itemFlowPieces.length = block.items.length;
    foreach (index, item; block.items)
        block.itemFlowPieces[index] = splitFlowRuns(item);
    block.tableCellPieces.length = block.tableCells.length;
    foreach (index, cell; block.tableCells)
        block.tableCellPieces[index] = splitFlowRuns(cell);
    block.flowPiecesReady = true;
}

void composeMarkdownInto(ref MdComposition c, MarkdownBlock[] blocks,
    int lineWidth,
    bool streaming)
{
    version (MarkdownGcProbe)
    {
        size_t gcMark = gcProbeNow();
        gcProbeShapeTotal = 0;
        gcProbeShapeMax = 0;
        gcProbeShapeCalls = 0;
        gcProbeItemTotal = 0;
        gcProbeItemMax = 0;
    }
    // Reuse retained output storage. Live resize used to leave thousands of
    // short-lived MdItems per width for a later stop-the-world GC pass.
    // Drop the old references first: reusing the array must not keep the
    // previous tail's text and layouts alive after it has been replaced.
    c.items[] = MdItem.init;
    c.items.length = 0;
    c.height = 0;
    c.cursorX = 0;
    c.cursorY = 0;
    c.cursorPx = 0;
    c.trailingGap = 0;
    // Conversation text uses the denser chat size (see opencodeFontChat), not
    // the shared base, so transcripts read smaller without shrinking the chrome.
    const bodyPx = opencodeFontChat;
    double y = 0;
    // The last block must not reserve trailing space: that showed up as a
    // phantom gap below every assistant reply. The amount it would have added is
    // reported so the incremental composer can restore it between chunks.
    double trailingGap = 0;
    foreach (blockIndex, ref block; blocks)
    {
        const isLast = blockIndex + 1 == blocks.length;
        prepareFlowPieces(block);
        version (MarkdownGcProbe)
        {
            gcProbePrepareAlloc = gcProbeNow() - gcMark;
            gcMark = gcProbeNow();
        }
        switch (block.type)
        {
            case BlockType.paragraph:
                y += composeRuns(c, block.flowPieces, lineWidth, y,
                    mdText, bodyPx, 0);
                if (isLast) trailingGap = blockGap(bodyPx);
                else y += blockGap(bodyPx);
                break;
            case BlockType.heading:
                const px = block.level <= 2 ? opencodeFontTitle : bodyPx;
                y += composeRuns(c, block.flowPieces, lineWidth, y,
                    mdHeading, px, 0);
                if (isLast) trailingGap = blockGap(bodyPx);
                else y += blockGap(bodyPx);
                break;
            case BlockType.codeBlock:
            {
                const pad = 10;
                const inner = maxInt(1, lineWidth - 2 * pad);
                if (block.codeLineLayouts.length != block.codeLines.length ||
                    block.codeLayoutPixelSize != bodyPx)
                {
                    if (block.codeLayoutPixelSize != bodyPx)
                    {
                        block.codeLineLayouts.length = 0;
                        block.codeLayoutPixelSize = bodyPx;
                    }
                    const previous = block.codeLineLayouts.length;
                    block.codeLineLayouts.length = block.codeLines.length;
                    foreach (index; previous .. block.codeLines.length)
                        block.codeLineLayouts[index] =
                            block.codeLines[index].length <= codeLineChunkChars
                            ? shapeCodeLine(block.codeLines[index], bodyPx) : null;
                }

                const panelIndex = c.items.length;
                c.items ~= MdItem.init;
                double codeHeight = 0.0;
                void appendCodeItem(TextLayout layout, double sourceX,
                    double visibleWidth, bool continued)
                {
                    if (layout is null || layout.lines.length == 0) return;
                    MdItem text;
                    text.kind = MdItemKind.text;
                    text.layout = layout;
                    text.x = pad - sourceX;
                    text.y = y + pad + codeHeight;
                    text.w = visibleWidth;
                    text.h = layout.lines[0].height;
                    text.color = mdCodeText;
                    text.clipText = true;
                    text.clipX = pad;
                    text.clipW = inner;
                    text.textContinuation = continued || sourceX > 0;
                    c.items ~= text;
                    codeHeight += text.h;
                }

                void appendCodeLayout(TextLayout layout, bool continued)
                {
                    if (layout is null || layout.lines.length == 0) return;
                    if (layout.width <= inner)
                    {
                        appendCodeItem(layout, 0, layout.width, continued);
                        return;
                    }

                    double sourceX = 0.0;
                    size_t clusterIndex;
                    while (sourceX < layout.width - 0.01)
                    {
                        const limit = sourceX + inner;
                        double endX = sourceX;
                        while (clusterIndex < layout.visualClusters.length)
                        {
                            const cluster = layout.visualClusters[clusterIndex];
                            if (cluster.xMax <= sourceX + 0.01) { ++clusterIndex; continue; }
                            if (cluster.xMax <= limit + 0.01)
                            {
                                endX = max(endX, cluster.xMax);
                                ++clusterIndex;
                            }
                            else
                            {
                                if (endX <= sourceX + 0.01)
                                {
                                    endX = cluster.xMax;
                                    ++clusterIndex;
                                }
                                break;
                            }
                        }
                        if (endX <= sourceX + 0.01)
                            endX = min(layout.width, sourceX + inner);
                        appendCodeItem(layout, sourceX,
                            min(cast(double) inner, endX - sourceX), continued);
                        sourceX = endX;
                    }
                }

                foreach (index, codeLine; block.codeLines)
                {
                    auto layout = block.codeLineLayouts[index];
                    if (layout !is null)
                    {
                        appendCodeLayout(layout, false);
                        continue;
                    }
                    size_t offset;
                    while (offset < codeLine.length)
                    {
                        size_t end = offset + codeLineChunkChars;
                        if (end >= codeLine.length) end = codeLine.length;
                        else
                        {
                            const boundary = previousGraphemeBoundary(codeLine, end);
                            if (boundary > offset) end = boundary;
                        }
                        appendCodeLayout(shapeCodeLine(codeLine[offset .. end], bodyPx),
                            offset > 0);
                        offset = end;
                    }
                }
                if (codeHeight <= 0) codeHeight = bodyPx + 4;
                const panelH = 2 * pad + codeHeight;
                MdItem panel;
                panel.kind = MdItemKind.panel;
                panel.x = 0;
                panel.y = y;
                panel.w = lineWidth;
                panel.h = panelH;
                panel.color = mdPanelBg;
                foreach (index, codeLine; block.codeLines)
                {
                    if (index > 0) panel.codeText ~= '\n';
                    panel.codeText ~= codeLine;
                }
                c.items[panelIndex] = panel;
                y += panelH;
                if (isLast) trailingGap = blockGap(bodyPx);
                else y += blockGap(bodyPx);
                break;
            }
            case BlockType.bulletList:
            case BlockType.orderedList:
            {
                const baseIndent = 22;
                const depthStep = 16;
                int[] orderedCounters;
                for (int index = 0; index < cast(int) block.items.length; ++index)
                {
                    // Indented items keep their nesting depth so a sub-list
                    // sits under its parent rather than at the same left edge.
                    const depth = index < cast(int) block.itemDepths.length
                        ? block.itemDepths[index] : 0;
                    const markerX = depth * depthStep;
                    const indent = baseIndent + markerX;
                    const startIndex = c.items.length;
                    const itemTop = y;
                    dstring markerText;
                    if (block.type == BlockType.orderedList)
                    {
                        // Number each nesting level independently so a nested
                        // ordered list restarts at 1 (or its own start).
                        if (depth >= cast(int) orderedCounters.length)
                            orderedCounters.length = depth + 1;
                        const number = block.orderedStart + orderedCounters[depth];
                        ++orderedCounters[depth];
                        markerText = (to!dstring(number) ~ ".") ~ " ";
                    }
                    else
                        markerText = "- "d;
                    auto marker = shapeOne(markerText, bodyPx, false, false);
                    const itemHeight = composeRuns(c, block.itemFlowPieces[index],
                        lineWidth, itemTop, mdText, bodyPx, indent);
                    if (marker !is null && marker.lines.length > 0)
                    {
                        MdItem markerItem;
                        markerItem.kind = MdItemKind.text;
                        markerItem.layout = marker;
                        markerItem.x = markerX;
                        markerItem.y = itemTop;
                        markerItem.w = marker.lines[0].width;
                        markerItem.color = mdText;
                        markerItem.h = marker.lines[0].height;
                        c.items.insertInPlace(startIndex, markerItem);
                    }
                    y = itemTop + itemHeight;
                }
                if (isLast) trailingGap = blockGap(bodyPx);
                else y += blockGap(bodyPx);
                break;
            }
            case BlockType.table:
            {
                const cellPad = 8.0;
                const cellPadV = 4.0;
                const minColumn = 96.0;
                const cols = maxInt(1, block.tableColumns);
                const rows = cast(int) (block.tableCells.length /
                    cast(size_t) cols);
                if (rows == 0) break;

                // If readable columns cannot fit, show each row as labelled
                // fields. Squeezing every column to a few pixels makes words
                // flow one letter per line even with correct cell coordinates.
                if (lineWidth < cols * minColumn)
                {
                    const firstRow = rows > 1 ? 1 : 0;
                    foreach (row; firstRow .. rows)
                    {
                        const rowTop = y;
                        foreach (column; 0 .. cols)
                        {
                            auto label = block.tableCellPieces[column];
                            if (label.length > 0)
                            {
                                const height = composeRuns(c, label,
                                    maxInt(1, lineWidth - cast(int) cellPad),
                                    y + cellPadV, mdHeading, bodyPx, cellPad);
                                y += max(height, cast(double) bodyPx) + cellPadV;
                            }
                            if (row > 0)
                            {
                                auto value = block.tableCellPieces[
                                    row * cols + column];
                                if (value.length > 0)
                                {
                                    const height = composeRuns(c, value,
                                        maxInt(1, lineWidth - cast(int) cellPad),
                                        y, mdText, bodyPx, cellPad);
                                    y += max(height, cast(double) bodyPx) +
                                        cellPadV;
                                }
                            }
                        }
                        y += cellPadV;
                        MdItem divider;
                        divider.kind = MdItemKind.tableLine;
                        divider.x = 0;
                        divider.y = y - 1;
                        divider.w = lineWidth;
                        divider.h = 1;
                        divider.color = mdTableBorder;
                        c.items ~= divider;
                        if (y <= rowTop) y = rowTop + bodyPx;
                    }
                    if (isLast) trailingGap = blockGap(bodyPx);
                    else y += blockGap(bodyPx);
                    break;
                }

                // Size each column to its widest cell, then scale the set down
                // proportionally while keeping enough room for ordinary words.
                double[] columnWidth;
                columnWidth.length = cols;
                foreach (column; 0 .. cols)
                {
                    double natural = 0;
                    foreach (row; 0 .. rows)
                        natural = max(natural, runsWidth(block.tableCellPieces[
                            row * cols + column], bodyPx));
                    columnWidth[column] = max(minColumn,
                        natural + 2 * cellPad);
                }
                double totalWidth = 0;
                foreach (w; columnWidth) totalWidth += w;
                if (totalWidth > lineWidth && totalWidth > 0)
                {
                    const extra = totalWidth - minColumn * cols;
                    const available = lineWidth - minColumn * cols;
                    foreach (ref w; columnWidth)
                        w = minColumn + (extra > 0
                            ? (w - minColumn) * available / extra : 0);
                }

                double[] columnX;
                columnX.length = cols;
                double acc = 0;
                foreach (column; 0 .. cols)
                {
                    columnX[column] = acc;
                    acc += columnWidth[column];
                }
                const tableWidth = acc;

                const tableTop = y;
                double[] rowTops;
                foreach (row; 0 .. rows)
                {
                    rowTops ~= y;
                    const header = row == 0;
                    const textColor = header ? mdHeading : mdText;
                    double rowHeight = 0;
                    foreach (column; 0 .. cols)
                    {
                        auto cell = block.tableCellPieces[row * cols + column];
                        if (cell.length == 0) continue;
                        const contentWidth = max(1.0,
                            columnWidth[column] - 2 * cellPad);
                        double offset = 0;
                        const natural = runsWidth(cell, bodyPx);
                        if (natural < contentWidth)
                        {
                            const alignment = column < cast(int)
                                block.tableAlign.length
                                ? block.tableAlign[column] : ubyte(0);
                            if (alignment == cast(ubyte) TableAlign.center)
                                offset = (contentWidth - natural) / 2;
                            else if (alignment == cast(ubyte) TableAlign.right)
                                offset = contentWidth - natural;
                        }
                        const cellHeight = composeRuns(c, cell,
                            cast(int) (columnX[column] +
                                columnWidth[column] - cellPad),
                            y + cellPadV, textColor,
                            bodyPx, columnX[column] + cellPad + offset);
                        rowHeight = max(rowHeight, cellHeight);
                    }
                    if (rowHeight <= 0) rowHeight = bodyPx;
                    const recordHeight = rowHeight + 2 * cellPadV;
                    if (header)
                    {
                        MdItem background;
                        background.kind = MdItemKind.cellBackground;
                        background.x = 0;
                        background.y = y;
                        background.w = tableWidth;
                        background.h = recordHeight;
                        background.color = mdTableHeaderBg;
                        c.items ~= background;
                    }
                    y += recordHeight;
                }
                rowTops ~= y;
                const tableHeight = y - tableTop;

                // Grid: a horizontal rule at every row boundary, a vertical one
                // at every column boundary.
                foreach (row; 0 .. rows + 1)
                {
                    MdItem line;
                    line.kind = MdItemKind.tableLine;
                    line.x = 0;
                    line.y = rowTops[row] - (row == 0 ? 0 : 1);
                    line.w = tableWidth;
                    line.h = 1;
                    line.color = mdTableBorder;
                    c.items ~= line;
                }
                double boundary = 0;
                foreach (column; 0 .. cols)
                {
                    MdItem line;
                    line.kind = MdItemKind.tableLine;
                    line.x = boundary;
                    line.y = tableTop;
                    line.w = 1;
                    line.h = tableHeight;
                    line.color = mdTableBorder;
                    c.items ~= line;
                    boundary += columnWidth[column];
                }
                MdItem rightEdge;
                rightEdge.kind = MdItemKind.tableLine;
                rightEdge.x = tableWidth - 1;
                rightEdge.y = tableTop;
                rightEdge.w = 1;
                rightEdge.h = tableHeight;
                rightEdge.color = mdTableBorder;
                c.items ~= rightEdge;

                if (isLast) trailingGap = blockGap(bodyPx);
                else y += blockGap(bodyPx);
                break;
            }
            case BlockType.blockquote:
            {
                const indent = 14;
                const startIndex = c.items.length;
                const quoteTop = y;
                const quoteHeight = composeRuns(c, block.flowPieces, lineWidth,
                    quoteTop, mdQuote, bodyPx, indent);
                MdItem bar;
                bar.kind = MdItemKind.quoteBar;
                bar.x = 0;
                bar.y = quoteTop;
                bar.w = 3;
                bar.h = quoteHeight;
                bar.color = mdLink;
                c.items.insertInPlace(startIndex, bar);
                y = quoteTop + quoteHeight;
                if (isLast) trailingGap = blockGap(bodyPx);
                else y += blockGap(bodyPx);
                break;
            }
            case BlockType.rule:
            {
                MdItem item;
                item.kind = MdItemKind.rule;
                item.x = 0;
                item.y = y + 4;
                item.w = lineWidth;
                item.h = 1;
                item.color = mdRule;
                c.items ~= item;
                if (isLast) trailingGap = bodyPx;
                else y += bodyPx;
                break;
            }
            default:
                break;
        }
        version (MarkdownGcProbe)
        {
            gcProbeRunsAlloc = gcProbeNow() - gcMark;
            gcMark = gcProbeNow();
        }
    }
    // Do not paint an inline block cursor after the final glyph. It used the
    // exact glyph advance as its x coordinate, so letters with a right-side
    // overhang could be covered while streaming and appear cut off. The live
    // Thinking/token indicators already communicate that generation continues.
    c.trailingGap = trailingGap;
    c.height = y;
}

MdComposition composeMarkdown(MarkdownBlock[] blocks, int lineWidth,
    bool streaming)
{
    MdComposition result;
    composeMarkdownInto(result, blocks, lineWidth, streaming);
    return result;
}

unittest
{
    // Streaming used to append a solid block cursor at the exact advance of
    // the last glyph. Besides adding a synthetic text item, it could cover the
    // right edge of letters such as W/f/y until the stream settled.
    auto live = composeMarkdown(parseMarkdown("Final glyph W"), 400, true);
    auto settled = composeMarkdown(parseMarkdown("Final glyph W"), 400, false);
    assert(live.items.length == settled.items.length,
        "streaming composition added an overlapping cursor item");
}

/// Incrementally composes a growing markdown document at a fixed line width.
/// Each call takes the full (only ever appended) text; every block already
/// terminated by a blank line outside a fenced code block is parsed and
/// composed exactly once and cached, so a frame during streaming only pays for
/// the current block instead of the whole message. Call `reset` (or change the
/// width) to drop the cache; a width change rebuilds it automatically.
struct MarkdownComposer
{
    int width = -1;
    private size_t committedLen;
    private double committedHeight;
    // The committed prefix and the live tail share this buffer. `committedItems`
    // used to hold only the prefix and `compose` duplicated all of it into the
    // output on every streamed delta; a long reply therefore allocated and
    // copied its whole composed item list per frame.
    private MdItem[] committedItems;
    private size_t committedItemCount;
    private MdComposition partScratch;
    private MdComposition tailScratch;
    // Headroom for the growing tail. `committedItems.length` is the physical
    // buffer; only `committedItemCount` and the returned slice define the live
    // items. Growing a D array with `.length` after truncating it reallocates
    // even with spare capacity, which copied the whole prefix every frame.
    private static immutable size_t itemCapacitySlack = 1024;

    version (MarkdownGcProbe)
    {
        import core.memory : GC;
        size_t probeCapacity() const { return committedItems.capacity; }
        size_t probeCommitted() const { return committedItemCount; }
        size_t probeTail() const { return tailScratch.items.length; }
        size_t probeCommitAlloc;
        size_t probeTailAlloc;
        size_t probeParseAlloc;
        size_t probeComposeAlloc;
        size_t probeBufferAlloc;
        size_t probeAssignAlloc;
        size_t probeTailChars;
        size_t probeTailBlocks;
        size_t probeMaxTailAlloc;
        size_t probeBigTailCalls;
        size_t probeCommitCalls;
        private static size_t probeAllocNow()
        {
            return GC.stats.allocatedInCurrentThread;
        }
    }

    private void ensureItemCapacity(size_t needed)
    {
        if (committedItems.length >= needed) return;
        auto grown = needed + itemCapacitySlack;
        const halfAgain = committedItems.length + committedItems.length / 2;
        if (grown < halfAgain) grown = halfAgain;
        committedItems.length = grown;
    }

    // Drop references without releasing the reusable backing buffer.
    private void clearItemBuffer()
    {
        committedItems[] = MdItem.init;
    }

    void reset()
    {
        width = -1;
        committedLen = 0;
        committedHeight = 0;
        committedItemCount = 0;
        clearItemBuffer();
        partScratch.items.length = 0;
        tailScratch.items.length = 0;
    }

    void compose(ref MdComposition c, dstring text, int lineWidth,
        bool streaming)
    {
        version (MarkdownGcProbe) size_t probeMark = probeAllocNow();
        if (width != lineWidth)
        {
            width = lineWidth;
            committedLen = 0;
            committedHeight = 0;
            committedItemCount = 0;
            clearItemBuffer();
        }

        // Fold every complete block into the committed prefix exactly once.
        const commit = markdownCommitPoint(text, committedLen);
        if (commit > committedLen)
        {
            auto committedBlocks = parseMarkdown(text[committedLen .. commit]);
            composeMarkdownInto(partScratch, committedBlocks, lineWidth, false);
            foreach (ref item; partScratch.items) item.y += committedHeight;
            // Drop the previous tail, then extend the stable prefix in place.
            const prefixLength = committedItemCount + partScratch.items.length;
            ensureItemCapacity(prefixLength);
            committedItems[committedItemCount .. prefixLength] =
                partScratch.items[];
            committedItemCount = prefixLength;
            // Restore the gap the committed chunk omitted, because it is still
            // followed by the tail.
            committedHeight += partScratch.height + partScratch.trailingGap;
            committedLen = commit;
        }
        version (MarkdownGcProbe)
        {
            probeCommitAlloc = probeAllocNow() - probeMark;
            probeMark = probeAllocNow();
        }

        // Compose only the still-growing tail and place it below the prefix.
        version (MarkdownGcProbe) size_t parseMark = probeAllocNow();
        auto tailBlocks = parseMarkdown(text[committedLen .. $]);
        version (MarkdownGcProbe)
        {
            probeParseAlloc = probeAllocNow() - parseMark;
            parseMark = probeAllocNow();
        }
        composeMarkdownInto(tailScratch, tailBlocks, lineWidth, streaming);
        version (MarkdownGcProbe)
            probeComposeAlloc = probeAllocNow() - parseMark;
        foreach (ref item; tailScratch.items) item.y += committedHeight;
        const outputHeight = committedHeight + tailScratch.height;
        const outputCursorY = tailScratch.cursorY + committedHeight;
        version (MarkdownGcProbe)
        {
            probeTailAlloc = probeAllocNow() - probeMark;
            probeTailChars = text.length - committedLen;
            probeTailBlocks = tailBlocks.length;
            if (probeTailAlloc > probeMaxTailAlloc)
                probeMaxTailAlloc = probeTailAlloc;
            if (probeTailAlloc > 65536)
                ++probeBigTailCalls;
            if (commit > committedLen)
                ++probeCommitCalls;
            probeMark = probeAllocNow();
        }
        const totalLength = committedItemCount + tailScratch.items.length;
        ensureItemCapacity(totalLength);
        committedItems[committedItemCount .. totalLength] = tailScratch.items[];
        version (MarkdownGcProbe)
        {
            probeBufferAlloc = probeAllocNow() - probeMark;
            probeMark = probeAllocNow();
        }
        // Live streaming owns the buffer until its next delta. A settled
        // composition may be retained by the shared layout cache, so hand the
        // buffer over and detach: copying it instead made every settled
        // composition duplicate its whole item array.
        c.items = committedItems[0 .. totalLength];
        if (!streaming)
        {
            committedItems = null;
            committedItemCount = 0;
            committedLen = 0;
            committedHeight = 0;
        }
        version (MarkdownGcProbe)
            probeAssignAlloc = probeAllocNow() - probeMark;
        c.height = outputHeight;
        c.cursorX = tailScratch.cursorX;
        c.cursorY = outputCursorY;
        c.cursorPx = tailScratch.cursorPx;
        c.trailingGap = tailScratch.trailingGap;
    }
}

/// Paint every markdown background - code-block panels, inline-code pills,
/// quote bars, rules and table cells - without drawing any glyph. Split from
/// `paintMarkdownGlyphs` so a caller can draw a text-selection highlight in
/// between: an opaque code-block panel would otherwise hide a highlight that
/// was painted before the whole composition.
void paintMarkdownBackgrounds(ref Canvas canvas, ref MdComposition c, int dx,
    int dy)
{
    // Paint every background before any glyph. An inline-code run is composed
    // of several MdItem text segments, and each segment paints a padded pill
    // background (item.x - 3, width + 6). If a segment's background were
    // painted immediately before its own glyphs, the next segment's left
    // overhang would erase the right side of the previous segment's final
    // glyph (for example the "X" in `SYNTAX`).
    foreach (item; c.items)
    {
        switch (item.kind)
        {
            case MdItemKind.text:
                if (item.layout !is null && item.codePill &&
                    item.layout.lines.length == 1)
                {
                    canvas.fillRoundedRect(Rect(cast(int)(dx + item.x) - 3,
                        cast(int)(dy + item.y), cast(int)(item.w + 6),
                        cast(int) item.h), 4, mdCodeBg);
                }
                break;
            case MdItemKind.panel:
                canvas.fillRoundedRect(Rect(cast(int)(dx + item.x),
                    cast(int)(dy + item.y), cast(int) item.w,
                    cast(int) item.h), 8, item.color);
                break;
            case MdItemKind.quoteBar:
                canvas.fillRect(Rect(cast(int)(dx + item.x),
                    cast(int)(dy + item.y), cast(int) item.w,
                    cast(int) item.h), item.color);
                break;
            case MdItemKind.rule:
                canvas.fillRect(Rect(cast(int)(dx + item.x),
                    cast(int)(dy + item.y), cast(int) item.w,
                    cast(int) item.h), item.color);
                break;
            case MdItemKind.cellBackground:
            case MdItemKind.tableLine:
                canvas.fillRect(Rect(cast(int)(dx + item.x),
                    cast(int)(dy + item.y), cast(int) item.w,
                    cast(int) item.h), item.color);
                break;
            default:
                break;
        }
    }
}

/// Paint every markdown glyph (and its underline / strikethrough). Separate
/// from `paintMarkdownBackgrounds` so a selection highlight can be layered
/// over the backgrounds but under the text.
void paintMarkdownGlyphs(ref Canvas canvas, ref MdComposition c, int dx,
    int dy)
{
    foreach (item; c.items)
    {
        if (item.kind != MdItemKind.text || item.layout is null) continue;
        if (item.clipText)
        {
            // The first glyph can extend slightly left of its logical origin
            // (italic bearings and antialiasing). Give only the first code-line
            // segment a two-pixel ink margin; continuation segments stay
            // strictly clipped so text from the previous segment cannot leak.
            const firstSegment = !item.textContinuation &&
                item.x >= item.clipX - 0.01;
            const bleed = firstSegment ? 2 : 0;
            auto clipped = canvas.clipped(Rect(
                cast(int)(dx + item.clipX) - bleed, cast(int)(dy + item.y),
                cast(int) item.clipW + bleed * 2,
                cast(int) ceil(item.h)));
            clipped.drawLayout(Point(cast(int)(dx + item.x),
                cast(int)(dy + item.y)), item.layout, item.color);
        }
        else
            canvas.drawLayout(Point(cast(int)(dx + item.x),
                cast(int)(dy + item.y)), item.layout, item.color);
        if (item.underline && item.layout.lines.length == 1)
        {
            const line = item.layout.lines[0];
            canvas.drawLine(Point(cast(int)(dx + item.x),
                cast(int)(dy + item.y + line.ascent + 1)),
                Point(cast(int)(dx + item.x + item.w),
                cast(int)(dy + item.y + line.ascent + 1)),
                item.color, 1);
        }
        if (item.strike && item.layout.lines.length == 1)
        {
            const line = item.layout.lines[0];
            const midY = cast(int)(dy + item.y + line.ascent * 0.55);
            canvas.drawLine(Point(cast(int)(dx + item.x), midY),
                Point(cast(int)(dx + item.x + item.w), midY),
                item.color, 1);
        }
    }
}

/// Convenience: paint a composition's backgrounds then its glyphs. Callers
/// that interleave a selection highlight use the two halves directly.
void paintMarkdown(ref Canvas canvas, ref MdComposition c, int dx, int dy)
{
    paintMarkdownBackgrounds(canvas, c, dx, dy);
    paintMarkdownGlyphs(canvas, c, dx, dy);
}

unittest
{
    // CommonMark forbids intraword underscore emphasis, so identifiers must
    // survive parsing untouched rather than turning into italics.
    foreach (run; parseMarkdown("use snake_case and file_name here"d)[0].runs)
        assert(run.style == InlineStyle.text,
            "an intraword underscore created emphasis");

    bool sawItalic;
    foreach (run; parseMarkdown("an _emphasised_ word"d)[0].runs)
        if (run.style == InlineStyle.italic) sawItalic = true;
    assert(sawItalic, "underscore emphasis stopped working");

    bool sawStrike;
    foreach (run; parseMarkdown("~~done~~"d)[0].runs)
        if (run.strike) sawStrike = true;
    assert(sawStrike, "~~strikethrough~~ did not parse");
}

unittest
{
    // A nested bullet keeps its depth so it can render indented.
    auto blocks = parseMarkdown("- parent\n  - child\n"d);
    assert(blocks.length == 1, "nested bullets should form one list block");
    assert(blocks[0].itemDepths.length == 2, "missing per-item depth");
    assert(blocks[0].itemDepths[0] == 0 && blocks[0].itemDepths[1] == 1,
        "nested bullet depth was not recorded");
}

unittest
{
    // Bare local paths in prose become link runs whose target is the path, so
    // the message context menu can offer "Open file" / "Open folder" on them.
    {
    auto blocks = parseMarkdown(
        "see source/app.d and C:/work/src and ../notes/todo.md"d);
    string[] linked;
    foreach (run; blocks[0].runs)
        if (run.style == InlineStyle.link && run.target.length > 0)
            linked ~= to!string(run.text);
    assert(linked.length == 3, "local paths were not autolinked: " ~
        to!string(linked));
    assert(linked[0] == "source/app.d" &&
        linked[1] == "C:/work/src" &&
        linked[2] == "../notes/todo.md",
        "autolinked paths must keep their exact text");
    foreach (run; blocks[0].runs)
        if (run.style == InlineStyle.link)
            assert(run.text == run.target,
                "a local-path link must target the path it shows");
    }

    // Ordinary slash-bearing prose must not become a link.
    foreach (run; parseMarkdown(
        "and/or 24/7 TCP/IP Position/size/coordinates " ~
        "block/inline/float/absolute client/scroll/page #9/#11/#14/#29"d)[0].runs)
        assert(run.style != InlineStyle.link,
            "prose slashes were mistaken for a path");

    // A URL stays an ordinary link and never gains local-path handling.
    foreach (run; parseMarkdown("https://example.com/a/b"d)[0].runs)
        if (run.style == InlineStyle.link)
            assert(to!string(run.target) == "https://example.com/a/b",
                "a URL must not be rewritten as a local path");

    // A `:line:col` diagnostic suffix is trimmed off the link text.
    {
    auto blocks = parseMarkdown("boom at C:/work/main.d:42:7 here"d);
    bool sawTrimmed;
    foreach (run; blocks[0].runs)
        if (run.style == InlineStyle.link)
        {
            assert(to!string(run.text) == "C:/work/main.d",
                "the diagnostic line suffix must be trimmed: " ~
                to!string(run.text));
            sawTrimmed = true;
        }
    assert(sawTrimmed, "the diagnostic path was not autolinked");
    }

    // Authored links and inline code keep their own meaning.
    foreach (run; parseMarkdown("[app](./source/app.d)"d)[0].runs)
        if (run.style == InlineStyle.link)
            assert(to!string(run.target) == "./source/app.d");

    // An inline code span that is nothing but a path still carries its target,
    // so right-clicking `` `source/app.d` `` offers Open file / Open folder,
    // while the run stays code-styled. A span with other content stays plain.
    {
    bool sawCodePath;
    foreach (run; parseMarkdown("`source/app.d`"d)[0].runs)
    {
        assert(run.style == InlineStyle.code,
            "a path code span must stay code-styled");
        if (to!string(run.text) == "source/app.d")
        {
            assert(to!string(run.target) == "source/app.d",
                "a path code span must carry the path as its target");
            sawCodePath = true;
        }
    }
    assert(sawCodePath, "the path code span lost its text");
    foreach (run; parseMarkdown("`glob *.d here`"d)[0].runs)
        assert(run.target.length == 0,
            "a code span with prose must not become a path link");
    }
}

unittest
{
    // A GFM table parses into a table block with its column alignment.
    auto blocks = parseMarkdown(
        "| Name | Value |\n|:-----|------:|\n| a | 1 |\n| b | 2 |\n"d);
    assert(blocks.length == 1 && blocks[0].type == BlockType.table,
        "a GFM table did not parse into a table block");
    assert(blocks[0].tableColumns == 2, "table column count was not recorded");
    assert(blocks[0].tableCells.length == 6,
        "table header and body rows were not collected");
    assert(blocks[0].tableAlign.length == 2 &&
        blocks[0].tableAlign[0] == cast(ubyte) TableAlign.left &&
        blocks[0].tableAlign[1] == cast(ubyte) TableAlign.right,
        "column alignment markers were not parsed");

    int grid;
    int headers;
    int texts;
    auto composition = composeMarkdown(blocks, 500, false);
    foreach (item; composition.items)
    {
        if (item.kind == MdItemKind.tableLine) ++grid;
        else if (item.kind == MdItemKind.cellBackground) ++headers;
        else if (item.kind == MdItemKind.text) ++texts;
    }
    assert(headers == 1, "the table header lost its background");
    assert(grid >= 3, "the table grid was not composed");
    assert(texts >= 6, "table cell text was not composed");

    // A lone pipe row without a delimiter row stays a paragraph.
    auto plain = parseMarkdown("| just | text |\n"d);
    assert(plain.length == 1 && plain[0].type == BlockType.paragraph,
        "a lone pipe row was misparsed as a table");
}
