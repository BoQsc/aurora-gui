module markdown_viewport_range;

// Regression test for the paint slice that bounds a Markdown frame by the
// viewport. The freeze it guards:
// logs/emergency-1796139188.log - "last activity: paintMarkdown index=588
// items=274 width=751" (MessageBubble.onPaint painting a whole long reply).

import auroraopencode.markdownviewport : rangeIsEmpty, visibleItemRange;
import std.stdio : writeln;

private struct Item
{
    double y;
    double h;
}

private Item[] grid(size_t count, double step, double height)
{
    Item[] items;
    items.length = count;
    foreach (index, ref item; items)
    {
        item.y = index * step;
        item.h = height;
    }
    return items;
}

int main()
{
    // The shape of the stalled reply: hundreds of items, thousands of pixels
    // tall, only a screenful of which can be on display at once.
    auto items = grid(400, 20, 18);

    // A 700 px viewport in the middle paints only the items it can show.
    auto middle = visibleItemRange(items, 3000, 3700);
    assert(!rangeIsEmpty(middle), "a mid-transcript viewport found nothing to paint");
    assert(middle.last - middle.first <= 36,
        "a 700 px viewport still selected the whole reply");
    assert(items[middle.first].y + items[middle.first].h >= 3000,
        "the first selected item ended above the viewport");
    assert(items[middle.last - 1].y <= 3700,
        "the last selected item started below the viewport");

    // An item that is only partly visible at an edge must not be culled.
    assert(visibleItemRange(items, 10, 10).first == 0,
        "an item straddling the top edge was culled");
    assert(visibleItemRange(items, 18, 100).first == 0,
        "an item ending exactly on the top edge was culled");

    // Bands entirely outside the composition paint nothing.
    assert(rangeIsEmpty(visibleItemRange(items, -500, -1)),
        "a band above the reply selected items");
    assert(rangeIsEmpty(visibleItemRange(items, 9000, 9500)),
        "a band below the reply selected items");

    // A full-composition viewport must still paint everything: the change only
    // drops work whose output the clip would discard.
    auto whole = visibleItemRange(items, -100, 9000);
    assert(whole.first == 0 && whole.last == items.length,
        "a full viewport no longer selects the whole reply");

    // An empty composition is an empty range, not the [0, 0) of a live index.
    Item[] none;
    assert(rangeIsEmpty(visibleItemRange(none, 0, 700)),
        "an empty composition selected items");

    writeln("PASS markdown viewport range");
    return 0;
}
