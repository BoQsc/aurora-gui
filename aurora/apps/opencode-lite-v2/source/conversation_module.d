module conversation_module;

import aurorahost.ui_module_abi;
import opencodelite.settings : LiteSettings, loadSettings;
import opencodelite.store : LiteMessage, LiteSession, SessionStore, loadStore,
    sessionIndex, sessionsPath;
import std.algorithm : canFind, max, min;
import std.conv : to;
import std.datetime : SysTime;
import std.file : exists, timeLastModified;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : endsWith, fromStringz, indexOf, lastIndexOf, split,
    splitLines, startsWith, strip, toStringz;
import std.utf : toUTF8;

private enum int Normal = 0;
private enum int Bold = 1;
private enum int Italic = 2;
private enum int Code = 3;
private enum int Link = 4;

version (ConversationProbe)
    private enum bool probeBuild = true;
else
    private enum bool probeBuild = false;

private struct TextRun
{
    string text;
    int style;
    string target;
}

private struct Hit
{
    int kind; // 1 thinking, 2 latest, 3 menu, 4 message, 5 link, 6 starter
    int x, y, width, height;
    string data;
}

private struct MenuEntry
{
    string label;
    string copy;
}

private enum int MessageGap = 16;
private enum int MaxContentWidth = 920;

private __gshared const(HostApi)* host;
private __gshared SessionStore store;
private __gshared string activeId;
private __gshared SysTime storeStamp;
private __gshared int scrollY;
private __gshared bool follow = true;
private __gshared string[] expanded;
private __gshared string stateText;
private __gshared Hit[] hits;
private __gshared bool menuOpen;
private __gshared int menuX;
private __gshared int menuY;
private __gshared MenuEntry[] menu;

private uint color(string name, uint fallback)
{
    if (host !is null && host.color !is null)
    {
        const value = host.color(cast(void*) host.context, name.ptr);
        if (value != 0)
            return value;
    }
    return fallback;
}

private void log(string message)
{
    if (host !is null && host.log !is null)
        host.log(cast(void*) host.context, toStringz(message));
}

private void copy(string text)
{
    if (host !is null && host.copyText !is null && text.length > 0)
        host.copyText(cast(void*) host.context, toStringz(text));
}

private void measure(CanvasApi* canvas, string text, int pixelSize,
    int maxWidth, int wrap, int role, out int width, out int height)
{
    width = 0;
    height = pixelSize + 4;
    if (canvas is null || canvas.measureText is null || text.length == 0)
        return;
    canvas.measureText(canvas.context, toStringz(text), pixelSize, maxWidth,
        wrap, role, &width, &height);
}

private void text(CanvasApi* canvas, int x, int y, int width, int height,
    string value, uint argb, int pixelSize, ModuleAlignment alignment,
    int wrap = 0,
    int role = 0)
{
    if (canvas is null || canvas.text is null || value.length == 0)
        return;
    canvas.text(canvas.context, x, y, width, height, toStringz(value), argb,
        pixelSize, cast(int) alignment, wrap, role);
}

private bool isExpanded(string id)
{
    return expanded.canFind(id);
}

private void toggleExpanded(string id)
{
    foreach (index, value; expanded)
        if (value == id)
        {
            expanded = expanded[0 .. index] ~ expanded[index + 1 .. $];
            return;
        }
    expanded ~= id;
}

private LiteMessage[] activeMessages()
{
    const index = sessionIndex(store, activeId);
    if (index < 0)
        return null;
    return store.sessions[cast(size_t) index].messages;
}

private bool reloadStore(bool force = false)
{
    const path = sessionsPath();
    if (!exists(path))
        return false;
    SysTime stamp;
    try
        stamp = timeLastModified(path);
    catch (Exception)
        return false;
    if (!force && stamp == storeStamp)
        return false;
    storeStamp = stamp;
    try
    {
        auto next = loadStore();
        store = next;
        if (activeId.length == 0 || sessionIndex(store, activeId) < 0)
            activeId = store.activeId;
        return true;
    }
    catch (Exception error)
    {
        log("conversation store reload failed: " ~ error.msg);
        return false;
    }
}

private string shortStamp(string value)
{
    const space = value.lastIndexOf(' ');
    return space >= 0 && space + 1 < value.length ? value[space + 1 .. $] :
        value;
}

private void addHit(int kind, int x, int y, int width, int height,
    string data = "")
{
    if (width <= 0 || height <= 0)
        return;
    hits ~= Hit(kind, x, y, width, height, data);
}

private bool hitContains(const Hit hit, int x, int y)
{
    return x >= hit.x && y >= hit.y && x < hit.x + hit.width &&
        y < hit.y + hit.height;
}

private void requestCursor(int kind)
{
    if (host !is null && host.setCursor !is null)
        host.setCursor(cast(void*) host.context, kind);
}

private void updateCursor(int x, int y)
{
    foreach (hit; hits)
        if ((hit.kind == 1 || hit.kind == 2 || hit.kind == 3 ||
            hit.kind == 5 || hit.kind == 6) && hitContains(hit, x, y))
        {
            requestCursor(1);
            return;
        }
    requestCursor(0);
}

private void paintEmptyState(CanvasApi* canvas, int width, int height)
{
    const settings = loadSettings();
    const workspace = settings.workspace.strip;
    string summarizeNote = "Choose a workspace";
    if (workspace.length > 0 && exists(workspace))
        summarizeNote = settings.toolsOn
            ? "Summarize workspace files" : "Enable Tools to use";
    const blockWidth = min(720, max(240, width - 48));
    const left = (width - blockWidth) / 2;
    const gap = 12;
    const buttonWidth = max(120, (blockWidth - gap * 2) / 3);
    const buttonHeight = 66;
    const top = max(24, (height - 160) / 2);
    canvas.fillRect(canvas.context, left + blockWidth / 2 - 24, top,
        48, 2, color("$accent", 0xff4f8cff));
    text(canvas, left, top + 14, blockWidth, 30, "Start a conversation",
        color("$text", 0xffe8ecf4), 22, ModuleAlignment.center);
    text(canvas, left, top + 48, blockWidth, 22,
        "Ask a question, or pick a starter below.",
        color("$muted", 0xff8b94a7), 13, ModuleAlignment.center);
    string[] titles = ["Explain this code", "Draft a plan",
        "Summarize a file"];
    string[] notes = ["Paste or reference code", "Turn a goal into steps",
        summarizeNote];
    string[] actions = ["starter-prompt:Explain this code",
        "starter-prompt:Draft a plan", "starter-prompt:Summarize this file"];
    const buttonY = top + 88;
    foreach (index; 0 .. 3)
    {
        const x = left + index * (buttonWidth + gap);
        canvas.roundedRect(canvas.context, x, buttonY, buttonWidth,
            buttonHeight, 10, color("$panelRaised", 0xff151b25),
            color("$border", 0xff3a3a45), 1);
        text(canvas, x + 6, buttonY + 12, buttonWidth - 12, 20, titles[index],
            color("$text", 0xffe8ecf4), 13, ModuleAlignment.center);
        text(canvas, x + 6, buttonY + 36, buttonWidth - 12, 18, notes[index],
            color("$muted", 0xff8b94a7), 11, ModuleAlignment.center);
        addHit(6, x, buttonY, buttonWidth, buttonHeight, actions[index]);
    }
}

private void addRun(ref TextRun[] runs, string text, int style,
    string target = "")
{
    if (text.length == 0)
        return;
    if (runs.length > 0 && runs[$ - 1].style == Normal && style == Normal)
    {
        runs[$ - 1].text ~= text;
        return;
    }
    runs ~= TextRun(text, style, target);
}

private TextRun[] parseInline(string value)
{
    TextRun[] runs;
    size_t index;
    string normal;
    while (index < value.length)
    {
        if (value[index .. $].startsWith("**"))
        {
            const end = value[index + 2 .. $].indexOf("**");
            if (end >= 0)
            {
                addRun(runs, normal, Normal);
                normal = "";
                addRun(runs, value[index + 2 .. index + 2 + end], Bold);
                index += end + 4;
                continue;
            }
        }
        if (value[index] == '`')
        {
            const end = value[index + 1 .. $].indexOf('`');
            if (end >= 0)
            {
                addRun(runs, normal, Normal);
                normal = "";
                addRun(runs, value[index + 1 .. index + 1 + end], Code);
                index += end + 2;
                continue;
            }
        }
        if (value[index] == '*' || value[index] == '_')
        {
            const marker = value[index];
            const end = value[index + 1 .. $].indexOf(marker);
            if (end >= 0)
            {
                addRun(runs, normal, Normal);
                normal = "";
                addRun(runs, value[index + 1 .. index + 1 + end], Italic);
                index += end + 2;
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
                    addRun(runs, normal, Normal);
                    normal = "";
                    addRun(runs, value[index + 1 .. index + 1 + close], Link,
                        value[index + 1 + close + 2 ..
                            index + 1 + close + 2 + end]);
                    index += close + end + 4;
                    continue;
                }
            }
        }
        normal ~= value[index];
        ++index;
    }
    addRun(runs, normal, Normal);
    return runs;
}

private uint runColor(int style, uint baseColor)
{
    switch (style)
    {
        case Bold:
            return color("$boldText", 0xfff4f4f8);
        case Italic:
            return color("$softText", 0xffb8b8c4);
        case Code:
            return color("$codeText", 0xff9fe8c8);
        case Link:
            return color("$link", 0xff8b7cf6);
        default:
            return baseColor;
    }
}

private string[] tokensOf(string value)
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

private int renderRuns(CanvasApi* canvas, TextRun[] runs, int x0, int y0,
    int width, int pixelSize, uint baseColor, bool draw)
{
    int x = x0;
    int y = y0;
    const lineHeight = pixelSize + 6;
    int spaceWidth;
    int spaceHeight;
    measure(canvas, " ", pixelSize, 0, 0, 0, spaceWidth, spaceHeight);
    foreach (run; runs)
    {
        foreach (token; tokensOf(run.text))
        {
            int tokenWidth;
            int tokenHeight;
            measure(canvas, token, pixelSize, 0, 0, run.style == Code ? 1 : 0,
                tokenWidth, tokenHeight);
            if (token == " ")
            {
                if (x > x0)
                    x += spaceWidth;
                continue;
            }
            if (x > x0 && x + tokenWidth > x0 + width)
            {
                x = x0;
                y += lineHeight;
            }
            if (draw)
            {
                if (run.style == Code)
                    canvas.roundedRect(canvas.context, x - 2, y, tokenWidth + 4,
                        lineHeight, 3, color("$codeBg", 0xff1e2a24),
                        color("$codeBg", 0xff1e2a24), 1);
                const foreground = runColor(run.style, baseColor);
                text(canvas, x, y, tokenWidth, lineHeight, token,
                    foreground, pixelSize, ModuleAlignment.left, 0,
                    run.style == Code ? 1 : 0);
                if (run.style == Link)
                {
                    // The text callback has no underline option; draw a subtle
                    // rule under the token instead.
                    canvas.fillRect(canvas.context, x, y + lineHeight - 2,
                        tokenWidth, 1, foreground);
                    if (run.target.length > 0)
                        addHit(5, x, y, tokenWidth, lineHeight, run.target);
                }
            }
            x += tokenWidth;
        }
    }
    return y + lineHeight - y0;
}

private int renderCode(CanvasApi* canvas, string[] lines, int x, int y,
    int width, bool draw)
{
    const pad = 10;
    const lineHeight = 18;
    const height = pad * 2 + cast(int) lines.length * lineHeight;
    if (draw)
        canvas.roundedRect(canvas.context, x, y, width, height, 6,
            color("$codeBg", 0xff1e2a24),
            color("$border", 0xff3a3a45), 1);
    foreach (index, line; lines)
        if (draw)
            text(canvas, x + pad, y + pad + cast(int) index * lineHeight,
                width - pad * 2, lineHeight, line,
                color("$codeText", 0xff9fe8c8), 13, ModuleAlignment.left, 0, 1);
    return height + 8;
}

private bool isTableRow(string line)
{
    return line.indexOf('|') >= 0;
}

private string[] tableCells(string line)
{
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
    const left = cell.startsWith(":");
    const right = cell.endsWith(":");
    if (left && right)
        return ModuleAlignment.center;
    if (right)
        return ModuleAlignment.right;
    return ModuleAlignment.left;
}

private int renderTable(CanvasApi* canvas, string[] rows,
    ModuleAlignment[] alignments, int x, int y, int width, int pixelSize,
    uint baseColor, bool draw)
{
    int columns;
    foreach (row; rows)
        columns = max(columns, cast(int) tableCells(row).length);
    if (columns == 0)
        return 0;
    const rowHeight = 24;
    const columnWidth = max(48, width / columns);
    const height = cast(int) rows.length * rowHeight + 2;
    if (draw)
        canvas.roundedRect(canvas.context, x, y, width, height, 5,
            color("$codePanel", 0xff1a1a20),
            color("$border", 0xff3a3a45), 1);
    foreach (rowIndex, row; rows)
    {
        const top = y + 1 + cast(int) rowIndex * rowHeight;
        const cells = tableCells(row);
        if (draw && rowIndex == 0)
            canvas.fillRect(canvas.context, x + 1, top, width - 2, rowHeight,
                color("$codeBg", 0xff1e2a24));
        if (draw && rowIndex > 0)
            canvas.fillRect(canvas.context, x + 1, top, width - 2, 1,
                color("$border", 0xff3a3a45));
        foreach (columnIndex; 0 .. columns)
        {
            const left = x + 1 + cast(int) columnIndex * columnWidth;
            if (draw && columnIndex > 0)
                canvas.fillRect(canvas.context, left, top, 1, rowHeight,
                    color("$border", 0xff3a3a45));
            if (columnIndex >= cells.length)
                continue;
            const alignment = columnIndex < alignments.length
                ? alignments[cast(size_t) columnIndex] : ModuleAlignment.left;
            if (draw)
                text(canvas, left + 6, top, columnWidth - 12, rowHeight,
                    cells[cast(size_t) columnIndex],
                    rowIndex == 0 ? color("$boldText", 0xfff4f4f8) : baseColor,
                    rowIndex == 0 ? pixelSize : pixelSize - 1, alignment);
        }
    }
    return height + 8;
}

private int renderMarkdown(CanvasApi* canvas, string value, int x, int y0,
    int width, int pixelSize, uint baseColor, bool draw)
{
    int y = y0;
    string paragraph;
    string[] codeLines;
    bool inCode;
    string fence;

    void flushParagraph()
    {
        if (paragraph.length == 0)
            return;
        y += renderRuns(canvas, parseInline(paragraph), x, y, width,
            pixelSize, baseColor, draw);
        y += 6;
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
                fence = trimmed[0 .. 3];
            }
            else
            {
                y += renderCode(canvas, codeLines, x, y, width, draw);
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
            y += renderTable(canvas, tableRows, alignments, x, y, width,
                pixelSize, baseColor, draw);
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
            const titleSize = level <= 1 ? 22 : level == 2 ? 18 : 16;
            y += renderRuns(canvas, parseInline(title), x, y, width,
                titleSize, color("$boldText", 0xfff4f4f8), draw);
            y += 8;
            continue;
        }
        if (trimmed.startsWith("- ") || trimmed.startsWith("* "))
        {
            flushParagraph();
            if (draw)
                text(canvas, x, y, 18, pixelSize + 6, "•",
                    color("$muted", 0xff8b94a7), pixelSize,
                    ModuleAlignment.left);
            y += renderRuns(canvas, parseInline(trimmed[2 .. $]), x + 18, y,
                max(1, width - 18), pixelSize, baseColor, draw) + 2;
            continue;
        }
        if (trimmed.startsWith("> "))
        {
            flushParagraph();
            if (draw)
                canvas.fillRect(canvas.context, x, y, 3,
                    pixelSize + 8, color("$link", 0xff8b7cf6));
            y += renderRuns(canvas, parseInline(trimmed[2 .. $]), x + 12, y,
                max(1, width - 12), pixelSize,
                color("$quote", 0xff9a9aa5), draw) + 4;
            continue;
        }
        if (trimmed == "---" || trimmed == "***")
        {
            flushParagraph();
            if (draw)
                canvas.fillRect(canvas.context, x, y + 4, width, 1,
                    color("$rule", 0xff33333d));
            y += 10;
            continue;
        }
        if (paragraph.length > 0)
            paragraph ~= " ";
        paragraph ~= trimmed;
    }
    flushParagraph();
    if (inCode)
        y += renderCode(canvas, codeLines, x, y, width, draw);
    return y - y0;
}

private string fencedCode(string value)
{
    string result;
    bool inCode;
    foreach (line; value.splitLines)
    {
        const trimmed = line.strip;
        if (trimmed.startsWith("```"))
        {
            inCode = !inCode;
            continue;
        }
        if (!inCode)
            continue;
        if (result.length > 0)
            result ~= "\n";
        result ~= line;
    }
    return result;
}

private int messageHeight(CanvasApi* canvas, LiteMessage message, int width)
{
    int y = 14 + 20;
    if (message.reasoning.length > 0 && isExpanded(message.id))
        y += renderMarkdown(canvas, message.reasoning, 14, 0, width - 28,
            13, color("$muted", 0xff8b94a7), false) + 24;
    if (message.content.length > 0)
        y += renderMarkdown(canvas, message.content, 14, 0, width - 28, 14,
            color("$text", 0xffe8ecf4), false);
    if (message.error.length > 0)
        y += 20;
    return y + 14;
}

private void drawMessage(CanvasApi* canvas, LiteMessage message, int index,
    int top, int left, int width, int height, bool draw)
{
    if (draw && message.role == "user")
    {
        canvas.roundedRect(canvas.context, left, top, width, height, 10,
            color("$userBubble", 0xff171d27),
            color("$userBubble", 0xff171d27), 1);
        canvas.fillRect(canvas.context, left, top, 3, height,
            color("$accent", 0xff4f8cff));
    }
    if (draw && message.status == "failed")
        canvas.fillRect(canvas.context, left, top, 3, height,
            color("$danger", 0xffe87e7e));
    const role = message.role == "user" ? "You" :
        message.role == "system" ? "System" : "Aurora";
    string label = role;
    const stamp = shortStamp(message.timestamp);
    if (stamp.length > 0)
        label ~= "  ·  " ~ stamp;
    if (message.status == "streaming")
        label ~= "  ·  streaming";
    const roleColor = message.status == "streaming"
        ? color("$success", 0xff69d2a8)
        : message.status == "failed" ? color("$danger", 0xffe87e7e)
        : color("$muted", 0xff8b94a7);
    if (draw)
        text(canvas, left + 14, top + 8, max(1, width - 28 - 110), 20, label,
            roleColor, 12, ModuleAlignment.left);
    if (message.reasoning.length > 0 && draw)
    {
        const buttonText = isExpanded(message.id)
            ? "Hide thinking" : "Thinking";
        const pillX = left + max(14, width - 112);
        canvas.roundedRect(canvas.context, pillX, top + 6, 98, 22, 6,
            color("$codePanel", 0xff1a1a20),
            color("$border", 0xff3a3a45), 1);
        text(canvas, pillX, top + 6, 98, 22, buttonText,
            color("$muted", 0xff8b94a7), 11, ModuleAlignment.center);
        addHit(1, pillX, top + 6, 98, 22, message.id);
    }
    int y = top + 34;
    if (message.reasoning.length > 0 && isExpanded(message.id))
    {
        const thinkingHeight = renderMarkdown(canvas, message.reasoning, left + 14,
            y + 8, width - 28, 13, color("$muted", 0xff8b94a7), draw) + 16;
        if (draw)
            canvas.roundedRect(canvas.context, left + 10, y, width - 20,
                thinkingHeight, 6, color("$codePanel", 0xff1a1a20),
                color("$codePanel", 0xff1a1a20), 1);
        if (draw)
            renderMarkdown(canvas, message.reasoning, left + 14, y + 8, width - 28,
                13, color("$muted", 0xff8b94a7), true);
        y += thinkingHeight + 8;
    }
    if (message.content.length > 0)
        y += renderMarkdown(canvas, message.content, left + 14, y, width - 28, 14,
            color("$text", 0xffe8ecf4), draw);
    if (message.error.length > 0)
    {
        if (draw)
            text(canvas, left + 14, y + 2, width - 28, 18, message.error,
                color("$danger", 0xffe87e7e), 12, ModuleAlignment.left);
        y += 20;
    }
    addHit(4, left, top, width, height, to!string(index));
}

private void drawMenu(CanvasApi* canvas, int width, int height)
{
    if (!menuOpen)
        return;
    const itemHeight = 26;
    const menuWidth = 190;
    const menuHeight = cast(int) menu.length * itemHeight + 8;
    int x = menuX;
    int y = menuY;
    if (x + menuWidth > width)
        x = max(0, width - menuWidth);
    if (y + menuHeight > height)
        y = max(0, height - menuHeight);
    canvas.roundedRect(canvas.context, x, y, menuWidth, menuHeight, 8,
        color("$panelRaised", 0xff151b25), color("$border", 0xff3a3a45), 1);
    foreach (index, entry; menu)
    {
        const itemY = y + 4 + cast(int) index * itemHeight;
        text(canvas, x + 10, itemY, menuWidth - 20, itemHeight, entry.label,
            color("$text", 0xffe8ecf4), 13, ModuleAlignment.left);
        addHit(3, x + 4, itemY, menuWidth - 8, itemHeight, entry.copy);
    }
}

private void openMenu(int x, int y, string messageId)
{
    menu = null;
    menuOpen = true;
    menuX = x;
    menuY = y;
    const index = sessionIndex(store, activeId);
    if (index < 0)
        return;
    foreach (message; store.sessions[cast(size_t) index].messages)
    {
        if (message.id != messageId)
            continue;
        menu ~= MenuEntry("Copy message", message.content);
        const code = fencedCode(message.content);
        if (code.length > 0)
            menu ~= MenuEntry("Copy code", code);
        if (message.reasoning.length > 0)
            menu ~= MenuEntry("Copy thinking", message.reasoning);
        break;
    }
    if (menu.length == 0)
        menuOpen = false;
}

export extern(C) int aurora_ui_module_version()
{
    return ModuleAbiVersion;
}

export extern(C) int aurora_ui_module_init(const(HostApi)* api)
{
    host = api;
    reloadStore(true);
    if (activeId.length == 0)
        activeId = store.activeId;
    return 0;
}

export extern(C) void aurora_ui_module_shutdown()
{
}

export extern(C) const(char)* aurora_ui_module_state()
{
    JSONValue document;
    document["scroll"] = JSONValue(scrollY);
    document["follow"] = JSONValue(follow);
    document["active"] = JSONValue(activeId);
    JSONValue[] items;
    foreach (id; expanded)
        items ~= JSONValue(id);
    document["expanded"] = JSONValue(items);
    stateText = document.toString();
    return toStringz(stateText);
}

export extern(C) void aurora_ui_module_restore(const(char)* state)
{
    if (state is null)
        return;
    try
    {
        const document = parseJSON(fromStringz(state).idup);
        if (auto value = "scroll" in document.object)
            if (value.type == JSONType.integer)
                scrollY = cast(int) value.integer;
        if (auto value = "follow" in document.object)
            if (value.type == JSONType.true_ || value.type == JSONType.false_)
                follow = value.boolean;
        if (auto value = "active" in document.object)
            if (value.type == JSONType.string)
                activeId = value.str;
        expanded = null;
        if (auto value = "expanded" in document.object)
            if (value.type == JSONType.array)
                foreach (item; value.array)
                    if (item.type == JSONType.string)
                        expanded ~= item.str;
    }
    catch (Exception error)
    {
        log("conversation state restore failed: " ~ error.msg);
    }
}

export extern(C) int aurora_ui_module_tick(double delta)
{
    if (reloadStore(false))
        return 1;
    return 0;
}

export extern(C) void aurora_ui_module_paint(const(CanvasApi)* api,
    int width, int height)
{
    if (api is null || width <= 0 || height <= 0)
        return;
    auto canvas = cast(CanvasApi*) api;
    reloadStore(false);
    const messages = activeMessages();
    const contentWidth = min(MaxContentWidth, max(240, width - 48));
    const contentLeft = (width - contentWidth) / 2;
    int totalHeight = 0;
    if (messages.length == 0)
        totalHeight = 0;
    else
        foreach (message; messages)
            totalHeight += messageHeight(canvas, message, contentWidth) +
                MessageGap;
    const maximum = max(0, totalHeight - height);
    if (follow)
        scrollY = maximum;
    if (scrollY < 0)
        scrollY = 0;
    if (scrollY > maximum)
        scrollY = maximum;
    hits = null;

    canvas.fillRect(canvas.context, 0, 0, width, height,
        color("$canvas", 0xff0f1117));

    if (messages.length == 0)
    {
        paintEmptyState(canvas, width, height);
        return;
    }

    int y = 0;
    foreach (index, message; messages)
    {
        const messageHeightValue = messageHeight(canvas, message, contentWidth);
        const top = y - scrollY;
        if (top + messageHeightValue > 0 && top < height)
            drawMessage(canvas, message, cast(int) index, top, contentLeft,
                contentWidth, messageHeightValue, true);
        y += messageHeightValue + MessageGap;
    }

    if (maximum > 0)
    {
        if (scrollY < maximum - 2)
        {
            const buttonX = max(8, contentLeft + contentWidth - 84);
            const buttonY = max(8, height - 38);
            canvas.roundedRect(canvas.context, buttonX, buttonY, 80, 28, 6,
                color("$panelRaised", 0xff151b25),
                color("$border", 0xff3a3a45), 1);
            text(canvas, buttonX, buttonY, 80, 28, "Latest",
                color("$muted", 0xff8b94a7), 12, ModuleAlignment.center);
            addHit(2, buttonX, buttonY, 80, 28);
        }
        const trackX = width - 5;
        canvas.fillRect(canvas.context, trackX, 0, 3, height,
            color("$codePanel", 0xff1a1a20));
        const thumbHeight = max(18, cast(int) (cast(long) height * height /
            totalHeight));
        const thumbY = cast(int) (cast(long) scrollY *
            (height - thumbHeight) / maximum);
        canvas.fillRect(canvas.context, trackX, thumbY, 3, thumbHeight,
            color("$muted", 0xff8b94a7));
    }

    if (probeBuild)
        canvas.fillRect(canvas.context, 0, 0, width, 4, 0xffff00ff);
    drawMenu(canvas, width, height);
}

export extern(C) int aurora_ui_module_input(int kind, int x, int y,
    int button, int wheel, int width, int height, int key, uint modifiers)
{
    if (kind == ModuleInputKind.pointerMove)
    {
        updateCursor(x, y);
        return 0;
    }
    if (menuOpen)
    {
        if (kind == ModuleInputKind.pointerDown && button == 1)
        {
            foreach (hit; hits)
                if (hit.kind == 3 && hitContains(hit, x, y))
                {
                    copy(hit.data);
                    menuOpen = false;
                    return 1;
                }
            menuOpen = false;
            return 1;
        }
        menuOpen = false;
        return 1;
    }
    if (kind == ModuleInputKind.wheel)
    {
        follow = false;
        scrollY += wheel * 40;
        if (scrollY < 0)
            scrollY = 0;
        return 1;
    }
    if (kind == ModuleInputKind.keyDown)
    {
        switch (key)
        {
            case ModuleKey.pageUp:
                follow = false;
                scrollY -= max(120, height * 3 / 4);
                return 1;
            case ModuleKey.pageDown:
                follow = false;
                scrollY += max(120, height * 3 / 4);
                return 1;
            case ModuleKey.home:
                follow = false;
                scrollY = 0;
                return 1;
            case ModuleKey.end:
                follow = true;
                return 1;
            default:
                return 0;
        }
    }
    if (kind == ModuleInputKind.pointerDown && button == 3)
    {
        foreach (hit; hits)
            if (hit.kind == 4 && hitContains(hit, x, y))
            {
                const index = to!int(hit.data);
                const messages = activeMessages();
                if (index >= 0 && index < messages.length)
                {
                    openMenu(x, y, messages[cast(size_t) index].id);
                    return 1;
                }
            }
        return 1;
    }
    if (kind == ModuleInputKind.pointerDown && button == 1)
    {
        foreach (hit; hits)
            if (hitContains(hit, x, y))
            {
                if (hit.kind == 1)
                {
                    toggleExpanded(hit.data);
                    return 1;
                }
                if (hit.kind == 5)
                {
                    if (host !is null && host.openPath !is null)
                        host.openPath(cast(void*) host.context,
                            toStringz(hit.data));
                    return 1;
                }
                if (hit.kind == 6)
                {
                    if (host !is null && host.dispatch !is null)
                        host.dispatch(cast(void*) host.context,
                            toStringz(hit.data));
                    return 1;
                }
                if (hit.kind == 2)
                {
                    follow = true;
                    return 1;
                }
            }
    }
    return 0;
}
