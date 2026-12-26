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
private alias max = moduleMax;
private alias min = moduleMin;

version (ConversationProbe)
    private enum bool probeBuild = true;
else
    private enum bool probeBuild = false;

private struct MenuEntry
{
    string label;
    string copy;
}

private enum int MessageGap = 16;
private enum int MaxContentWidth = 920;

private __gshared TranscriptSource transcript;
private __gshared LiteMessage[] messages;
private __gshared string activeId;
private __gshared RowLayout layout;
private __gshared int scrollY;
private __gshared bool follow = true;
private __gshared string[] expanded;
private __gshared string stateText;
private __gshared bool menuOpen;
private __gshared int menuX;
private __gshared int menuY;
private __gshared MenuEntry[] menu;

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
        if (message.id == id)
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
    expanded ~= id;
}

private __gshared int measuredWidth;
private __gshared TextMetricsCache metrics;
private __gshared string pendingRestore;
private __gshared int viewportHeight;
private __gshared string summarizeNote;
private __gshared int keyboardStarter = -1;

private bool reloadStore()
{
    try
    {
        string selected;
        LiteMessage[] next;
        if (!transcript.read(selected, next))
            return false;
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
            size_t prefix;
            while (prefix < count && previous[prefix] == messages[prefix])
                ++prefix;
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

private immutable string[] starterActions = ["starter-prompt:Explain this code",
    "starter-prompt:Draft a plan", "starter-prompt:Summarize this file"];

private void paintEmptyState(CanvasApi* canvas, int width, int height)
{
    const blockWidth = min(MaxContentWidth, max(240, min(width - 48, 640 + (width - 672) / 3)));
    const left = (width - blockWidth) / 2;
    const gap = 12;
    const buttonWidth = (blockWidth - gap * 2) / 3;
    const buttonHeight = 86;
    const top = max(40, (height - 160) / 2);
    // Small aurora mark, drawn with the host's rounded rectangle primitive.
    immutable int[] bars = [10, 23, 36, 24, 16];
    foreach (i, length; bars)
    {
        const ink = i < 2 ? color("$aqua", 0xff70d6ca) :
            color("$accent", 0xffb1a3ff);
        canvas.roundedRect(canvas.context, width / 2 - 20 + 9 * cast(int)i,
            top - 26 - length / 2, 5, length, 2, ink, ink, 1);
    }
    text(canvas, left, top + 4, blockWidth, 36, "What are we working on?",
        color("$text", 0xfff2f2fa), 25, ModuleAlignment.center);
    text(canvas, left, top + 47, blockWidth, 22,
        "Write a message or start with a prompt.",
        color("$muted", 0xffacafc3), 13, ModuleAlignment.center);
    immutable string[] titles = ["Explain code", "Draft a plan", "Summarize a file"];
    immutable string[] symbols = ["</>", "1 2 3", "Aa"];
    string[] notes = ["Paste a snippet", "Break down a task", summarizeNote];
    const uint[] inks = [color("$aqua", 0xff70d6ca), color("$accent", 0xffb1a3ff),
        color("$apricot", 0xfff0b78c)];
    const buttonY = top + 90;
    foreach (i; 0 .. 3)
    {
        const x = left + i * (buttonWidth + gap);
        const hot = (hover.kind == 6 && hover.data == starterActions[i]) || keyboardStarter == i;
        canvas.roundedRect(canvas.context, x, buttonY, buttonWidth,
            buttonHeight, 12, hot ? color("$surfaceHover", 0xff282b3c) :
                color("$panel", 0xff191a24),
            hot ? inks[i] : color("$border", 0xff383b50), 1);
        text(canvas, x + 16, buttonY + 9, buttonWidth - 32, 18, symbols[i],
            inks[i], 13, ModuleAlignment.left, 0, 1);
        text(canvas, x + 16, buttonY + 30, buttonWidth - 32, 22, titles[i],
            color("$text", 0xfff2f2fa), 14, ModuleAlignment.left);
        text(canvas, x + 16, buttonY + 54, buttonWidth - 32, 18, notes[i],
            color("$muted", 0xffacafc3), 12, ModuleAlignment.left);
        text(canvas, x + buttonWidth - 39, buttonY + 8, 24, 20, "↗",
            hot ? inks[i] : color("$faint", 0xff9598b0), 15, ModuleAlignment.center);
        addHit(6, x, buttonY, buttonWidth, buttonHeight, starterActions[i]);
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

private int renderRuns(CanvasApi* canvas, TextRun[] runs, int x0, int y0,
    int width, int pixelSize, uint baseColor, bool draw)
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
                if (x > x0) x += spaceWidth;
                continue;
            }
            const role = run.style == RunStyle.code ? 1 : 0;
            if (!metrics.fitsInline(canvas, token, pixelSize, width, role, tokenWidth, tokenHeight))
            {
                if (x > x0) y += lineHeight;
                metrics.get(canvas, token, pixelSize, width, role, tokenWidth, tokenHeight);
                if (draw && y + tokenHeight > 0 && y < viewportHeight)
                {
                    text(canvas, x0, y, width, tokenHeight, token, runColor(run.style, baseColor),
                        pixelSize, ModuleAlignment.left, 1, role);
                    if (run.style == RunStyle.link && run.target.length)
                        addHit(5, x0, y, width, tokenHeight, run.target);
                }
                y += max(lineHeight, tokenHeight);
                x = x0;
                continue;
            }
            if (x > x0 && x + tokenWidth > x0 + width)
            {
                x = x0;
                y += lineHeight;
            }
            if (draw && y + lineHeight > 0 && y < viewportHeight)
            {
                if (run.style == RunStyle.code)
                    canvas.roundedRect(canvas.context, x - 2, y, tokenWidth + 4,
                        lineHeight, 3, color("$codeBg", 0xff1e2a24),
                        color("$codeBg", 0xff1e2a24), 1);
                const foreground = runColor(run.style, baseColor);
                text(canvas, x, y, tokenWidth, lineHeight, token,
                    foreground, pixelSize, ModuleAlignment.left, 0,
                    run.style == RunStyle.code ? 1 : 0);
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
    const inner = max(1, width - 2 * pad);
    int height = pad * 2;
    int[] heights;
    if (draw) heights.reserve(lines.length);
    foreach (line; lines)
    {
        int w, h;
        metrics.get(canvas, line, 13, inner, 1, w, h);
        height += max(18, h);
        if (draw) heights ~= max(18, h);
    }
    if (draw)
    {
        canvas.roundedRect(canvas.context, x, y, width, height, 8,
            color("$codeBg", 0xff1e2a24), color("$border", 0xff3a3a45), 1);
        int start = y + pad;
        foreach (index, line; lines)
        {
            if (start >= viewportHeight) break;
            if (start + heights[index] > 0)
                text(canvas, x + pad, start, inner, heights[index], line,
                    color("$codeText", 0xff9fe8c8), 13, ModuleAlignment.left, 1, 1);
            start += heights[index];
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
    foreach (block; markdownBlocks(value))
    {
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
                    titleSize, color("$boldText", 0xfff4f4f8), draw) + 8;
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

private void drawMessage(CanvasApi* canvas, LiteMessage message,
    int top, int left, int width, int height, bool draw)
{
    addHit(4, left, top, width, height, message.id, 0);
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
        : message.role == "assistant" ? color("$aqua", 0xff70d6ca) : color("$muted", 0xff8b94a7);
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
            y + 8, width - 28, 13, color("$muted", 0xff8b94a7), false) + 16;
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
}

private void drawMenu(CanvasApi* canvas, int width, int height)
{
    if (!menuOpen)
        return;
    hits = null;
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
        if (hover.kind == 3 && hover.data == entry.copy)
            canvas.fillRect(canvas.context, x + 4, itemY, menuWidth - 8,
                itemHeight, color("$buttonHover", 0xff303345));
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
    foreach (message; messages)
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
    if (!initializeModuleRuntime())
        return 1;
    host = api;
    transcript = openTranscript();
    transcript.refreshWorkspace(summarizeNote, true);
    reloadStore();
    return 0;
}

export extern(C) void aurora_ui_module_shutdown()
{
    if (transcript !is null) transcript.finish();
    transcript = null;
    messages = null;
    layout = RowLayout.init;
    metrics.clear();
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
    return transcript.refreshWorkspace(summarizeNote) || changed ? 1 : 0;
}

export extern(C) void aurora_ui_module_paint(const(CanvasApi)* api,
    int width, int height)
{
    if (api is null || width <= 0 || height <= 0)
        return;
    auto canvas = cast(CanvasApi*) api;
    viewportHeight = height;
    const contentWidth = min(MaxContentWidth,
        max(240, min(width - 48, 640 + (width - 672) / 3)));
    const contentLeft = (width - contentWidth) / 2;
    if (measuredWidth != contentWidth)
    {
        layout.invalidateFrom();
        measuredWidth = contentWidth;
        metrics.clear();
    }
    foreach (index; layout.length .. messages.length)
        layout.append(messageHeight(canvas, messages[index], contentWidth) + MessageGap);
    const totalHeight = layout.totalHeight();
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
        if (!transcript.pending || activeId.length)
            paintEmptyState(canvas, width, height);
        return;
    }

    foreach (index; layout.firstVisible(scrollY) .. messages.length)
    {
        const top = layout.top(index) - scrollY;
        if (top >= height)
            break;
        const rowHeight = layout.height(index) - MessageGap;
        if (top + rowHeight > 0)
            drawMessage(canvas, messages[index], top,
                contentLeft, contentWidth, rowHeight, true);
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

mixin ModuleInputHandler!handleInput;

private int handleInput(int kind, int x, int y,
    int button, int wheel, int width, int height, int key, uint modifiers)
{
    if (kind == ModuleInputKind.pointerMove)
    {
        return updateCursor(x, y);
    }
    if (!messages.length && kind == ModuleInputKind.keyDown)
    {
        if (key == ModuleKey.left || key == ModuleKey.right)
        {
            keyboardStarter = keyboardStarter < 0 ? 0 :
                (keyboardStarter + (key == ModuleKey.left ? 2 : 1)) % 3;
            return 1;
        }
        if (key == ModuleKey.escape) { keyboardStarter = -1; return 1; }
        if (key == ModuleKey.enter && keyboardStarter >= 0)
        {
            dispatch(starterActions[keyboardStarter]);
            keyboardStarter = -1;
            return 1;
        }
    }
    if (menuOpen)
    {
        if (kind == ModuleInputKind.pointerDown && button == 1)
        {
            foreach (hit; hits)
                if (hit.kind == 3 && hit.contains(x, y))
                {
                    copy(hit.data);
                    menuOpen = false;
                    return 1;
                }
            menuOpen = false;
            return 1;
        }
        if (kind == ModuleInputKind.pointerDown ||
            (kind == ModuleInputKind.keyDown && key == ModuleKey.escape))
            menuOpen = false;
        return 1;
    }
    if (kind == ModuleInputKind.wheel)
    {
        follow = false;
        scrollY += wheel * 40;
        scrollY = max(0, scrollY);
        follow = scrollY >= layout.totalHeight() - height - 2;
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
        foreach (hit; hits)
            if (hit.contains(x, y))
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
                            moduleCString(hit.data));
                    return 1;
                }
                if (hit.kind == 6)
                {
                    if (host !is null && host.dispatch !is null)
                        host.dispatch(cast(void*) host.context,
                            moduleCString(hit.data));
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
