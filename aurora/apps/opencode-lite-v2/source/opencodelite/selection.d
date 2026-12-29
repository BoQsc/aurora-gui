module opencodelite.selection;

import aurorahost.ui_module_abi : CanvasApi, ModuleAlignment;
import aurorahost.module_ui : measure;
import opencodelite.messages : LiteMessage;
import opencodelite.passage : Passage, displayedText;
import std.algorithm.comparison : max, min;
import std.uni : graphemeStride;

/// Keys forwarded unchanged by ModuleWidget. These ordinals are checked
/// against aurora.event.Key in the headless contract test.
enum selectAllKey = 26, copyKey = 28;

private struct Caret
{
    size_t row, offset;
    int opCmp(const Caret other) const
    {
        if (row != other.row) return row < other.row ? -1 : 1;
        return offset == other.offset ? 0 : offset < other.offset ? -1 : 1;
    }
}

private struct Span
{
    Caret start;
    string value;
    int x, y, width, height, size, role;

    int prefix(CanvasApi* canvas, size_t length) const
    {
        // A streamed update can invalidate a previously published match.
        // Never send a partial UTF-8 scalar to the host text renderer.
        length = min(length, value.length);
        while (length && length < value.length && (value[length] & 0xc0) == 0x80) --length;
        if (!length) return 0;
        int w, h;
        measure(canvas, value[0 .. length], size, 0, 0, role, w, h);
        return w;
    }

    /// Only resolve the two drag endpoints. Measuring every character of
    /// every rendered word would defeat the row cache.
    Caret caret(CanvasApi* canvas, int px, int py) const
    {
        Caret result = start;
        if (py < y - height / 2 || px <= x) return result;
        if (py >= y + height + height / 2 || px >= x + width)
            return Caret(start.row, start.offset + value.length);
        const distance = px - x;
        size_t[] stops = [0];
        for (size_t i; i < value.length;)
        {
            i += graphemeStride(value, i);
            stops ~= i;
        }
        size_t lo, hi = stops.length - 1;
        while (lo + 1 < hi)
        {
            const mid = (lo + hi) / 2;
            if (prefix(canvas, stops[mid]) < distance) lo = mid;
            else hi = mid;
        }
        result.offset += 2 * distance < prefix(canvas, stops[lo]) + prefix(canvas, stops[hi])
            ? stops[lo] : stops[hi];
        return result;
    }
}

struct TextSelection
{
    private Span[] spans;
    private Caret anchor, cursor;
    private int downX, downY, lastX, lastY;
    private bool pendingDown, pendingMove;
    bool dragging;
    bool hasSelection() const { return anchor != cursor; }
    private int viewport;
    private uint selectionColor, matchColor;
    private size_t row, offset;
    private bool tracking, matching;
    Passage target;
    bool seek;
    int targetY;

    void find(Passage next)
    {
        if (target == next) return;
        target = next;
        seek = target.message.length > 0;
        if (seek) clear();
    }

    void clear()
    {
        pendingDown = pendingMove = dragging = false;
        cursor = anchor = Caret.init;
    }

    void invalidateFrom(size_t index)
    {
        if (anchor.row >= index || cursor.row >= index) clear();
    }

    void frame(CanvasApi* canvas, int height, uint selection, uint match)
    {
        if (pendingDown) cursor = anchor = nearest(canvas, downX, downY);
        if (pendingMove) cursor = nearest(canvas, lastX, lastY);
        pendingDown = pendingMove = false;
        spans.length = 0;
        // Spans are private to the frame. No hit target retains a reference.
        spans.assumeSafeAppend();
        viewport = height;
        selectionColor = selection;
        matchColor = match;
    }

    void begin(size_t index, string id)
    {
        row = index;
        offset = 0;
        tracking = true;
        matching = id.length && target.message == id;
    }

    void end() { tracking = false; }
    void gap() { if (tracking) ++offset; }

    /// Offscreen rows only advance offsets when locating a match. Visible
    /// spans carry exact hit rectangles from the same layout as the glyphs.
    void part(CanvasApi* canvas, string value, int x, int y, int width, int height,
        int size, int role, bool draw, ModuleAlignment alignment = ModuleAlignment.left)
    {
        if (!tracking || !value.length) return;
        const left = offset;
        offset += value.length;
        const match = matching && target.start < offset && target.end > left;
        if (!draw)
        {
            if (seek && match && target.start >= left) targetY = y;
            return;
        }
        if (y + height <= 0 || y >= viewport) return;
        auto span = Span(Caret(row, left), value, x, y, width, height, size, role);
        if (alignment != ModuleAlignment.left)
        {
            const extra = max(0, width - span.prefix(canvas, value.length));
            span.x += alignment == ModuleAlignment.center ? extra / 2 : extra;
            span.width -= extra;
        }
        spans ~= span;
        const a = min(anchor, cursor), b = max(anchor, cursor);
        const selecting = a != b && span.start < b && Caret(row, offset) > a;
        if (!selecting && !match) return;
        const first = selecting ? (a.row == row ? a.offset : 0) : target.start;
        const last = selecting ? (b.row == row ? b.offset : offset) : target.end;
        const from = first > left ? min(span.width, span.prefix(canvas, first - left)) : 0;
        const to = min(span.width, span.prefix(canvas, min(offset, last) - left));
        if (to > from)
            canvas.fillRect(canvas.context, span.x + from, y, to - from, height,
                selecting ? selectionColor : matchColor);
    }

    private Caret nearest(CanvasApi* canvas, int x, int y)
    {
        long best = long.max;
        Span* candidate;
        foreach (ref span; spans)
        {
            const dx = max(0, max(span.x - x, x - span.x - span.width));
            const dy = max(0, max(span.y - y, y - span.y - span.height));
            const score = cast(long) dy * 10000 + dx;
            if (score >= best) continue;
            best = score;
            candidate = &span;
            if (!score) break;
        }
        return candidate is null ? Caret.init : candidate.caret(canvas, x, y);
    }

    bool overText(int x, int y) const
    {
        foreach (ref span; spans)
            if (x >= span.x - 3 && x <= span.x + span.width + 3 &&
                y >= span.y && y < span.y + span.height) return true;
        return false;
    }

    bool press(int x, int y)
    {
        clear();
        if (!overText(x, y)) return false;
        downX = x;
        downY = y;
        pendingDown = dragging = true;
        return true;
    }

    bool move(int x, int y, bool up)
    {
        if (up) dragging = false;
        if (!pendingMove && !hasSelection && x >= downX - 2 && x <= downX + 2 &&
            y >= downY - 2 && y <= downY + 2) return false;
        lastX = x;
        lastY = y;
        pendingMove = true;
        return true;
    }

    void selectAll(size_t count)
    {
        clear();
        if (count) cursor = Caret(count - 1, size_t.max);
    }

    string selected(in LiteMessage[] messages) const
    {
        import std.array : appender;
        const a = min(anchor, cursor), b = max(anchor, cursor);
        if (a == b || b.row >= messages.length) return "";
        auto result = appender!string();
        foreach (i; a.row .. b.row + 1)
        {
            const body = displayedText(messages[i].content);
            const first = i == a.row ? a.offset : 0;
            const last = i == b.row ? min(b.offset, body.length) : body.length;
            if (first >= last) continue;
            if ((body[first] & 0xc0) == 0x80 ||
                (last < body.length && (body[last] & 0xc0) == 0x80)) return "";
            if (result.data.length) result.put("\n\n");
            result.put(body[first .. last]);
        }
        return result.data;
    }
}
