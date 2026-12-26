module aurorahost.module_markdown;

import aurorahost.ui_module_abi : ModuleAlignment;

/// Lightweight inline and block parsing for module views. Rendering, fonts,
/// colors, hit targets and link activation remain under the widget's control.
enum RunStyle { normal, bold, italic, code, link }

struct TextRun
{
    string text;
    RunStyle style;
    string target;
}

private void addRun(ref TextRun[] runs, string text, RunStyle style,
    string target = "")
{
    if (text.length == 0)
        return;
    if (runs.length > 0 && runs[$ - 1].style == RunStyle.normal && style == RunStyle.normal)
    {
        runs[$ - 1].text ~= text;
        return;
    }
    runs ~= TextRun(text, style, target);
}

TextRun[] parseInline(string value)
{
    import std.string : indexOf;
    TextRun[] runs;
    size_t index;
    size_t normalStart;
    while (index < value.length)
    {
        if (value[index] == '*' && index + 1 < value.length && value[index + 1] == '*')
        {
            const end = value[index + 2 .. $].indexOf("**");
            if (end >= 0)
            {
                addRun(runs, value[normalStart .. index], RunStyle.normal);
                addRun(runs, value[index + 2 .. index + 2 + end], RunStyle.bold);
                index += end + 4;
                normalStart = index;
                continue;
            }
        }
        if (value[index] == '`')
        {
            const end = value[index + 1 .. $].indexOf('`');
            if (end >= 0)
            {
                addRun(runs, value[normalStart .. index], RunStyle.normal);
                addRun(runs, value[index + 1 .. index + 1 + end], RunStyle.code);
                index += end + 2;
                normalStart = index;
                continue;
            }
        }
        if (value[index] == '*' || value[index] == '_')
        {
            const marker = value[index];
            const end = value[index + 1 .. $].indexOf(marker);
            if (end >= 0)
            {
                addRun(runs, value[normalStart .. index], RunStyle.normal);
                addRun(runs, value[index + 1 .. index + 1 + end], RunStyle.italic);
                index += end + 2;
                normalStart = index;
                continue;
            }
        }
        if (value[index] == '[')
        {
            const close = value[index + 1 .. $].indexOf(']');
            if (close >= 0 && index + 1 + close + 1 < value.length &&
                value[index + 1 + close + 1] == '(')
            {
                const end = value[index + 1 + close + 2 .. $].indexOf(')');
                if (end >= 0)
                {
                    addRun(runs, value[normalStart .. index], RunStyle.normal);
                    addRun(runs, value[index + 1 .. index + 1 + close], RunStyle.link,
                        value[index + 1 + close + 2 ..
                            index + 1 + close + 2 + end]);
                    index += close + end + 4;
                    normalStart = index;
                    continue;
                }
            }
        }
        ++index;
    }
    addRun(runs, value[normalStart .. index], RunStyle.normal);
    return runs;
}

string[] tokensOf(string value)
{
    string[] result;
    size_t start;
    foreach (index, character; value)
    {
        if (character == ' ')
        {
            if (index > start)
                result ~= value[start .. index];
            result ~= " ";
            start = index + 1;
        }
    }
    if (start < value.length)
        result ~= value[start .. $];
    return result;
}

private bool isTableRow(string line)
{
    import std.string : indexOf;
    return line.indexOf('|') >= 0;
}

string[] tableCells(string line)
{
    import std.string : strip, startsWith, endsWith, split;
    string value = line.strip;
    if (value.startsWith("|"))
        value = value[1 .. $];
    if (value.endsWith("|"))
        value = value[0 .. $ - 1];
    string[] cells;
    foreach (cell; value.split("|"))
        cells ~= cell.strip;
    return cells;
}

private bool isTableDelimiter(string line)
{
    import std.string : startsWith, endsWith;
    string[] cells = tableCells(line);
    if (cells.length == 0)
        return false;
    foreach (cell; cells)
    {
        auto value = cell;
        if (value.startsWith(":"))
            value = value[1 .. $];
        if (value.endsWith(":"))
            value = value[0 .. $ - 1];
        if (value.length == 0)
            return false;
        foreach (character; value)
            if (character != '-')
                return false;
    }
    return true;
}

private ModuleAlignment tableAlignment(string cell)
{
    import std.string : startsWith, endsWith;
    const left = cell.startsWith(":");
    const right = cell.endsWith(":");
    if (left && right)
        return ModuleAlignment.center;
    if (right)
        return ModuleAlignment.right;
    return ModuleAlignment.left;
}

string fencedCode(string value)
{
    import std.array : join;
    string[] lines;
    foreach (block; markdownBlocks(value))
        if (block.kind == BlockKind.code)
            lines ~= block.lines;
    return lines.join("\n");
}

enum BlockKind { paragraph, code, table, heading, bullet, quote, rule }

struct MarkdownBlock
{
    BlockKind kind;
    string text;
    string[] lines;
    ModuleAlignment[] alignments;
    int level;
}

MarkdownBlock[] markdownBlocks(string value)
{
    import std.string : splitLines, strip, startsWith;
    MarkdownBlock[] blocks;
    string paragraph;
    string[] codeLines;
    bool inCode;

    void flushParagraph()
    {
        if (paragraph.length == 0)
            return;
        blocks ~= MarkdownBlock(BlockKind.paragraph, paragraph);
        paragraph = "";
    }

    const lines = value.splitLines;
    for (size_t lineIndex = 0; lineIndex < lines.length; ++lineIndex)
    {
        const line = lines[lineIndex];
        const trimmed = line.strip;
        if (trimmed.startsWith("```") || trimmed.startsWith("~~~"))
        {
            flushParagraph();
            if (!inCode)
            {
                inCode = true;
            }
            else
            {
                blocks ~= MarkdownBlock(BlockKind.code, null, codeLines);
                inCode = false;
                codeLines = null;
            }
            continue;
        }
        if (inCode)
        {
            codeLines ~= line;
            continue;
        }
        if (trimmed.length == 0)
        {
            flushParagraph();
            continue;
        }
        if (isTableRow(trimmed) && lineIndex + 1 < lines.length &&
            isTableDelimiter(lines[lineIndex + 1].strip))
        {
            flushParagraph();
            ModuleAlignment[] alignments;
            foreach (cell; tableCells(lines[lineIndex + 1].strip))
                alignments ~= tableAlignment(cell);
            string[] tableRows;
            tableRows ~= trimmed;
            size_t next = lineIndex + 2;
            while (next < lines.length && isTableRow(lines[next]) &&
                lines[next].strip.length > 0)
            {
                tableRows ~= lines[next].strip;
                ++next;
            }
            blocks ~= MarkdownBlock(BlockKind.table, null, tableRows, alignments);
            lineIndex = next - 1;
            continue;
        }
        if (trimmed.startsWith("#"))
        {
            flushParagraph();
            int level;
            while (level < trimmed.length && trimmed[level] == '#')
                ++level;
            const title = trimmed[level .. $].strip;
            blocks ~= MarkdownBlock(BlockKind.heading, title, null, null, level);
            continue;
        }
        if (trimmed.startsWith("- ") || trimmed.startsWith("* "))
        {
            flushParagraph();
            blocks ~= MarkdownBlock(BlockKind.bullet, trimmed[2 .. $]);
            continue;
        }
        if (trimmed.startsWith("> "))
        {
            flushParagraph();
            blocks ~= MarkdownBlock(BlockKind.quote, trimmed[2 .. $]);
            continue;
        }
        if (trimmed == "---" || trimmed == "***")
        {
            flushParagraph();
            blocks ~= MarkdownBlock(BlockKind.rule);
            continue;
        }
        if (paragraph.length > 0)
            paragraph ~= " ";
        paragraph ~= trimmed;
    }
    flushParagraph();
    if (inCode)
        blocks ~= MarkdownBlock(BlockKind.code, null, codeLines);
    return blocks;
}

unittest
{
    const runs = parseInline("hello **bold** *em* `inline` [link](https://example.org)!");
    assert(runs.length == 9 && runs[0].text == "hello " && runs[1].style == RunStyle.bold);
    assert(runs[3].style == RunStyle.italic && runs[5].style == RunStyle.code);
    assert(runs[7].target == "https://example.org" && runs[8].text == "!");
    assert(parseInline("*unfinished")[0].text == "*unfinished");
    const doc = "# Title\n\n- item\n> quote\n|a|b|\n|:--|--:|\n|c|d|\n~~~d\nx\n~~~";
    const blocks = markdownBlocks(doc);
    assert(blocks.length == 5 && blocks[0].kind == BlockKind.heading);
    assert(blocks[1].kind == BlockKind.bullet && blocks[2].kind == BlockKind.quote);
    assert(blocks[3].alignments == [ModuleAlignment.left, ModuleAlignment.right]);
    assert(blocks[3].lines == ["|a|b|", "|c|d|"] && fencedCode(doc) == "x");
    assert(fencedCode("```d\nstreaming") == "streaming");
}
