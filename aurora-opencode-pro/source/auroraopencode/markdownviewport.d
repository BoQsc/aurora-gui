module auroraopencode.markdownviewport;

// ===========================================================================
// Which part of a Markdown composition a frame actually has to paint.
//
// MessageBubble.onPaint handed the whole composition to
// paintMarkdownGlyphs. Every painted item walks its layout and, on first use,
// rasterizes its glyphs into a visibility index (Canvas.drawLayout ->
// layoutVisibility) before the clip is consulted, so drawing a long reply's
// off-screen items was seconds of UI-thread work for pixels the clip discards.
// The freeze watchdog reported exactly that stall:
// logs/emergency-1796139188.log - "last activity: paintMarkdown index=588
// items=274 width=751" inside MessageBubble.onPaint. Painting only the slice
// that can intersect the viewport bounds a frame by the screen instead of the
// message length. Selection and link geometry still come from the whole
// composition (collectMarkdownTargets), so behaviour is unchanged.
// ===========================================================================

/// Contiguous index range of a paint-item array that may intersect a band.
struct VisibleItemRange
{
    /// Index of the first item that may be visible.
    size_t first;
    /// One past the last item that may be visible.
    size_t last;
}

/// True when no item intersects the band. A template so a caller that imports
/// this module does not need a separately linked object file, and an explicit
/// function name so it cannot be confused with the framework's `empty`
/// properties.
bool rangeIsEmpty()(VisibleItemRange range) @safe pure nothrow @nogc
{
    return range.last <= range.first;
}

/// Items of `items` whose vertical span [y, y + h] intersects [top, bottom].
///
/// Generic over a struct with `y` and `h` so this module stays independent of
/// the Markdown renderer; the scan is a few comparisons per item and makes no
/// assumption about ordering beyond what the caller paints.
VisibleItemRange visibleItemRange(T)(const(T)[] items, double top, double bottom)
    @safe pure nothrow @nogc
{
    size_t first = items.length;
    size_t last = 0;
    foreach (index, ref const item; items)
    {
        if (item.y + item.h < top) continue;
        if (item.y > bottom) continue;
        if (index < first) first = index;
        last = index + 1;
    }
    if (last <= first) return VisibleItemRange(0, 0);
    return VisibleItemRange(first, last);
}
