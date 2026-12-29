module conversation_module;

import aurorahost.module_runtime : initializeModuleRuntime, releaseModuleMemory,
    RetirableModule;

mixin RetirableModule;
import aurorahost.ui_module_abi;
import aurorahost.module_ui;
import aurorahost.module_markdown;
mixin ModuleControls;
import aurorahost.rows : RowLayout;
import opencodelite.transcript;
import opencodelite.selection : TextSelection, selectAllKey, copyKey;
import opencodelite.usage : grouped;
private alias max = moduleMax;
private alias min = moduleMin;

version (ConversationProbe)
    private enum bool probeBuild = true;
else
    private enum bool probeBuild = false;

import std.conv : to;
import std.string : splitLines, replace, endsWith, join;
import aurorahost.text_preview : previewText;

import opencodelite.rowmenu : RowMenu;
mixin RowMenu!(3, 190);

private enum int MessageGap = 8;
private enum int MaxContentWidth = 1120;

private __gshared TranscriptSource transcript;
private __gshared LiteMessage[] messages;
private __gshared QueuedPrompt[] queue;
private __gshared int queueOffset;
private __gshared string dragging;
private __gshared string dragTarget;
private __gshared string activeId;
private __gshared RowLayout layout;
private __gshared int[] extents;
private __gshared TextSelection selection;
private __gshared int thumbDrag = -1;
private __gshared int scrollY;
private __gshared bool follow = true;
private __gshared string[] expanded;
private __gshared string stateText;

private void copy(string text)
{
    if (host !is null && host.copyText !is null && text.length > 0)
        host.copyText(cast(void*) host.context, moduleCString(text));
}

private bool isExpanded(string id)
{
    foreach (item; expanded)
        if (item == id) return true;
    return false;
}

private void toggleExpanded(string id)
{
    foreach (i, ref message; messages)
        if (message.id == id || id.endsWith("/" ~ message.id))
        {
            layout.invalidateFrom(i);
            break;
        }
    foreach (index, value; expanded)
        if (value == id)
        {
            expanded = expanded[0 .. index] ~ expanded[index + 1 .. $];
            return;
        }
    follow = false;
    expanded ~= id;
}

private __gshared int measuredWidth;
private __gshared TextMetricsCache metrics;
private __gshared string pendingRestore;
private __gshared int viewportHeight;
private __gshared string workspaceNote;
private __gshared int keyboardStarter = -1;

private bool reloadStore()
{
    try
    {
        string selected;
        LiteMessage[] next;
        QueuedPrompt[] nextQueue;
        if (!transcript.read(selected, next, nextQueue))
            return false;
        if (selected != activeId) selection = TextSelection.init;
        selection.find(transcript.highlight());
        if (queue != nextQueue || selected != activeId)
        {
            queue = nextQueue;
            dragging = dragTarget = null;
            queueOffset = 0;
        }
        const previous = messages;
        messages = next;
        if (activeId != selected)
        {
            activeId = selected;
            follow = true;
            scrollY = 0;
            expanded = null;
            menuOpen = false;
            hits = null;
            layout.invalidateFrom();
        }
        else
        {
            // A draft save or streamed tail must not reshape older Markdown.
            const count = min(layout.length, min(previous.length, messages.length));
            size_t prefix = previous is messages ? count : 0;
            while (prefix < count && previous[prefix] == messages[prefix])
                ++prefix;
            if (prefix < previous.length) selection.invalidateFrom(prefix);
            layout.invalidateFrom(prefix);
        }
        if (pendingRestore.length)
        {
            const saved = pendingRestore;
            pendingRestore = null;
            restoreView(saved);
        }
        return true;
    }
    catch (Exception error)
    {
        log("conversation store reload failed: " ~ error.msg);
        return false;
    }
}

private immutable string[] sourceStarters = ["Search the web", "Fix Aurora OpenCode",
    "General Aurora OpenCode", "Aurora project", "More", "Explain this codebase",
    "Find and fix a bug", "Write a test", "Refactor a file", "Summarize the project",
    "Draft a plan", "Summarize this file"];
private immutable string[] portableStarters = ["Search the web", "Explain this code",
    "Draft a plan", "Summarize this file", "More", "Find and fix a bug", "Write a test",
    "Refactor a file", "Summarize the project"];
private __gshared bool showStarters;
private __gshared string[] starters;
private __gshared int visibleStarters;

private void activateStarter(string key)
{
    if (key == "starter-prompt:More") showStarters = !showStarters;
    else dispatch(key);
    keyboardStarter = -1;
}

private void paintEmptyState(CanvasApi* canvas, int width, int height)
{
    const ink = color("$text", 0xffe8e8ec);
    const muted = color("$muted", 0xff9a9aa5);
    const accent = color("$accent", 0xff8b7cf6);
    const w = max(60, width - 48);
    const gap = 8;
    const pitch = 44;
    int[12] sizes, offsets, row;
    int[12] totals;
    int last;
    visibleStarters = cast(int)(showStarters ? starters.length : 5);
    foreach (i; 0 .. visibleStarters)
    {
        int measured, h;
        measure(canvas, starters[i], 13, 0, 0, 0, measured, h);
        sizes[i] = min(w, measured + 28);
        if (i == 4 || i == 5 || totals[last] + gap + sizes[i] > w) ++last;
        row[i] = last;
        offsets[i] = totals[last] ? totals[last] + gap : 0;
        totals[last] = offsets[i] + sizes[i];
    }
    const block = last * pitch + 34;
    const header = height >= block + 146 ? 146 : height >= block + 80 ? 80 : 0;
    const top = max(0, (height - block - header) / 2);
    const mid = width / 2;
    if (header == 146)
    {
        const bg = 0xff1a1e2b;
        canvas.roundedRect(canvas.context, mid - 20, top + 5, 40, 32, 4, bg, bg, 0);
        foreach (step; 0 .. 8)
        {
            canvas.fillRect(canvas.context, mid - 12 + step, top + 14 + step, 2, 2, 0xff62a0ff);
            canvas.fillRect(canvas.context, mid - 12 + step, top + 28 - step, 2, 2, 0xff62a0ff);
        }
        canvas.fillRect(canvas.context, mid + 1, top + 28, 12, 2, 0xff47506a);
    }
    if (header)
    {
        text(canvas, 0, top + header - 85, width, 34, "What can I help you with?",
            ink, 20, ModuleAlignment.center);
        text(canvas, 24, top + header - 48, w, 24,
            fitText(canvas, workspaceNote, w, 16), muted, 16, ModuleAlignment.center);
    }
    const first = keyboardStarter >= 0 ? max(0,
        row[keyboardStarter] + 1 - max(1, (height - header + 10) / pitch)) : 0;
    foreach (i; 0 .. visibleStarters)
    {
        const x = (width - totals[row[i]]) / 2 + offsets[i];
        const y = top + header + (row[i] - first) * pitch;
        if (row[i] < first || y + 26 > height) continue;
        const key = "starter-prompt:" ~ starters[i];
        const hot = (hover.kind == 6 && hover.data == key) || keyboardStarter == i;
        const bg = hot ? color("$surfaceHover", 0xff26262f) : color("$panel", 0xff1c1c23);
        const h = i == 4 ? 26 : 34;
        canvas.roundedRect(canvas.context, x, y, sizes[i], h, h / 2, bg, hot ? accent : bg, 1);
        text(canvas, x, y, sizes[i], h, i == 4 && showStarters ? "Less" : starters[i],
            ink, 13, ModuleAlignment.center);
        addHit(6, x, y, sizes[i], h, key);
    }
}

private uint runColor(RunStyle style, uint baseColor)
{
    switch (style)
    {
        case RunStyle.bold:
            return color("$boldText", 0xfff4f4f8);
        case RunStyle.italic:
            return color("$softText", 0xffb8b8c4);
        case RunStyle.code:
            return color("$codeText", 0xff9fe8c8);
        case RunStyle.link:
            return color("$link", 0xff8b7cf6);
        default:
            return baseColor;
    }
}

private struct VisualLine
{
    string value;
    int width, height;
    bool newline;
}

private struct WrapKey { string value; int limit, size, role; }
private __gshared VisualLine[][WrapKey] wrapped;
private __gshared size_t wrappedBytes;

/// Long identifiers and code lines use one shared set of soft breaks for
/// measuring, painting, Find and selection. No extra newlines enter a copy.
private VisualLine[] splitWide(CanvasApi* canvas, string value, int limit, int size, int role)
{
    import std.uni : graphemeStride;
    auto key = WrapKey(value, limit, size, role);
    if (auto cached = key in wrapped) return *cached;
    if (wrappedBytes + value.length > 512 * 1024 || wrapped.length >= 512)
    {
        wrapped = null;
        wrappedBytes = 0;
    }
    key.value = value.idup; // Don't pin the whole message through a word.
    value = key.value;
    size_t[] stops = [0];
    for (size_t i; i < value.length;)
    {
        i += graphemeStride(value, i);
        stops ~= i;
    }
    VisualLine[] rows;
    const count = stops.length - 1;
    for (size_t start; start < count;)
    {
        // Probe a short prefix first, even for an entire minified file.
        size_t lo = start + 1, hi = min(count, start + max(8, limit / 4));
        int w, h;
        while (true)
        {
            metrics.get(canvas, value[stops[start] .. stops[hi]], size, 0, role, w, h);
            if (w > limit) break;
            lo = hi;
            if (hi == count) break;
            hi = min(count, hi + hi - start);
        }
        while (lo + 1 < hi)
        {
            const mid = (lo + hi) / 2;
            metrics.get(canvas, value[stops[start] .. stops[mid]], size, 0, role, w, h);
            if (w <= limit) lo = mid;
            else hi = mid;
        }
        const piece = value[stops[start] .. stops[lo]];
        metrics.get(canvas, piece, size, 0, role, w, h);
        rows ~= VisualLine(piece, min(limit, w), h);
        start = lo;
    }
    if (value.length <= 512 * 1024)
    {
        wrapped[key] = rows;
        wrappedBytes += value.length;
    }
    return rows;
}

private int renderRuns(CanvasApi* canvas, TextRun[] runs, int x0, int y0,
    int width, int pixelSize, uint baseColor, bool draw, bool heading = false)
{
    int x = x0;
    int y = y0;
    const lineHeight = pixelSize + 6;
    int spaceWidth;
    int spaceHeight;
    metrics.get(canvas, " ", pixelSize, 0, 0, spaceWidth, spaceHeight);
    foreach (run; runs)
    {
        foreach (token; tokensOf(run.text))
        {
            int tokenWidth;
            int tokenHeight;
            if (token == " ")
            {
                if (x > x0)
                {
                    selection.part(canvas, token, x, y, min(spaceWidth, x0 + width - x),
                        lineHeight, pixelSize, ModuleFontRole.ui, draw);
                    x = min(x0 + width, x + spaceWidth);
                }
                else selection.gap();
                continue;
            }
            const role = run.style == RunStyle.code ? ModuleFontRole.monospace :
                heading || run.style == RunStyle.bold ? ModuleFontRole.bold : ModuleFontRole.ui;
            if (!metrics.fitsInline(canvas, token, pixelSize, width, role, tokenWidth, tokenHeight))
            {
                if (x > x0) y += lineHeight;
                foreach (piece; splitWide(canvas, token, width, pixelSize, role))
                {
                    const h = max(lineHeight, piece.height);
                    selection.part(canvas, piece.value, x0, y, piece.width, h, pixelSize, role, draw);
                    if (draw && y + h > 0 && y < viewportHeight)
                    {
                        text(canvas, x0, y, width, h, piece.value, runColor(run.style, baseColor),
                            pixelSize, ModuleAlignment.left, 0, role);
                        if (run.style == RunStyle.link && run.target.length)
                            addHit(5, x0, y, piece.width, h, run.target);
                    }
                    y += h;
                }
                x = x0;
                continue;
            }
            if (x > x0 && x + tokenWidth > x0 + width)
            {
                x = x0;
                y += lineHeight;
            }
            if (draw && y + lineHeight > 0 && y < viewportHeight && run.style == RunStyle.code)
                canvas.roundedRect(canvas.context, x - 2, y, tokenWidth + 4,
                    lineHeight, 3, color("$codeBg", 0xff1e2a24),
                    color("$codeBg", 0xff1e2a24), 1);
            selection.part(canvas, token, x, y, tokenWidth, lineHeight, pixelSize, role, draw);
            if (draw && y + lineHeight > 0 && y < viewportHeight)
            {
                const foreground = runColor(run.style, baseColor);
                text(canvas, x, y, tokenWidth, lineHeight, token,
                    foreground, pixelSize, ModuleAlignment.left, 0, role);
                if (run.style == RunStyle.link)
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
    const inner = max(1, width - 2 * pad - 46);
    int height = pad * 2;
    VisualLine[] runs;
    if (draw) runs.reserve(lines.length);
    void addLine(VisualLine run, bool newline)
    {
        run.height = max(18, run.height);
        run.newline = newline;
        if (!draw && selection.seek)
        {
            if (newline) selection.gap();
            selection.part(canvas, run.value, x + pad, y + height - pad, run.width, run.height, 13, 1, false);
        }
        height += run.height;
        if (draw) runs ~= run;
    }
    foreach (index, line; lines)
    {
        int w, h;
        if (metrics.fitsInline(canvas, line, 13, inner, 1, w, h))
            addLine(VisualLine(line, w, h), index > 0);
        else
            foreach (part, run; splitWide(canvas, line, inner, 13, 1))
                addLine(run, index > 0 && !part);
    }
    if (draw)
    {
        canvas.roundedRect(canvas.context, x, y, width, height, 8,
            color("$codePanel", 0xff1b1b22), color("$codePanel", 0xff1b1b22), 0);
        const button = x + width - 45;
        const bg = color("$border", 0xff33333d);
        canvas.roundedRect(canvas.context, button, y + 5, 41, 20, 10, bg, bg, 0);
        text(canvas, button, y + 5, 41, 20, "Copy", color("$muted", 0xff9a9aa5),
            13, ModuleAlignment.center);
        addHit(11, button, y + 4, 41, 22, lines.join("\n"));
        int start = y + pad;
        foreach (run; runs)
        {
            if (start >= viewportHeight) break;
            if (run.newline) selection.gap();
            selection.part(canvas, run.value, x + pad, start, run.width, run.height, 13, 1, true);
            if (start + run.height > 0)
                text(canvas, x + pad, start, inner, run.height, run.value,
                    color("$codeText", 0xff9fe8c8), 13, ModuleAlignment.left, 0, 1);
            start += run.height;
        }
    }
    return height + 8;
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
            if (rowIndex || columnIndex) selection.gap();
            selection.part(canvas, cells[columnIndex], left + 6, top, columnWidth - 12, rowHeight,
                rowIndex == 0 ? pixelSize : pixelSize - 1,
                rowIndex == 0 ? ModuleFontRole.bold : ModuleFontRole.ui, draw, alignment);
            if (draw)
                text(canvas, left + 6, top, columnWidth - 12, rowHeight,
                    cells[cast(size_t) columnIndex],
                    rowIndex == 0 ? color("$boldText", 0xfff4f4f8) : baseColor,
                    rowIndex == 0 ? pixelSize : pixelSize - 1, alignment, 0,
                    rowIndex == 0 ? ModuleFontRole.bold : ModuleFontRole.ui);
        }
    }
    return height + 8;
}

private int renderMarkdown(CanvasApi* canvas, string value, int x, int y0,
    int width, int pixelSize, uint baseColor, bool draw)
{
    int y = y0;
    foreach (blockIndex, block; markdownBlocks(value))
    {
        if (blockIndex) selection.gap();
        final switch (block.kind)
        {
            case BlockKind.paragraph:
                y += renderRuns(canvas, parseInline(block.text), x, y, width, pixelSize, baseColor, draw) + 6;
                break;
            case BlockKind.code:
                y += renderCode(canvas, block.lines, x, y, width, draw);
                break;
            case BlockKind.table:
                y += renderTable(canvas, block.lines, block.alignments, x, y, width, pixelSize, baseColor, draw);
                break;
            case BlockKind.heading:
                const titleSize = block.level <= 1 ? 22 : block.level == 2 ? 18 : 16;
                y += renderRuns(canvas, parseInline(block.text), x, y, width,
                    titleSize, color("$boldText", 0xfff4f4f8), draw, true) + 8;
                break;
            case BlockKind.bullet:
                if (draw)
                    text(canvas, x, y, 18, pixelSize + 6, "•",
                        color("$muted", 0xff8b94a7), pixelSize, ModuleAlignment.left);
                y += renderRuns(canvas, parseInline(block.text), x + 18, y,
                    max(1, width - 18), pixelSize, baseColor, draw) + 2;
                break;
            case BlockKind.quote:
                if (draw)
                    canvas.fillRect(canvas.context, x, y, 3,
                        pixelSize + 8, color("$link", 0xff8b7cf6));
                y += renderRuns(canvas, parseInline(block.text), x + 12, y,
                    max(1, width - 12), pixelSize, color("$quote", 0xff9a9aa5), draw) + 4;
                break;
            case BlockKind.rule:
                if (draw)
                    canvas.fillRect(canvas.context, x, y + 4, width, 1, color("$rule", 0xff33333d));
                y += 10;
                break;
        }
    }
    return y - y0;
}

private string duration(int ms)
{
    if (ms < 1000) return to!string(ms) ~ " ms";
    return to!string(ms / 1000) ~ "." ~ to!string(ms / 100 % 10) ~ " s";
}

private string toolBody(ToolActivity item)
{
    if (!item.detail.length && !item.result.length) return "No saved output.";
    if (!item.detail.length) return item.result;
    return item.detail ~ "\n" ~ item.result;
}

private string activityKey(string id, size_t index = size_t.max)
{
    return "tools/" ~ (index == size_t.max ? "" : to!string(index)) ~ "/" ~ id;
}

private int renderActivity(CanvasApi* canvas, LiteMessage message, int x, int start, int width, bool draw)
{
    const key = activityKey(message.id);
    const open = isExpanded(key);
    if (draw)
    {
        int failed, verified;
        foreach (ref item; message.activity)
        {
            if (item.failed) ++failed;
            else if (item.name == "verify") ++verified;
        }
        auto label = (open ? "▾  " : "▸  ") ~ to!string(message.activity.length) ~
            (message.activity.length == 1 ? " tool" : " tools");
        if (failed) label ~= "  ·  " ~ to!string(failed) ~ " failed";
        if (verified) label ~= "  ·  " ~ to!string(verified) ~ (verified == 1 ? " check passed" : " checks passed");
        if (!open) label ~= "  ·  " ~ message.activity[$ - 1].label;
        const ink = failed ? color("$apricot", 0xfff0b78c) : verified ?
            color("$success", 0xff6fd6ad) : color("$muted", 0xffacafc3);
        if (hover.kind == 7 && hover.data == key)
            canvas.fillRect(canvas.context, x, start, width, 24, color("$panel", 0xff1c1d25));
        text(canvas, x + 1, start, width - 2, 24, label, ink, 12, ModuleAlignment.left);
        addHit(7, x, start, width, 24, key);
    }
    int y = start + 28;
    if (open)
    {
        foreach (i, ref item; message.activity)
        {
            const id = activityKey(message.id, i);
            const details = isExpanded(id);
            if (draw && y + 24 > 0 && y < viewportHeight)
            {
                const label = (details ? "▾  " : "▸  ") ~
                    (item.label.length ? item.label : item.name);
                const hot = hover.kind == 7 && hover.data == id;
                if (hot) canvas.fillRect(canvas.context, x + 12, y, width - 12, 24,
                    color("$panelRaised", 0xff20212a));
                text(canvas, x + 16, y, width - 140, 24, label,
                    item.failed ? color("$danger", 0xfff38b9d) : color("$softText", 0xffc3ccda),
                    12, ModuleAlignment.left);
                text(canvas, x + width - 120, y, 114, 24,
                    (item.failed ? "Failed · " : "") ~ duration(item.elapsedMs),
                    color("$muted", 0xffacafc3), 11, ModuleAlignment.right);
                addHit(7, x + 12, y, width - 12, 24, id);
            }
            y += 24;
            if (details) y += renderCode(canvas, toolBody(item).splitLines, x + 20, y, width - 20, draw);
        }
        y += 6;
    }
    return y - start;
}

private int renderMessageBody(CanvasApi* canvas, LiteMessage message, int x, int y0,
    int width, bool draw, size_t index = size_t.max)
{
    int y = y0;
    if (message.attachments.length)
    {
        if (draw)
        {
            string files;
            foreach (ref file; message.attachments)
                files ~= (files.length ? "   ·   " : "Attached   ") ~ file.name;
            text(canvas, x, y, width, 21, files, color("$accent", 0xffb1a3ff), 12, ModuleAlignment.left);
        }
        y += 24;
    }
    if (message.reasoning.length && isExpanded(message.id))
    {
        const h = renderMarkdown(canvas, message.reasoning, x + 8, y + 7, width - 16,
            13, color("$muted", 0xffacafc3), false) + 10;
        if (draw)
        {
            canvas.roundedRect(canvas.context, x, y, width, h, 6, color("$codePanel", 0xff1a1a20),
                color("$borderSoft", 0xff2c2e39), 1);
            renderMarkdown(canvas, message.reasoning, x + 8, y + 7, width - 16,
                13, color("$muted", 0xffacafc3), true);
        }
        y += h + 6;
    }
    if (message.activity.length)
        y += renderActivity(canvas, message, x, y, width, draw);
    if (message.content.length)
    {
        if (index != size_t.max) selection.begin(index, message.id);
        y += renderMarkdown(canvas, message.content, x, y, width, 14,
            color("$text", 0xffe8ecf4), draw);
        selection.end();
    }
    if (message.error.length)
    {
        int w, h;
        metrics.get(canvas, message.error, 13, width, 0, w, h);
        h = max(20, h);
        if (draw)
            text(canvas, x, y, width, h, message.error, color("$danger", 0xffe87e7e),
                13, ModuleAlignment.left, 1);
        y += h + 4;
    }
    return y - y0;
}

private enum dayHeight = 46;

/// Preserve the prefix cache when only the streaming tail changes.
private bool dayBoundary(size_t i)
{
    const stamp = messages[i].timestamp;
    if (stamp.length < 10 || stamp[4] != '-') return false;
    const length = stamp[8] == '-' && stamp.length >= 11 ? 11 : 10;
    return !i || messages[i - 1].timestamp.length < length ||
        stamp[0 .. length] != messages[i - 1].timestamp[0 .. length];
}

private void dayRule(CanvasApi* canvas, int top, int x, int w, string value)
{
    const width = w / 2 - 51;
    const line = color("$border", 0xff33333d);
    canvas.fillRect(canvas.context, x, top + 24, width, 1, line);
    canvas.fillRect(canvas.context, x + w - width, top + 24, width, 1, line);
    text(canvas, x + width, top + 12, 102, 24, dateCaption(value),
        color("$muted", 0xff9a9aa5), 13, ModuleAlignment.center);
}

private bool canRegenerate(size_t index)
{
    return index && messages[index].role == "assistant" &&
        messages[index].status != "streaming" && messages[index - 1].role == "user";
}

private int messageHeight(CanvasApi* canvas, size_t index, int width)
{
    const padding = messages[index].role == "user" ? 9 : 0;
    return (dayBoundary(index) ? dayHeight : 0) + padding + 23 +
        (canRegenerate(index) ? 24 : 0) +
        renderMessageBody(canvas, messages[index], 0, 0, width - 24, false);
}

/// Only shape the Markdown around the viewport. The scrollbar can use an
/// estimate for distant rows. Keep the same message and pixel offset anchored
/// while replacing estimates, including jumps via Find and window resizes.
private void prepareRows(CanvasApi* canvas, int width, int height)
{
    size_t anchor = size_t.max;
    int offset;
    if (measuredWidth != width)
    {
        if (!follow && layout.length && messages.length)
        {
            anchor = min(layout.firstVisible(scrollY), layout.length - 1);
            offset = scrollY - layout.top(anchor);
        }
        layout.invalidateFrom();
        measuredWidth = width;
        metrics.clear();
        wrapped = null;
        wrappedBytes = 0;
    }
    const count = messages.length;
    if (layout.length < extents.length) extents.length = layout.length;
    extents.length = count;
    if (!count) { scrollY = 0; return; }
    const columns = max(1, (width - 24) / 7);
    void completeIndex()
    {
        foreach (i; layout.length .. count)
        {
            if (extents[i]) layout.append(extents[i]);
            else
            {
                const lines = 1 + cast(int)(messages[i].content.length / columns);
                layout.append(38 + lines * 20 + (messages[i].activity.length ? 28 : 0));
            }
        }
    }
    completeIndex();
    if (selection.seek)
    {
        foreach (i, ref message; messages)
            if (message.id == selection.target.message)
            {
                selection.targetY = 0;
                const y = (dayBoundary(i) ? dayHeight : 0) + (message.role == "user" ? 9 : 0);
                renderMessageBody(canvas, message, 0, y, width - 24, false, i);
                anchor = i;
                offset = selection.targetY - height / 3;
                follow = false;
                break;
            }
        selection.seek = false;
    }
    if (follow) anchor = count - 1;
    else if (anchor >= count)
    {
        anchor = min(layout.firstVisible(scrollY), count - 1);
        offset = scrollY - layout.top(anchor);
    }

    // Even an empty message occupies its footer and gap. This many neighbors
    // on either side covers a whole page without painting estimated bounds.
    const radius = cast(size_t)(height / (23 + MessageGap) + 2);
    const start = anchor > radius ? anchor - radius : 0;
    foreach (i; start .. min(count, anchor + radius + 1))
    {
        if (extents[i]) continue;
        extents[i] = messageHeight(canvas, i, width) + MessageGap;
        layout.invalidateFrom(i);
    }
    completeIndex();
    const maximum = max(0, layout.totalHeight() - height);
    scrollY = follow ? maximum :
        min(maximum, max(0, layout.top(anchor) + min(offset, layout.height(anchor) - 1)));
}

private void drawMessage(CanvasApi* canvas, size_t index,
    int top, int left, int width, int height)
{
    auto message = messages[index];
    const x = left + 12, w = width - 24;
    if (dayBoundary(index))
    {
        dayRule(canvas, top, x, w, message.timestamp);
        top += dayHeight;
        height -= dayHeight;
    }
    const user = message.role == "user";
    addHit(4, left, top, width, height, message.id, 0);
    if (user)
        canvas.roundedRect(canvas.context, left, top, width, height, 8,
            color("$userBubble", 0xff2a2f45), color("$userBubble", 0xff2a2f45), 1);
    if (message.status == "failed")
        canvas.fillRect(canvas.context, left, top, 3, height, color("$danger", 0xffe87e7e));
    renderMessageBody(canvas, message, x, top + (user ? 9 : 0), w, true, index);
    const muted = color("$muted", 0xff9a9aa5);
    const fg = color("$text", 0xffe8e8ec);
    string label = shortStamp(message.timestamp);
    if (message.status == "streaming") label ~= "  ·  working…";
    if (message.status == "stopped") label ~= "  ·  stopped";
    if (message.status == "limited") label ~= "  ·  length limit";
    if (message.status == "failed") label ~= "  ·  failed";
    if (message.elapsedMs) label ~= "  ·  " ~ duration(message.elapsedMs);
    if (message.totalTokens) label ~= "  ·  " ~ grouped(message.totalTokens) ~ " tokens";
    if (message.compacted) label ~= "  ·  shortened context";
    const ink = message.status == "streaming" ? color("$success", 0xff69d2a8)
        : message.status == "failed" ? color("$danger", 0xffe87e7e) : muted;
    const y = top + height - 23 - (canRegenerate(index) ? 24 : 0);
    int metaX = x + 31;
    if (message.reasoning.length)
    {
        const hot = hover.kind == 1 && hover.data == message.id;
        text(canvas, metaX, y, 94, 21, isExpanded(message.id) ? "Hide thinking" : "Thinking",
            hot ? fg : muted, 12, ModuleAlignment.left);
        addHit(1, metaX, y - 1, 94, 23, message.id);
        metaX += 98;
    }
    text(canvas, x, y, 26, 20, "···",
        hover.kind == 8 && hover.data == message.id ? fg : muted, 15, ModuleAlignment.center);
    addHit(8, x, y, 26, 21, message.id);
    text(canvas, metaX, y, x + w - metaX, 20, label, ink, 12, ModuleAlignment.right);
    if (canRegenerate(index))
    {
        const action = "regenerate:" ~ message.id;
        const hot = hover.kind == 6 && hover.data == action;
        const bg = color("$border", 0xff33333d);
        canvas.roundedRect(canvas.context, x, y + 24, 86, 20, 10, bg, bg, 0);
        text(canvas, x, y + 24, 86, 20, "Regenerate", hot ? fg : muted, 13, ModuleAlignment.center);
        addHit(6, x, y + 23, 86, 22, action);
    }
}

private enum QueueRowHeight = 28;
private int queueRows(int height)
{
    return min(cast(int) queue.length, min(3, max(1, (height - 110) / QueueRowHeight)));
}

private int queueHeight(int height)
{
    return queue.length ? queueRows(height) * QueueRowHeight + 8 : 0;
}

private void drawQueue(CanvasApi* canvas, int width, int height, int left, int contentWidth)
{
    if (!queue.length) return;
    const count = queueRows(height);
    queueOffset = min(queueOffset, cast(int) queue.length - count);
    canvas.fillRect(canvas.context, 0, viewportHeight, width, height - viewportHeight,
        color("$canvas", 0xff111216));
    canvas.roundedRect(canvas.context, left, viewportHeight, contentWidth, height - viewportHeight, 8,
        color("$panel", 0xff1c1d25), color("$border", 0xff383b48), 1);
    foreach (i; 0 .. count)
    {
        const position = i + queueOffset;
        auto item = queue[position];
        const y = viewportHeight + 4 + i * QueueRowHeight;
        const hot = (hover.kind == 9 && hover.data == item.id) || dragTarget == item.id;
        if (hot || dragging == item.id)
            canvas.fillRect(canvas.context, left + 4, y, contentWidth - 8, QueueRowHeight,
                color(dragTarget == item.id ? "$selection" : "$surfaceHover", 0xff282b3c));
        const accent = color("$accent", 0xffb1a3ff);
        const muted = color("$muted", 0xffacafc3);
        text(canvas, left + 7, y, 24, QueueRowHeight, "≡", hot ? accent : muted, 16, ModuleAlignment.center);
        text(canvas, left + 32, y, 32, QueueRowHeight, to!string(position + 1) ~ ".",
            muted, 12, ModuleAlignment.left);
        auto label = item.text.length ? previewText(item.text.replace("\n", " "), 120) :
            item.attachments.length ? item.attachments[0].name : "Follow-up";
        if (item.attachments.length && item.text.length) label = "+ " ~ item.attachments[0].name ~ "   " ~ label;
        text(canvas, left + 56, y, contentWidth - 190, QueueRowHeight, label,
            color("$text", 0xfff2f2fa), 12, ModuleAlignment.left);
        addHit(9, left + 4, y, contentWidth - 134, QueueRowHeight, item.id);
        foreach (index, action; ["queue-edit:", "queue-remove:"])
        {
            const x = left + contentWidth - 130 + cast(int) index * 56;
            const key = action ~ item.id;
            const active = hover.kind == 6 && hover.data == key;
            text(canvas, x, y, 56, QueueRowHeight, index ? "Remove" : "Edit", active ? accent : muted,
                12, ModuleAlignment.center);
            addHit(6, x, y, 56, QueueRowHeight, key);
        }
    }
    if (queue.length > count)
    {
        const track = count * QueueRowHeight;
        canvas.fillRect(canvas.context, left + contentWidth - 7,
            viewportHeight + 4 + queueOffset * track / cast(int) queue.length,
            3, max(4, track * count / cast(int) queue.length), color("$muted", 0xffacafc3));
    }
}

private string queueAt(int x, int y)
{
    if (y < viewportHeight) return null;
    foreach_reverse (ref hit; hits)
        if (hit.kind == 9 && hit.contains(x, y)) return hit.data;
    return null;
}

private void menuAction(string id)
{
    if (id == "select-all") selection.selectAll(messages.length);
    else if (id == "copy-selection") copy(selection.selected(messages));
    else dispatch(id);
}

private void openMenu(int x, int y, string messageId)
{
    menu = null;
    if (selection.hasSelection) menu ~= MenuEntry("Copy selection", "copy-selection");
    foreach (message; messages)
    {
        if (message.id != messageId)
            continue;
        if (message.content.length)
            menu ~= MenuEntry("Copy message", "", message.content);
        const code = fencedCode(message.content);
        if (code.length) menu ~= MenuEntry("Copy code", "", code);
        if (message.reasoning.length)
            menu ~= MenuEntry("Copy thinking", "", message.reasoning);
        if (message.error.length)
            menu ~= MenuEntry("Copy error", "", message.error);
        if (message.activity.length)
        {
            string output;
            foreach (ref item; message.activity)
                output ~= (output.length ? "\n\n" : "") ~ item.label ~ "\n" ~ toolBody(item);
            menu ~= MenuEntry("Copy tool results", "", output);
        }
        if (message.role == "user")
            menu ~= MenuEntry("Edit in new chat", "edit-prompt:" ~ message.id);
        if (message.role == "assistant")
            menu ~= MenuEntry("Regenerate in new chat", "regenerate:" ~ message.id);
        menu ~= MenuEntry("Branch from here", "fork:" ~ message.id);
        menu ~= MenuEntry("Select all", "select-all");
        menu ~= MenuEntry("Copy message ID", "", message.id);
        break;
    }
    showMenu(x, y);
}

export extern(C) int aurora_ui_module_version()
{
    return ModuleAbiVersion;
}

export extern(C) int aurora_ui_module_init(const(HostApi)* api)
{
    if (!initializeModuleRuntime())
        return 1;
    host = api;
    transcript = openTranscript();
    transcript.refreshWorkspace(workspaceNote, true);
    starters = hasLiteSource() ? sourceStarters.dup : portableStarters.dup;
    visibleStarters = 5;
    reloadStore();
    return 0;
}

export extern(C) void aurora_ui_module_shutdown()
{
    if (transcript !is null) transcript.finish();
    transcript = null;
    messages = null;
    queue = null;
    layout = RowLayout.init;
    extents = null;
    selection = TextSelection.init;
    metrics.clear();
    wrapped = null;
    wrappedBytes = 0;
    menu = null;
    hover = Hit.init;
    hits = null;
    host = null;
    releaseModuleMemory();
}

export extern(C) const(char)* aurora_ui_module_state()
{
    if (pendingRestore.length) return moduleCString(pendingRestore);
    stateText = saveView(activeId, scrollY, follow, expanded);
    return moduleCString(stateText);
}

export extern(C) void aurora_ui_module_restore(const(char)* state)
{
    if (state is null)
        return;
    const value = moduleString(state);
    if (!activeId.length && transcript.pending)
        pendingRestore = value;
    else
        restoreView(value);
}

private void restoreView(string saved)
{
    try
    {
        if (loadView(saved, activeId, scrollY, follow, expanded))
            layout.invalidateFrom();
    }
    catch (Exception error)
    {
        log("conversation state restore failed: " ~ error.msg);
    }
}

export extern(C) int aurora_ui_module_tick(double delta)
{
    const changed = reloadStore();
    return transcript.refreshWorkspace(workspaceNote) || changed ? 1 : 0;
}

export extern(C) void aurora_ui_module_paint(const(CanvasApi)* api,
    int width, int height)
{
    if (api is null || width <= 0 || height <= 0)
        return;
    auto canvas = cast(CanvasApi*) api;
    const fullHeight = height;
    height = max(1, height - queueHeight(height));
    viewportHeight = height;
    selection.frame(canvas, height, color("$selection", 0xff494381), color("$findMatch", 0xff685021));
    const contentWidth = min(MaxContentWidth, max(240, width - 50));
    const contentLeft = (width - contentWidth) / 2;
    prepareRows(canvas, contentWidth, height);
    const totalHeight = layout.totalHeight();
    const maximum = max(0, totalHeight - height);
    hits = null;

    canvas.fillRect(canvas.context, 0, 0, width, height,
        color("$canvas", 0xff0f1117));

    if (messages.length == 0)
    {
        if (!transcript.pending || activeId.length)
            paintEmptyState(canvas, width, height);
        drawQueue(canvas, width, fullHeight, contentLeft, contentWidth);
        return;
    }

    foreach (index; layout.firstVisible(scrollY) .. messages.length)
    {
        const top = layout.top(index) - scrollY;
        if (top >= height)
            break;
        const rowHeight = layout.height(index) - MessageGap;
        if (top + rowHeight > 0)
            drawMessage(canvas, index, top,
                contentLeft, contentWidth, rowHeight);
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
    drawQueue(canvas, width, fullHeight, contentLeft, contentWidth);
    drawMenu(canvas, width, fullHeight);
}

mixin ModuleInputHandler!handleInput;

private int handleInput(int kind, int x, int y,
    int button, int wheel, int width, int height, int key, uint modifiers)
{
    if (dragging.length)
    {
        dragTarget = queueAt(x, y);
        if (kind == ModuleInputKind.pointerUp)
        {
            if (dragTarget.length && dragTarget != dragging)
                dispatch("queue-move:" ~ dragging ~ ":" ~ dragTarget);
            dragging = dragTarget = null;
        }
        else if (kind == ModuleInputKind.pointerDown ||
            (kind == ModuleInputKind.keyDown && key == ModuleKey.escape))
            dragging = dragTarget = null;
        return 1;
    }
    if (thumbDrag >= 0)
    {
        if (kind == ModuleInputKind.pointerMove || kind == ModuleInputKind.pointerUp)
        {
            const total = max(1, layout.totalHeight());
            const thumb = max(18, cast(int)(cast(long) viewportHeight * viewportHeight / total));
            const maximum = max(0, total - viewportHeight);
            scrollY = max(0, min(maximum, cast(int)(cast(long)(y - thumbDrag) *
                maximum / max(1, viewportHeight - thumb))));
            follow = scrollY >= maximum - 2;
            if (kind == ModuleInputKind.pointerUp) thumbDrag = -1;
            return 1;
        }
        if (kind == ModuleInputKind.pointerDown || kind == ModuleInputKind.keyDown) thumbDrag = -1;
    }
    if (selection.dragging && (kind == ModuleInputKind.pointerMove || kind == ModuleInputKind.pointerUp))
    {
        if (selection.move(x, y, kind == ModuleInputKind.pointerUp)) follow = false;
        return 1;
    }
    if (kind == ModuleInputKind.pointerMove)
    {
        const wasKeyboard = menuOpen && menuKeys;
        menuKeys = false;
        const changed = updateCursor(x, y) || wasKeyboard;
        if (!menuOpen && y < viewportHeight && (hover.kind == 4 || hover.kind == 0) &&
            host !is null && host.setCursor !is null)
        {
            if (x >= width - 8 && layout.totalHeight() > viewportHeight)
                host.setCursor(cast(void*) host.context, 1);
            else if (selection.overText(x, y))
                host.setCursor(cast(void*) host.context, 2);
        }
        return changed ? 1 : 0;
    }
    if (!messages.length && kind == ModuleInputKind.keyDown)
    {
        if (key == ModuleKey.left || key == ModuleKey.right)
        {
            keyboardStarter = keyboardStarter < 0 ? 0 :
                (keyboardStarter + (key == ModuleKey.left ? visibleStarters - 1 : 1)) % visibleStarters;
            return 1;
        }
        if (key == ModuleKey.escape) { keyboardStarter = -1; return 1; }
        if (key == ModuleKey.enter && keyboardStarter >= 0)
        {
            activateStarter("starter-prompt:" ~ starters[keyboardStarter]);
            return 1;
        }
    }
    if (menuOpen) return menuInput(kind, x, y, button, wheel, key);
    if (queue.length && y >= viewportHeight)
    {
        if (kind == ModuleInputKind.wheel)
        {
            queueOffset = max(0, min(cast(int) queue.length - queueRows(height),
                queueOffset + (wheel > 0 ? -1 : 1)));
            return 1;
        }
        if (kind == ModuleInputKind.pointerDown && button == 1)
        {
            foreach_reverse (ref hit; hits)
                if (hit.y >= viewportHeight && hit.contains(x, y))
                {
                    if (hit.kind == 6) dispatch(hit.data);
                    if (hit.kind == 9) dragging = hit.data;
                    return 1;
                }
        }
        if (kind == ModuleInputKind.pointerDown) return 1;
    }
    height = viewportHeight;
    if (kind == ModuleInputKind.wheel)
    {
        follow = false;
        scrollY -= wheel * 40;
        scrollY = max(0, scrollY);
        follow = scrollY >= layout.totalHeight() - height - 2;
        return 1;
    }
    if (kind == ModuleInputKind.keyDown)
    {
        if ((modifiers & ModuleModifier.control) != 0)
        {
            if (key == copyKey && selection.hasSelection)
            {
                copy(selection.selected(messages));
                return 1;
            }
            if (key == selectAllKey)
            {
                selection.selectAll(messages.length);
                return 1;
            }
        }
        switch (key)
        {
            case ModuleKey.escape:
                selection.clear();
                return 1;
            case ModuleKey.pageUp:
                follow = false;
                scrollY -= max(120, height * 3 / 4);
                return 1;
            case ModuleKey.pageDown:
                follow = false;
                scrollY += max(120, height * 3 / 4);
                follow = scrollY >= layout.totalHeight() - height - 2;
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
            if (hit.kind == 4 && hit.contains(x, y))
            {
                openMenu(x, y, hit.data);
                return 1;
            }
        return 1;
    }
    if (kind == ModuleInputKind.pointerDown && button == 1)
    {
        const total = layout.totalHeight();
        if (x >= width - 8 && total > height)
        {
            const thumb = max(18, cast(int)(cast(long) height * height / total));
            const top = cast(int)(cast(long) scrollY * (height - thumb) / (total - height));
            if (y >= top && y < top + thumb)
                thumbDrag = y - top;
            else
            {
                scrollY += y < top ? -height : height;
                follow = scrollY >= total - height - 2;
            }
            return 1;
        }
        selection.clear();
        foreach (hit; hits)
            if (hit.contains(x, y))
            {
                if (hit.kind == 11) { copy(hit.data); return 1; }
                if (hit.kind == 8)
                {
                    openMenu(x, y, hit.data);
                    return 1;
                }
                if (hit.kind == 1 || hit.kind == 7)
                {
                    toggleExpanded(hit.data);
                    return 1;
                }
                if (hit.kind == 5)
                {
                    if (host !is null && host.openPath !is null)
                        host.openPath(cast(void*) host.context,
                            moduleCString(hit.data));
                    return 1;
                }
                if (hit.kind == 6)
                {
                    activateStarter(hit.data);
                    return 1;
                }
                if (hit.kind == 2)
                {
                    follow = true;
                    return 1;
                }
            }
        selection.press(x, y);
        return 1;
    }
    return 0;
}
