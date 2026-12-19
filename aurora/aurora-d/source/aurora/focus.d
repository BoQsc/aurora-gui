module aurora.focus;

import aurora.canvas : Canvas;
import aurora.color : Color;
import aurora.theme : Theme;
import aurora.types : Rect, maxInt;

private int positiveWidth(int value) @safe pure nothrow @nogc
{
    return value > 0 ? value : 1;
}

/// Paint one filled control frame using the semantic focus border instead of
/// painting a bright accent wash or stacking hard-coded focus strokes.
///
/// `fill` must be opaque for rounded focus chrome; transparent fills fall back
/// to a restrained inset outline.
void paintControlFrame(ref Canvas canvas, Rect rect, int radius, Color fill,
    Color idleBorder, int idleBorderWidth, const Theme palette, bool focused)
{
    if (fill.a == 0)
    {
        if (focused)
            paintFocusOutline(canvas, rect, palette, 1);
        return;
    }
    if (!focused)
    {
        if (idleBorder.a != 0)
            canvas.drawRoundedRect(rect, radius, fill, idleBorder,
                positiveWidth(idleBorderWidth));
        else
            canvas.fillRoundedRect(rect, radius, fill);
        return;
    }
    const borderWidth = positiveWidth(palette.focusBorderWidth);
    canvas.drawRoundedRect(rect, radius, fill, palette.focusBorder, borderWidth);
    if (palette.focusRingWidth > 0 && palette.focusRing.a != 0)
    {
        const inner = rect.inset(borderWidth);
        if (!inner.empty())
            canvas.drawRoundedRect(inner, maxInt(0, radius - borderWidth), fill,
                palette.focusRing, palette.focusRingWidth);
    }
}

/// Paint a restrained keyboard-focus outline for controls whose background is
/// already drawn or transparent.
void paintFocusOutline(ref Canvas canvas, Rect rect, const Theme palette,
    int inset = 0)
{
    auto target = inset > 0 ? rect.inset(inset) : rect;
    if (target.empty())
        return;
    canvas.strokeRect(target, palette.focusBorder,
        positiveWidth(palette.focusBorderWidth));
}