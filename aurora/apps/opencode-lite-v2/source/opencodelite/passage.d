module opencodelite.passage;

import aurorahost.module_markdown : BlockKind, markdownBlocks, parseInline, tableCells;
import opencodelite.messages : LiteMessage;
import std.array : appender, join;
import std.string : CaseSensitive, indexOf;

/// Byte offsets refer to the displayed body, without Markdown markers,
/// collapsed reasoning, tool output or message controls.
struct Passage
{
    string message;
    size_t start, end;
}

string displayedText(string markdown)
{
    auto result = appender!string();
    foreach (i, ref block; markdownBlocks(markdown))
    {
        if (i) result.put('\n');
        final switch (block.kind)
        {
            case BlockKind.code:
                result.put(block.lines.join("\n"));
                break;
            case BlockKind.table:
                foreach (row, line; block.lines)
                {
                    if (row) result.put('\n');
                    result.put(tableCells(line).join("\t"));
                }
                break;
            case BlockKind.rule:
                break;
            case BlockKind.paragraph:
            case BlockKind.bullet:
            case BlockKind.heading:
            case BlockKind.quote:
                foreach (run; parseInline(block.text)) result.put(run.text);
                break;
        }
    }
    return result.data;
}

/// Ignore case without indexing into a lowercased copy. Folding a Unicode
/// character can change its byte length, while the selection uses the original.
Passage[] findPassages(in LiteMessage[] messages, string query)
{
    import std.utf : decode;
    if (!query.length) return null;
    size_t chars;
    foreach (dchar unused; query) ++chars;
    auto matches = appender!(Passage[])();
    foreach (ref message; messages)
    {
        if (!message.content.length) continue;
        const body = displayedText(message.content);
        size_t offset;
        while (offset < body.length)
        {
            const found = body[offset .. $].indexOf(query, CaseSensitive.no);
            if (found < 0) break;
            const start = offset + found;
            offset = start;
            foreach (_; 0 .. chars)
            {
                if (offset >= body.length) break;
                decode(body, offset);
            }
            matches.put(Passage(message.id, start, offset));
        }
    }
    return matches.data;
}
